#!/usr/bin/env bash
# End-to-end smoke test: a real `deck server` and `deck worker` against local git repositories
# holding dam stacks that use only dam's built-in local providers (no cloud account).
#
#   scripts/smoke.sh [path/to/deck]
#
# Needs dam, git, curl and python3 on PATH. Everything lives in one temporary directory and
# the server listens on a port the kernel picks. Portable to macOS (bash 3.2, BSD tools).
set -euo pipefail

DECK=${1:-./build/deck}
case "$DECK" in /*) ;; *) DECK="$PWD/$DECK" ;; esac
[ -x "$DECK" ] || { echo "smoke: no deck binary at $DECK" >&2; exit 2; }
for tool in dam git curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "smoke: $tool is required" >&2; exit 2; }
done

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deck-smoke.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P)
SERVER_PID=""
WORKER_PID=""
PWORKER_PID=""
FAILED=0

cleanup() {
  status=$?
  if { [ "$status" -ne 0 ] || [ "$FAILED" -ne 0 ]; } && [ -n "$SERVER_PID" ]; then
    # The logs of the runs that failed last, while the server still answers.
    for id in $("$DECK" run list --state failed --limit 2 --json 2>/dev/null | python3 -c '
import json, sys
for r in json.load(sys.stdin).get("runs", []): print(r["id"])' 2>/dev/null); do
      echo "--- run $id: $("$DECK" run show "$id" --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("error",""))' 2>/dev/null)" >&2
      "$DECK" run logs "$id" 2>/dev/null | tail -n 25 >&2 || true
    done
  fi
  if [ -n "$WORKER_PID" ]; then kill -TERM "$WORKER_PID" 2>/dev/null || true; fi
  if [ -n "$PWORKER_PID" ]; then kill -TERM "$PWORKER_PID" 2>/dev/null || true; fi
  if [ -n "$SERVER_PID" ]; then kill -TERM "$SERVER_PID" 2>/dev/null || true; fi
  for f in "$ROOT"/out/*.pid; do
    if [ -f "$f" ]; then kill -KILL "$(cat "$f")" 2>/dev/null || true; fi
  done
  if [ -n "$WORKER_PID" ]; then wait "$WORKER_PID" 2>/dev/null || true; fi
  if [ -n "$PWORKER_PID" ]; then wait "$PWORKER_PID" 2>/dev/null || true; fi
  if [ -n "$SERVER_PID" ]; then wait "$SERVER_PID" 2>/dev/null || true; fi
  if [ "$status" -ne 0 ] || [ "$FAILED" -ne 0 ]; then
    echo "--- server log" >&2; tail -n 30 "$ROOT/server.log" >&2 2>/dev/null || true
    echo "--- worker log" >&2; tail -n 30 "$ROOT/worker.log" >&2 2>/dev/null || true
    echo "--- proposed worker log" >&2; tail -n 30 "$ROOT/pworker.log" >&2 2>/dev/null || true
  fi
  if [ -z "${DECK_SMOKE_KEEP:-}" ]; then rm -rf "$ROOT"; else echo "smoke: kept $ROOT" >&2; fi
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; FAILED=1; exit 1; }

# jget JSON PATH: a field of a JSON document (PATH like runs.0.id).
jget() {
  python3 -c '
import json, sys
v = json.loads(sys.argv[1])
for k in sys.argv[2].split("."):
    v = v[int(k)] if isinstance(v, list) else v.get(k, "")
print(str(v).lower() if isinstance(v, bool) else v)
' "$1" "$2"
}

hmac_hex() { # hmac_hex SECRET FILE
  python3 -c '
import hashlib, hmac, sys
print(hmac.new(sys.argv[1].encode(), open(sys.argv[2], "rb").read(), hashlib.sha256).hexdigest())
' "$1" "$2"
}

mkdir -p "$ROOT/data" "$ROOT/out" "$ROOT/state" "$ROOT/work"
ADMIN_TOKEN="smoke-admin-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
GH_SECRET="gh-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
HOOK_SECRET="hook-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
printf '%s\n' "$ADMIN_TOKEN" > "$ROOT/admin.tok"
printf '%s\n' "$GH_SECRET" > "$ROOT/gh.secret"
printf '%s\n' "$HOOK_SECRET" > "$ROOT/hook.secret"
chmod 600 "$ROOT"/*.tok "$ROOT"/*.secret

git_in() { git -C "$1" -c user.name=smoke -c user.email=smoke@example.invalid -c commit.gpgsign=false "${@:2}"; }

# --- repositories ---
new_repo() { # new_repo NAME: a repository with one commit of stack.dcf (written by the caller)
  mkdir -p "$ROOT/$1"
  git -C "$ROOT/$1" init -q
  git -C "$ROOT/$1" symbolic-ref HEAD refs/heads/main
}

write_demo() { # write_demo CONTENT
  cat > "$ROOT/demo/stack.dcf" <<EOF
name = demo
state { path = "$ROOT/state/demo.db" }
resources {
  hello {
    kind = local.file
    props {
      path = "$ROOT/out/hello.txt"
      content = "$1 \${secret.greeting}\n"
    }
  }
}
EOF
}

new_repo demo
write_demo "v1"
git_in "$ROOT/demo" add -A
git_in "$ROOT/demo" commit -qm "demo v1"

new_repo guarded
mkdir -p "$ROOT/guarded/infra" "$ROOT/guarded/policy"
cat > "$ROOT/guarded/policy/guard.dcf" <<'EOF'
rules {
  "no-forbidden-words" {
    kinds = ["local.file"]
    forbid { content = "contains:forbidden" }
    message = "this content is not allowed"
  }
}
EOF
cat > "$ROOT/guarded/infra/stack.dcf" <<EOF
name = guarded
state { path = "$ROOT/state/guarded.db" }
resources {
  note {
    kind = local.file
    props {
      path = "$ROOT/out/guarded.txt"
      content = "this is forbidden\n"
    }
  }
}
EOF
git_in "$ROOT/guarded" add -A
git_in "$ROOT/guarded" commit -qm "guarded"
# A branch whose policy file allows everything: proposed runs of it must still be checked
# against the policy at the head of main.
git_in "$ROOT/guarded" checkout -qb weaken
printf 'rules {\n}\n' > "$ROOT/guarded/policy/guard.dcf"
git_in "$ROOT/guarded" commit -qam "weaken the policy"
git_in "$ROOT/guarded" checkout -q main

# A dam project of two stacks; the policy deck holds for it warns about one of them.
new_repo proj
mkdir -p "$ROOT/proj/a" "$ROOT/proj/b"
for k in a b; do
  cat > "$ROOT/proj/$k/stack.dcf" <<EOF
name = proj-$k
state { path = "$ROOT/state/proj-$k.db" }
resources {
  f {
    kind = local.file
    props {
      path = "$ROOT/out/proj-$k.txt"
      content = "stack $k is forbidden\n"
    }
  }
}
EOF
done
cat > "$ROOT/proj/project.dcf" <<'EOF'
name = proj
stacks {
  a { path = "a/stack.dcf" }
  b { path = "b/stack.dcf" }
}
EOF
git_in "$ROOT/proj" add -A
git_in "$ROOT/proj" commit -qm "project"
cat > "$ROOT/warn-policy.dcf" <<'EOF'
rules {
  "no-forbidden-words" {
    kinds = ["local.file"]
    severity = warn
    forbid { content = "contains:forbidden" }
    message = "this content is not nice"
  }
}
EOF

# Each slow run gets a new resource name, so every plan has a change to apply, and a state
# file of its own: dam keeps its state lock as a row, so an apply killed by a cancel or a
# timeout leaves that state locked.
write_slow() { # write_slow NAME
  cat > "$ROOT/slow/stack.dcf" <<EOF
name = slow
state { path = "$ROOT/state/slow-$1.db" }
resources {
  $1 {
    kind = local.exec
    create_cmd = ["sh", "-c", "echo \$\$ > $ROOT/out/nap.pid; exec sleep 50"]
  }
}
EOF
  git_in "$ROOT/slow" add -A
  git_in "$ROOT/slow" commit -qm "slow $1"
}
new_repo slow
write_slow nap1

# A stack whose apply leaves a daemon in a session of its own behind.
write_leaky() { # write_leaky NAME
  cat > "$ROOT/leaky/stack.dcf" <<EOF
name = leaky
state { path = "$ROOT/state/leaky.db" }
resources {
  $1 {
    kind = local.exec
    create_cmd = ["sh", "-c", "rm -f $ROOT/out/daemon.pid; setsid sh -c 'echo \$\$ > $ROOT/out/daemon.pid; exec sleep 300' </dev/null >/dev/null 2>&1 & while [ ! -s $ROOT/out/daemon.pid ]; do sleep 0.05; done"]
  }
}
EOF
  git_in "$ROOT/leaky" add -A
  git_in "$ROOT/leaky" commit -qm "leaky $1"
}
new_repo leaky
write_leaky daemon1

# --- server and worker ---
"$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/data" --admin-token-file "$ROOT/admin.tok" \
  --github-secret-file "$ROOT/gh.secret" --webhook-secret-file "$ROOT/hook.secret" --audit-anchor "$ROOT/audit.anchor" \
  --lease-secs 8 --poll-wait-secs 2 --port-file "$ROOT/port" > "$ROOT/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do [ -s "$ROOT/port" ] && break; sleep 0.1; done
[ -s "$ROOT/port" ] || fail "the server did not start"
URL="http://127.0.0.1:$(tr -d '[:space:]' < "$ROOT/port")"
export DECK_SERVER="$URL" DECK_TOKEN="$ADMIN_TOKEN"
[ "$(jget "$(curl -fsS "$URL/v1/health")" status)" = ok ] || fail "health"
pass "server up at $URL"

WORKER_TOKEN=$(jget "$("$DECK" token create --subject smoke-worker --role worker --json)" token)
printf '%s\n' "$WORKER_TOKEN" > "$ROOT/worker.tok"
PWORKER_TOKEN=$(jget "$("$DECK" token create --subject smoke-proposed --role worker --pool proposed --json)" token)
printf '%s\n' "$PWORKER_TOKEN" > "$ROOT/pworker.tok"
"$DECK" token create --subject nobody --role writer >/dev/null 2>&1 && fail "a writer token without --stacks was created"
WRITER_TOKEN=$(jget "$("$DECK" token create --subject alice --role writer --stacks 'demo,slow,leaky' --json)" token)
READER_TOKEN=$(jget "$("$DECK" token create --subject bob --role reader --json)" token)
chmod 600 "$ROOT"/*.tok

# DECK_SMOKE_WORKER_FLAGS: extra flags for the apply-pool worker (e.g. --no-cgroup, as on CI).
read -r -a WORKER_FLAGS <<< "${DECK_SMOKE_WORKER_FLAGS:-}"
start_worker() { # start_worker [EXTRA FLAG]
  DECK_WORKER_TOKEN="$WORKER_TOKEN" "$DECK" worker --server "$URL" --name smoke --work-dir "$ROOT/work" \
    --poll-wait-secs 2 ${WORKER_FLAGS[@]+"${WORKER_FLAGS[@]}"} "$@" >> "$ROOT/worker.log" 2>&1 &
  WORKER_PID=$!
}
start_pworker() {
  "$DECK" worker --server "$URL" --token-file "$ROOT/pworker.tok" --name smoke-proposed --work-dir "$ROOT/pwork" \
    --poll-wait-secs 2 >> "$ROOT/pworker.log" 2>&1 &
  PWORKER_PID=$!
}

"$DECK" stack create demo --repo "https://smoke:pa55w0rd@git.example.invalid/demo.git" >/dev/null 2>&1 && fail "a repo URL with credentials was accepted"
"$DECK" stack create demo --repo "$ROOT/demo" --plan-safe-secret DAM_SECRET_greeting=sm0ke-s3cret-v4lue \
  --secret DAM_SECRET_deploy_key=d3ploy-k3y-n0t-for-prs >/dev/null
"$DECK" stack create guarded --repo "$ROOT/guarded" --path infra --policy-file policy/guard.dcf >/dev/null
"$DECK" stack create slow --repo "$ROOT/slow" --timeout 600 >/dev/null
"$DECK" stack create leaky --repo "$ROOT/leaky" >/dev/null
"$DECK" stack create proj --repo "$ROOT/proj" --project-file project.dcf --autodeploy true --policy-local "$ROOT/warn-policy.dcf" >/dev/null
SHOW=$("$DECK" stack show demo --json)
if ! { [ "$(jget "$SHOW" secrets.0)" = DAM_SECRET_deploy_key ] && [ "$(jget "$SHOW" plan_safe_secrets.0)" = DAM_SECRET_greeting ]; }; then
  fail "stack secrets are listed by name: $SHOW"
fi
[ "$(jget "$SHOW" proposed_pool)" = proposed ] || fail "proposed pool"
echo "$SHOW" | grep -q 'sm0ke\|d3ploy' && fail "a secret value left the server"
pass "stacks created; secret values never returned; credentials in repo URLs refused"


run_json() { "$DECK" run show "$1" --json; }
run_field() { jget "$(run_json "$1")" "run.$2"; }
wait_state() { # wait_state RUN STATE [SECONDS]
  limit=${3:-60}
  i=0
  while [ "$i" -lt $((limit * 5)) ]; do
    s=$(run_field "$1" state)
    [ "$s" = "$2" ] && return 0
    case "$s" in finished|failed|discarded|canceled)
      [ "$s" = "$2" ] || fail "run $1 ended $s, wanted $2: $(run_field "$1" error)";;
    esac
    sleep 0.2
    i=$((i + 1))
  done
  fail "run $1 stuck in $(run_field "$1" state), wanted $2"
}
wait_file() { # wait_file PATH SECONDS
  i=0
  while [ "$i" -lt $(($2 * 5)) ]; do [ -s "$1" ] && return 0; sleep 0.2; i=$((i + 1)); done
  fail "no $1"
}
pid_gone() { # pid_gone PID SECONDS
  i=0
  while [ "$i" -lt $(($2 * 5)) ]; do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; i=$((i + 1)); done
  return 1
}

github_hook() { # github_hook EVENT FILE [SECRET]
  sig=$(hmac_hex "${3:-$GH_SECRET}" "$2")
  curl -sS -o "$ROOT/hook.out" -w '%{http_code}' -X POST "$URL/v1/webhooks/github" \
    -H "X-GitHub-Event: $1" -H "X-GitHub-Delivery: $(python3 -c 'import uuid; print(uuid.uuid4())')" \
    -H "X-Hub-Signature-256: sha256=$sig" -H 'Content-Type: application/json' --data-binary "@$2"
}

# --- 0. the proposed pool: plan-safe secrets only, and plan facts read from the artifact ---
# A stand-in for an untrusted proposed-pool worker, before any real worker runs.
TRACKED_Q=$("$DECK" run trigger demo --message "queued for the apply pool")
PROP_Q=$("$DECK" run trigger demo --type proposed --message "for the fake worker")
pw_poll() {
  curl -sS -o "$ROOT/job.json" -w '%{http_code}' -X POST "$URL/v1/worker/poll" -H "Authorization: Bearer $PWORKER_TOKEN" \
    -H 'Content-Type: application/json' --data '{"name":"fake","wait_secs":1}'
}
code=$(pw_poll)
[ "$code" = 200 ] || fail "the proposed-pool poll answered $code"
[ "$(jget "$(cat "$ROOT/job.json")" run_id)" = "$PROP_Q" ] || fail "the proposed pool got another run: $(jget "$(cat "$ROOT/job.json")" run_id)"
python3 - "$ROOT/job.json" <<'PYEOF2'
import json, sys
job = json.load(open(sys.argv[1]))
names = [s["name"] for s in job["secrets"]]
assert names == ["DAM_SECRET_greeting"], names
raw = open(sys.argv[1]).read()
assert "d3ploy" not in raw, "a non-plan-safe secret reached the proposed pool"
PYEOF2
cp "$ROOT/job.json" "$ROOT/job1.json"
code=$(pw_poll)
[ "$code" = 204 ] || fail "the proposed pool was offered the tracked run ($code)"
SHA_MAIN=$(git -C "$ROOT/demo" rev-parse HEAD)
python3 - "$ROOT/job1.json" "$SHA_MAIN" "$ROOT/complete.json" <<'PYEOF2'
import base64, hashlib, json, sys
job = json.load(open(sys.argv[1]))
plan = json.dumps({"format": "dam-plan/v2", "stack_name": "demo",
  "summary": {"creates": 3, "updates": 0, "moves": 0, "drifts": 0, "destroys": 0, "unchanged": 0},
  "actions": [{"action": "create", "address": "x%d" % i, "kind": "local.file", "summary": ""} for i in range(3)]}).encode()
json.dump({"lease": job["lease"], "outcome": "ok", "log": "fake\n", "commit_sha": sys.argv[2],
  "has_changes": False, "plan_summary": "nothing to see here",
  "plan_b64": base64.b64encode(plan).decode(), "plan_sha256": hashlib.sha256(plan).hexdigest()},
  open(sys.argv[3], "w"))
PYEOF2
code=$(curl -sS -o "$ROOT/complete.out" -w '%{http_code}' -X POST "$URL/v1/worker/runs/$PROP_Q/complete" \
  -H "Authorization: Bearer $PWORKER_TOKEN" -H 'Content-Type: application/json' --data-binary "@$ROOT/complete.json")
[ "$code" = 200 ] || fail "the fake completion answered $code: $(cat "$ROOT/complete.out")"
code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$URL/v1/worker/runs/$TRACKED_Q/progress" \
  -H "Authorization: Bearer $PWORKER_TOKEN" -H 'Content-Type: application/json' --data '{"lease":"x"}')
[ "$code" = 403 ] || [ "$code" = 409 ] || fail "a proposed-pool worker touched an apply-pool run ($code)"
[ "$(run_field "$PROP_Q" has_changes)" = true ] || fail "has_changes was taken from the worker"
run_field "$PROP_Q" plan_summary | grep -q "^3 to create" || fail "summary: $(run_field "$PROP_Q" plan_summary)"
[ "$(run_field "$PROP_Q" pool)" = proposed ] || fail "the proposed run's pool"
"$DECK" run cancel "$TRACKED_Q" >/dev/null
pass "proposed pool gets plan-safe secrets only and no apply-pool runs; the plan summary comes from the artifact"

start_worker
start_pworker
i=0
until grep -q polling "$ROOT/worker.log" 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 100 ] || fail "the worker did not start"; sleep 0.1; done
if [ -d "/proc/$WORKER_PID" ]; then
  # Linux: the worker is non-dumpable, so a job running as the same user cannot read the
  # token from its environment.
  if { tr '\0' '\n' < "/proc/$WORKER_PID/environ"; } 2>/dev/null | grep -q "$WORKER_TOKEN"; then fail "the worker's environment is readable"; fi
  pass "the worker's environment is not readable by its jobs"
fi
grep -q "credentials removed from its environment" "$ROOT/worker.log" || fail "the worker did not clear its token from its environment"
pass "the worker clears its token from its own environment at start (checked against /proc/self/environ on Linux)"

# --- 1. push webhook -> plan -> unconfirmed -> approve -> apply -> finished ---
SHA1=$(git -C "$ROOT/demo" rev-parse HEAD)
cat > "$ROOT/push.json" <<EOF
{"ref":"refs/heads/main","after":"$SHA1","deleted":false,
 "repository":{"full_name":"smoke/demo","clone_url":"$ROOT/demo"},
 "pusher":{"name":"smoke"},"head_commit":{"message":"demo v1"}}
EOF
code=$(github_hook push "$ROOT/push.json" "wrong-secret")
[ "$code" = 401 ] || fail "a badly signed push was answered $code"
code=$(github_hook push "$ROOT/push.json")
[ "$code" = 202 ] || fail "push webhook answered $code: $(cat "$ROOT/hook.out")"
RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$RUN" unconfirmed
[ "$(run_field "$RUN" commit_sha)" = "$SHA1" ] || fail "the run is not pinned to the pushed commit"
[ ! -e "$ROOT/out/hello.txt" ] || fail "planning changed something"
"$DECK" run plan "$RUN" --out "$ROOT/plan1.json" >/dev/null
grep -q dam-plan "$ROOT/plan1.json" || fail "the saved plan is not a dam plan"
DECK_TOKEN="$READER_TOKEN" "$DECK" run approve "$RUN" >/dev/null 2>&1 && fail "a reader approved a run"
# The pusher (github:smoke) and the commit's author (email:smoke@example.invalid) have no deck
# identity yet: approval fails closed until an admin maps them.
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$RUN" > "$ROOT/approve.out" 2>&1; then fail "an approval went ahead with unmapped authors"; fi
grep -q "no deck identity" "$ROOT/approve.out" || fail "unmapped error: $(cat "$ROOT/approve.out")"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" identity map github:smoke smoke-dev >/dev/null 2>&1 && fail "a writer mapped an identity"
"$DECK" identity map github:smoke smoke-dev >/dev/null
"$DECK" identity map email:smoke@example.invalid smoke-dev >/dev/null
"$DECK" identity list | grep -q "email:smoke@example.invalid" || fail "identity list"
pass "an approval with unmapped pushers or authors fails closed; admins map identities"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$RUN" --note "looks good" >/dev/null
wait_state "$RUN" finished
grep -q "v1 sm0ke-s3cret-v4lue" "$ROOT/out/hello.txt" || fail "apply did not write the file with the secret"
"$DECK" run logs "$RUN" | grep -q "applied run" || fail "the apply log is missing"
"$DECK" run logs "$RUN" | grep -q sm0ke && fail "a secret value reached the run log"
[ "$(jget "$("$DECK" stack show demo --json)" last_applied_sha)" = "$SHA1" ] || fail "last applied commit"
pass "push webhook -> plan -> unconfirmed -> approve -> apply -> finished"

# --- 1b. replayed and repeated pushes ---
code=$(github_hook push "$ROOT/push.json")
[ "$code" = 409 ] || fail "a replayed push answered $code"
python3 - "$ROOT/push.json" "$ROOT/push2.json" <<'PYEOF2'
import json, sys
p = json.load(open(sys.argv[1]))
p["pusher"] = {"name": "replayer"}
json.dump(p, open(sys.argv[2], "w"))
PYEOF2
code=$(github_hook push "$ROOT/push2.json")
if [ "$code" != 202 ] || ! grep -q "already planned or applied" "$ROOT/hook.out" || grep -q '"run-' "$ROOT/hook.out"; then
  fail "a new push of the applied commit was not refused: $code $(cat "$ROOT/hook.out")"
fi
pass "a replayed push is refused, and a new push of an applied commit plans nothing"

# --- 1c. a commit that is not on the stack's branch (as from a fork network) is refused ---
git_in "$ROOT/demo" checkout -qb fork-only
write_demo "from a fork"
git_in "$ROOT/demo" commit -qam "not on main"
FORK_SHA=$(git -C "$ROOT/demo" rev-parse HEAD)
git_in "$ROOT/demo" checkout -q main
FORK_RUN=$(DECK_TOKEN="$WRITER_TOKEN" "$DECK" run trigger demo --commit "$FORK_SHA")
wait_state "$FORK_RUN" failed
run_field "$FORK_RUN" error | grep -q "is not on branch main" || fail "fork commit error: $(run_field "$FORK_RUN" error)"
grep -q "from a fork" "$ROOT/out/hello.txt" && fail "a fork commit was applied"
pass "a tracked run pinned to a commit off the stack's branch is refused"

# --- 2. pull request -> proposed run (plan only) ---
git_in "$ROOT/demo" checkout -qb feature
write_demo "v2"
git_in "$ROOT/demo" commit -qam "demo v2"
SHA2=$(git -C "$ROOT/demo" rev-parse HEAD)
git_in "$ROOT/demo" checkout -q main
cat > "$ROOT/pr.json" <<EOF
{"action":"opened","number":7,
 "pull_request":{"number":7,"title":"demo v2","user":{"login":"smoke"},
   "head":{"ref":"feature","sha":"$SHA2","repo":{"full_name":"smoke/demo"}},
   "base":{"ref":"main","sha":"$SHA1","repo":{"full_name":"smoke/demo"}}},
 "repository":{"full_name":"smoke/demo","clone_url":"$ROOT/demo"}}
EOF
code=$(github_hook pull_request "$ROOT/pr.json")
[ "$code" = 202 ] || fail "pull_request webhook answered $code: $(cat "$ROOT/hook.out")"
PR_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$PR_RUN" finished
[ "$(run_field "$PR_RUN" run_type)" = proposed ] || fail "not a proposed run"
[ "$(run_field "$PR_RUN" has_changes)" = true ] || fail "the proposed run saw no change"
[ "$(run_field "$PR_RUN" pr_number)" = 7 ] || fail "pr number"
[ "$(run_field "$PR_RUN" pool)" = proposed ] || fail "the pull request ran outside the proposed pool"
run_field "$PR_RUN" worker | grep -q '^smoke-proposed' || fail "the pull request ran on $(run_field "$PR_RUN" worker)"
grep -q "v1 " "$ROOT/out/hello.txt" || fail "a proposed run applied"
pass "pull request -> proposed run planned, nothing applied"

# --- 3. policy deny ---
DENY_RUN=$("$DECK" run trigger guarded)
wait_state "$DENY_RUN" failed
[ "$(run_field "$DENY_RUN" policy_denies)" = 1 ] || fail "policy denies"
run_field "$DENY_RUN" error | grep -q "policy denied" || fail "deny error"
"$DECK" run logs "$DENY_RUN" | grep -q "no-forbidden-words" || fail "the policy report is not in the log"
[ ! -e "$ROOT/out/guarded.txt" ] || fail "a denied plan was applied"
pass "policy deny fails the run before approval"

WEAK_RUN=$("$DECK" run trigger guarded --type proposed --branch weaken)
wait_state "$WEAK_RUN" failed
[ "$(run_field "$WEAK_RUN" policy_denies)" = 1 ] || fail "a branch that edits its policy file escaped the policy"
"$DECK" run logs "$WEAK_RUN" | grep -q "read from the head of main" || fail "the policy source is not logged"
pass "the policy comes from the head of the tracked branch, not from the run's commit"

# --- 3b. a project: the policy set in deck applies, and its warnings stop autodeploy ---
PROJ_RUN=$("$DECK" run trigger proj)
wait_state "$PROJ_RUN" unconfirmed
[ "$(run_field "$PROJ_RUN" policy_warns)" = 2 ] || fail "project warnings: $(run_field "$PROJ_RUN" policy_warns)"
run_field "$PROJ_RUN" plan_summary | grep -q "^2 to create" || fail "project summary: $(run_field "$PROJ_RUN" plan_summary)"
"$DECK" run show "$PROJ_RUN" | grep -q "proj-a: f" || fail "the project's planned actions are not shown"
"$DECK" run discard "$PROJ_RUN" >/dev/null
pass "a project's policy warnings are counted and hold an autodeploy run"

# --- 4. drift detection ---
echo "changed by hand" > "$ROOT/out/hello.txt"
DRIFT_RUN=$("$DECK" run trigger demo --type drift)
wait_state "$DRIFT_RUN" finished
run_field "$DRIFT_RUN" plan_summary | grep -q "1 drifted" || fail "drift summary: $(run_field "$DRIFT_RUN" plan_summary)"
[ "$(jget "$("$DECK" stack show demo --json)" drifted)" = true ] || fail "the stack is not marked drifted"
grep -q "changed by hand" "$ROOT/out/hello.txt" || fail "a drift check changed something"
pass "drift run detects a manual change and marks the stack drifted"

# --- 5. rejected run (it plans the drift repair) ---
REJ_RUN=$(DECK_TOKEN="$WRITER_TOKEN" "$DECK" run trigger demo --message "to reject")
wait_state "$REJ_RUN" unconfirmed
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$REJ_RUN" > "$ROOT/self.out" 2>&1; then fail "the author approved their own run"; fi
grep -q "self-approval" "$ROOT/self.out" || fail "self-approval error: $(cat "$ROOT/self.out")"
[ "$(run_field "$REJ_RUN" state)" = unconfirmed ] || fail "a self-approval changed the run"
pass "a run's author cannot approve it"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run reject "$REJ_RUN" --note "no thanks" >/dev/null
wait_state "$REJ_RUN" discarded
pass "rejected run is discarded"

# --- 5b. who wrote a change cannot approve it, however the run was triggered ---
MALLORY_TOKEN=$(jget "$("$DECK" token create --subject mallory@corp --role writer --stacks demo --json)" token)
"$DECK" identity map github:mallory mallory@corp >/dev/null
"$DECK" identity map email:mallory@corp.example mallory@corp >/dev/null
write_demo "by mallory"
git -C "$ROOT/demo" -c user.name=mallory -c user.email=mallory@corp.example -c commit.gpgsign=false commit -qam "mallory's change"
SHA_M=$(git -C "$ROOT/demo" rev-parse HEAD)
cat > "$ROOT/push-m.json" <<EOF
{"ref":"refs/heads/main","after":"$SHA_M","deleted":false,
 "repository":{"full_name":"smoke/demo","clone_url":"$ROOT/demo"},
 "pusher":{"name":"mallory"},"sender":{"login":"mallory"},"head_commit":{"id":"$SHA_M","message":"mallory's change"},
 "commits":[{"id":"$SHA_M"}]}
EOF
code=$(github_hook push "$ROOT/push-m.json")
[ "$code" = 202 ] || fail "mallory's push answered $code"
M_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$M_RUN" unconfirmed
self_refused() { # self_refused RUN WHAT: mallory's approval of RUN is refused
  if DECK_TOKEN="$MALLORY_TOKEN" "$DECK" run approve "$1" > "$ROOT/self.out" 2>&1; then fail "mallory approved $2"; fi
  grep -q "you are" "$ROOT/self.out" || fail "$2: $(cat "$ROOT/self.out")"
}
self_refused "$M_RUN" "her own push (github:mallory mapped to mallory@corp)"
DECK_TOKEN="$MALLORY_TOKEN" "$DECK" run discard "$M_RUN" >/dev/null
# Discarding and re-triggering through a CI system's generic webhook does not launder it.
printf '{"type":"tracked","message":"from CI"}' > "$ROOT/generic-ci.json"
TS_CI=$(date +%s)
printf '%s.demo.' "$TS_CI" > "$ROOT/generic-ci.signed"
cat "$ROOT/generic-ci.json" >> "$ROOT/generic-ci.signed"
code=$(curl -sS -o "$ROOT/hook.out" -w '%{http_code}' -X POST "$URL/v1/webhooks/generic/demo" -H "X-Deck-Timestamp: $TS_CI" \
  -H "X-Deck-Signature: sha256=$(hmac_hex "$HOOK_SECRET" "$ROOT/generic-ci.signed")" --data-binary "@$ROOT/generic-ci.json")
[ "$code" = 202 ] || fail "the CI webhook answered $code"
CI_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$CI_RUN" unconfirmed
self_refused "$CI_RUN" "a generic-webhook run of her commit"
DECK_TOKEN="$MALLORY_TOKEN" "$DECK" run discard "$CI_RUN" >/dev/null
# Nor does drift remediation, which is pinned to the branch head the drift check saw.
"$DECK" stack update demo --drift-schedule "0 0 1 1 *" --drift-remediate true >/dev/null
echo "changed by hand again" > "$ROOT/out/hello.txt"
D_RUN=$("$DECK" run trigger demo --type drift)
wait_state "$D_RUN" finished
REM_RUN=$(python3 -c '
import json, sys
runs = json.loads(sys.argv[1])["runs"]
print(next(r["id"] for r in runs if r["trigger"] == "drift_remediation"))
' "$("$DECK" run list --stack demo --json)")
wait_state "$REM_RUN" unconfirmed
[ "$(run_field "$REM_RUN" commit_sha)" = "$SHA_M" ] || fail "drift remediation is not pinned to the branch head"
self_refused "$REM_RUN" "a drift remediation of her commit"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$REM_RUN" >/dev/null
wait_state "$REM_RUN" finished
grep -q "by mallory" "$ROOT/out/hello.txt" || fail "the remediation did not apply"
"$DECK" stack update demo --drift-remediate false --drift-schedule "" >/dev/null
pass "a commit's pusher or author cannot approve it: push, discard and re-trigger by webhook, drift remediation"

# An author nobody mapped blocks approval until an admin maps them.
write_demo "by a stranger"
git -C "$ROOT/demo" -c user.name=stranger -c user.email=stranger@elsewhere.invalid -c commit.gpgsign=false commit -qam "stranger's change"
U_RUN=$("$DECK" run trigger demo)
wait_state "$U_RUN" unconfirmed
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$U_RUN" > "$ROOT/unmapped.out" 2>&1; then fail "an unmapped author's run was approved"; fi
grep -q "email:stranger@elsewhere.invalid has no deck identity" "$ROOT/unmapped.out" || fail "unmapped: $(cat "$ROOT/unmapped.out")"
"$DECK" identity map email:stranger@elsewhere.invalid stranger >/dev/null
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$U_RUN" >/dev/null
wait_state "$U_RUN" finished
pass "an unmapped commit author fails approval closed until mapped"

# --- 5c. a daemon a job leaves behind is gone before the next job ---
leaky_run() { # leaky_run LABEL
  L_RUN=$("$DECK" run trigger leaky)
  wait_state "$L_RUN" unconfirmed
  DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$L_RUN" >/dev/null
  wait_state "$L_RUN" finished
  [ -s "$ROOT/out/daemon.pid" ] || fail "$1: the daemon never started"
  DAEMON=$(cat "$ROOT/out/daemon.pid")
  # The run is reported finished only after the sweep: the daemon is already gone.
  kill -0 "$DAEMON" 2>/dev/null && fail "$1: the setsid daemon $DAEMON outlived its job"
  "$DECK" run logs "$L_RUN" | grep -q "left running" || fail "$1: the sweep is not logged"
  rm -f "$ROOT/out/daemon.pid"
}
if [ "$(uname -s)" != Linux ]; then
  # macOS has no subreaper (SECURITY.md) and no setsid command.
  pass "skipped: containment of setsid daemons is Linux only"
else
leaky_run "default containment"
if grep -q "runs in a cgroup" "$ROOT/worker.log"; then
  kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true
  start_worker --no-cgroup
  write_leaky daemon2
  leaky_run "subreaper only"
  kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true
  start_worker
  pass "a setsid daemon left by a job is killed before the next job (cgroup, and subreaper alone)"
else
  pass "a setsid daemon left by a job is killed before the next job (subreaper)"
fi
fi

# --- 6. cancel during apply kills the job's processes ---
CANCEL_RUN=$("$DECK" run trigger slow)
wait_state "$CANCEL_RUN" unconfirmed
"$DECK" run approve "$CANCEL_RUN" >/dev/null 2>&1 && fail "the admin approved their own run"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$CANCEL_RUN" >/dev/null
wait_file "$ROOT/out/nap.pid" 30
NAP=$(cat "$ROOT/out/nap.pid")
kill -0 "$NAP" 2>/dev/null || fail "the slow step is not running"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run cancel "$CANCEL_RUN" >/dev/null
wait_state "$CANCEL_RUN" canceled 30
pid_gone "$NAP" 10 || fail "cancel left the job's process $NAP running"
rm -f "$ROOT/out/nap.pid"
pass "cancel during apply kills the job's process tree"

# --- 7. timeout ---
"$DECK" stack update slow --timeout 10 >/dev/null
write_slow nap2
TO_RUN=$("$DECK" run trigger slow)
wait_state "$TO_RUN" unconfirmed
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$TO_RUN" >/dev/null
wait_file "$ROOT/out/nap.pid" 30
NAP=$(cat "$ROOT/out/nap.pid")
wait_state "$TO_RUN" failed 30
run_field "$TO_RUN" error | grep -q "timed out" || fail "timeout error: $(run_field "$TO_RUN" error)"
pid_gone "$NAP" 10 || fail "the timeout left process $NAP running"
rm -f "$ROOT/out/nap.pid"
pass "a job over its timeout is killed and failed"

# --- 8. worker crash: the lease runs out and the run fails ---
"$DECK" stack update slow --timeout 600 >/dev/null
write_slow nap3
CRASH_RUN=$("$DECK" run trigger slow)
wait_state "$CRASH_RUN" unconfirmed
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$CRASH_RUN" >/dev/null
wait_file "$ROOT/out/nap.pid" 30
kill -KILL "$WORKER_PID"
wait "$WORKER_PID" 2>/dev/null || true
WORKER_PID=""
NAP=$(cat "$ROOT/out/nap.pid")
rm -f "$ROOT/out/nap.pid"
wait_state "$CRASH_RUN" failed 30
run_field "$CRASH_RUN" error | grep -q "worker" || fail "crash error: $(run_field "$CRASH_RUN" error)"
start_worker
if grep -q "runs in a cgroup" "$ROOT/worker.log"; then
  # The restarted worker kills what the crashed one left in its job cgroup.
  pid_gone "$NAP" 10 || fail "the restarted worker left the crashed job's process $NAP running"
  grep -q "a stopped worker left behind" "$ROOT/worker.log" || fail "the stale job cgroup sweep is not logged"
  pass "a crashed worker's run fails when its lease expires; its next start kills the orphaned job"
else
  kill -KILL "$NAP" 2>/dev/null || true # without a cgroup the orphan is ours to clean up
  pass "a crashed worker's run fails when its lease expires"
fi

# --- 9. generic webhook ---
write_demo "v3"
git_in "$ROOT/demo" commit -qam "demo v3"
printf '{"type":"tracked","message":"generic"}' > "$ROOT/generic.json"
TS=$(date +%s)
# The signed text is "<timestamp>.<stack>.<body>".
printf '%s.demo.' "$TS" > "$ROOT/generic.signed"
cat "$ROOT/generic.json" >> "$ROOT/generic.signed"
GSIG=$(hmac_hex "$HOOK_SECRET" "$ROOT/generic.signed")
generic_hook() { # generic_hook STACK SIGNATURE
  curl -sS -o "$ROOT/hook.out" -w '%{http_code}' -X POST "$URL/v1/webhooks/generic/$1" \
    -H "X-Deck-Timestamp: $TS" -H "X-Deck-Signature: sha256=$2" --data-binary "@$ROOT/generic.json"
}
code=$(generic_hook demo "$GSIG")
[ "$code" = 202 ] || fail "generic webhook answered $code: $(cat "$ROOT/hook.out")"
GEN_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
code=$(generic_hook demo "$GSIG")
[ "$code" = 409 ] || fail "a replayed generic webhook answered $code"
code=$(generic_hook slow "$GSIG")
[ "$code" = 401 ] || fail "a generic delivery replayed to another stack answered $code"
code=$(generic_hook demo "$(printf '%s' "$GSIG" | tr 'a-f' 'A-F')")
[ "$code" = 409 ] || fail "a generic replay with the hex case changed answered $code"
wait_state "$GEN_RUN" unconfirmed
pass "generic webhook queues a run; replays (as sent, to another stack, hex case changed) are refused"

# --- 10. web UI: login, CSRF, approve ---
JAR="$ROOT/cookies"
curl -fsS -c "$JAR" -b "$JAR" "$URL/ui/login" -o "$ROOT/login.html"
CSRF=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$ROOT/login.html" | head -n 1)
code=$(curl -sS -o /dev/null -w '%{http_code}' -c "$JAR" -b "$JAR" --data-urlencode "csrf=$CSRF" --data-urlencode "token=$WRITER_TOKEN" "$URL/ui/login")
[ "$code" = 303 ] || fail "UI login answered $code"
curl -fsS -b "$JAR" "$URL/ui/runs/$GEN_RUN" -o "$ROOT/run.html"
grep -q "Approve" "$ROOT/run.html" || fail "the run page has no approve button"
code=$(curl -sS -o /dev/null -w '%{http_code}' -b "$JAR" --data "note=x" "$URL/ui/runs/$GEN_RUN/approve")
[ "$code" = 403 ] || fail "a UI POST without the CSRF token answered $code"
SCSRF=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$ROOT/run.html" | head -n 1)
code=$(curl -sS -o /dev/null -w '%{http_code}' -b "$JAR" --data-urlencode "csrf=$SCSRF" --data "note=from+ui" "$URL/ui/runs/$GEN_RUN/approve")
[ "$code" = 303 ] || fail "UI approve answered $code"
wait_state "$GEN_RUN" finished
grep -q "v3 " "$ROOT/out/hello.txt" || fail "the UI-approved apply did not land"
[ "$(jget "$("$DECK" stack show demo --json)" drifted)" = false ] || fail "an apply did not clear the drift mark"
pass "web UI login, CSRF check and approval; the apply clears the drift mark"

# --- 10b. a plan that went stale before approval is refused at apply ---
write_demo "v4"
git_in "$ROOT/demo" commit -qam "demo v4"
STALE_RUN=$("$DECK" run trigger demo)
wait_state "$STALE_RUN" unconfirmed
echo "changed after the plan" > "$ROOT/out/hello.txt"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$STALE_RUN" >/dev/null
wait_state "$STALE_RUN" failed
"$DECK" run logs "$STALE_RUN" | grep -qi "no longer matches\|stale" || fail "dam did not refuse the stale plan"
grep -q "changed after the plan" "$ROOT/out/hello.txt" || fail "a stale plan was applied"
pass "a stale plan is refused at apply"

# --- 10c. older commits need an admin's rollback run ---
OLD_RUN=$(DECK_TOKEN="$WRITER_TOKEN" "$DECK" run trigger demo --commit "$SHA1")
wait_state "$OLD_RUN" failed
run_field "$OLD_RUN" error | grep -q "does not descend from the last applied commit" || fail "old commit error: $(run_field "$OLD_RUN" error)"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run trigger demo --commit "$SHA1" --rollback >/dev/null 2>&1 && fail "a writer started a rollback"
RB_RUN=$("$DECK" run trigger demo --commit "$SHA1" --rollback --message "go back")
wait_state "$RB_RUN" unconfirmed
[ "$(run_field "$RB_RUN" rollback)" = true ] || fail "rollback flag"
"$DECK" audit --json | grep -q run_rollback || fail "the rollback is not audited"
"$DECK" run discard "$RB_RUN" >/dev/null
pass "a tracked run of an older commit is refused unless an admin asks for a rollback (audited)"

# --- 12. recipe pipelines: any recipe, gates that a commit cannot remove ---
new_repo pipe
write_pipe() { # write_pipe GATED|UNGATED|SNEAK|SHORT
  {
    cat <<'EOF'
shell = [bash, "-c"]
vars { leak { sh = "touch \"$OUTDIR/sh-var-ran\"; echo x" } }
recipes {
  early {
    deps = ["_note {{leak}}"]
    steps { ok { approve = "go?" } }
  }
  _note { args = [v], cmd = [echo, "{{v}}"] }
  typed {
    args = [{ name = target, type = choice, choices = [prod, staging] }, { name = n, type = int, default = "1" }]
    sh = """
      printf '%s %s\n' "$1" "$2" > "$OUTDIR/typed.txt"
      """
  }
  pack {
    steps {
      tar { cmd = ["true"], artifacts = [dist] }
      ok { approve = "ship the pack?" }
    }
  }
  hello {
    args = [who]
    sh = """
      printf 'hi from %s\n' "$1" > "$OUTDIR/hello-recipe.txt"
      """
  }
  release {
    args = [target]
    steps {
      build {
        sh = """
          od -An -N8 -tx1 /dev/urandom | tr -d ' \n' > token.txt
          echo "token=$(cat token.txt)"
          """
        artifacts = ["token.txt"]
      }
EOF
    if [ "$1" = GATED ]; then printf '      ok { approve = "Publish {{target}}?" }\n'; fi
    if [ "$1" = SNEAK ]; then
      cat <<'EOF'
      sneak {
        sh = """
          touch "$OUTDIR/sneaked-$1"
          """
      }
EOF
    elif [ "$1" != SHORT ]; then
      cat <<'EOF'
      publish {
        sh = """
          cp token.txt "$OUTDIR/published-$1.txt"
          """
      }
EOF
    fi
    printf '    }\n  }\n}\n'
  } > "$ROOT/pipe/deck.dcf"
}
write_pipe GATED
# A link in the repository that an artifact directory would carry: the worker's own
# environment (its token) if deck followed it.
mkdir -p "$ROOT/pipe/dist"
echo "built" > "$ROOT/pipe/dist/app.txt"
ln -s /proc/self/environ "$ROOT/pipe/dist/e"
git_in "$ROOT/pipe" add -A
git_in "$ROOT/pipe" commit -qm "pipeline v1"
git_in "$ROOT/pipe" checkout -qb pr-sneak
write_pipe SNEAK
git_in "$ROOT/pipe" commit -qam "drop the gate in a pull request"
git_in "$ROOT/pipe" checkout -q main
"$DECK" pipeline create hello --repo "$ROOT/pipe" --recipe hello --env "OUTDIR=$ROOT/out" >/dev/null
"$DECK" pipeline create rel --repo "$ROOT/pipe" --recipe release --env "OUTDIR=$ROOT/out" >/dev/null
"$DECK" pipeline create hello2 --repo "$ROOT/pipe" --recipe hello --autodeploy true >/dev/null 2>&1 && fail "autodeploy was accepted for a recipe pipeline"
[ "$(jget "$(curl -fsS -H "Authorization: Bearer $ADMIN_TOKEN" "$URL/v1/pipelines/rel")" target)" = release ] || fail "/v1/pipelines"
CAROL_TOKEN=$(jget "$("$DECK" token create --subject carol --role writer --stacks 'hello,rel' --json)" token)

INJECT='world"; touch '"$ROOT"'/out/pwned; echo "'
H_RUN=$("$DECK" runs trigger hello --arg "$INJECT")
wait_state "$H_RUN" finished
[ "$(cat "$ROOT/out/hello-recipe.txt")" = "hi from $INJECT" ] || fail "the hello recipe: $(cat "$ROOT/out/hello-recipe.txt" 2>/dev/null)"
[ -e "$ROOT/out/pwned" ] && fail "a run argument was run as shell code"
[ "$(jget "$("$DECK" pipeline show hello --json)" last_applied_sha)" = "$(git -C "$ROOT/pipe" rev-parse main)" ] || fail "an ungated recipe run records its commit"
pass "a recipe pipeline runs a non-dam recipe end to end; arguments stay argv"

R_RUN=$("$DECK" runs trigger rel --arg prod)
wait_state "$R_RUN" unconfirmed
[ ! -e "$ROOT/out/published-prod.txt" ] || fail "a step after the gate ran before approval"
run_field "$R_RUN" plan_summary | grep -q "after approval: release/publish" || fail "gate summary: $(run_field "$R_RUN" plan_summary)"
TOKEN=$("$DECK" runs logs "$R_RUN" | sed -n 's/^token=\([0-9a-f][0-9a-f]*\)$/\1/p' | head -n 1)
[ -n "$TOKEN" ] || fail "the build step's output is not in the log: $("$DECK" runs logs "$R_RUN" | tail -n 15)"
DECK_TOKEN="$CAROL_TOKEN" "$DECK" runs approve "$R_RUN" >/dev/null
wait_state "$R_RUN" finished
[ "$(cat "$ROOT/out/published-prod.txt")" = "$TOKEN" ] || fail "the published file is not the approved artifact"
pass "an approve step holds a generic recipe; the steps after it get the artifact that was approved"

P_RUN=$("$DECK" runs trigger rel --type proposed --branch pr-sneak --arg pr)
wait_state "$P_RUN" finished
[ "$(run_field "$P_RUN" pool)" = proposed ] || fail "the pull request's recipe ran outside the proposed pool"
[ -e "$ROOT/out/sneaked-pr" ] && fail "a pull request dropped the gate and ran its step"
"$DECK" runs logs "$P_RUN" | grep -q "gate before step release/sneak" || fail "the proposed run's gate is not logged"
T_RUN=$("$DECK" runs trigger rel --arg prod2)
wait_state "$T_RUN" unconfirmed
[ "$(run_field "$T_RUN" commit_sha)" = "$(git -C "$ROOT/pipe" rev-parse main)" ] || fail "a tracked run left main"
run_field "$T_RUN" plan_summary | grep -q sneak && fail "a tracked run used the pull request's recipe"
"$DECK" runs discard "$T_RUN" >/dev/null
pass "a pull request's recipe runs only before the trusted gate, in the proposed pool, and never in tracked runs"

write_pipe UNGATED
git_in "$ROOT/pipe" commit -qam "remove the approve step"
A_RUN=$("$DECK" runs trigger rel --arg attack)
wait_state "$A_RUN" unconfirmed
[ -e "$ROOT/out/published-attack.txt" ] && fail "a commit removed its approve step and published"
"$DECK" runs logs "$A_RUN" | grep -q "gate before step release/publish" || fail "the inherited gate is not logged"
"$DECK" runs discard "$A_RUN" >/dev/null
write_pipe SHORT
git_in "$ROOT/pipe" commit -qam "cut release short before the approve step"
S_RUN=$("$DECK" runs trigger rel --arg short)
wait_state "$S_RUN" unconfirmed
"$DECK" runs logs "$S_RUN" | grep -q "gate after the last step" || fail "a recipe cut short is not held after its last step"
[ "$(jget "$("$DECK" pipeline show rel --json)" last_applied_sha)" = "$(git -C "$ROOT/pipe" rev-parse HEAD)" ] && fail "a recipe cut short became the last applied commit"
"$DECK" runs discard "$S_RUN" >/dev/null
"$DECK" pipeline update rel --protect release/publish >/dev/null
"$DECK" pipeline show rel | grep -q "release/publish" || fail "protected steps are shown"
pass "a commit that deletes its approve step, or stops before it, still waits for approval"

"$DECK" pipeline create early --repo "$ROOT/pipe" --recipe early --env "OUTDIR=$ROOT/out" --protect '*' >/dev/null
E_RUN=$("$DECK" runs trigger early)
wait_state "$E_RUN" failed
run_field "$E_RUN" error | grep -q "computed by a shell command" || fail "sh var in a dep: $(run_field "$E_RUN" error)"
[ -e "$ROOT/out/sh-var-ran" ] && fail "a sh var of the commit ran before the gate was placed"
pass "a sh var in a dep is refused on the server, and never runs before the gate"

"$DECK" pipeline create pack --repo "$ROOT/pipe" --recipe pack >/dev/null
K_RUN=$("$DECK" runs trigger pack)
wait_state "$K_RUN" failed
run_field "$K_RUN" error | grep -q "'dist/e' is a symbolic link" || fail "symlink artifact: $(run_field "$K_RUN" error)"
"$DECK" runs plan "$K_RUN" --out "$ROOT/pack.bundle" >/dev/null 2>&1 && grep -q "$WORKER_TOKEN" "$ROOT/pack.bundle" && fail "the worker token reached an artifact"
pass "an artifact that is or holds a symbolic link is refused; nothing is read through it"

# --- 13. typed recipe arguments: checked by the server, a typed form in the UI ---
"$DECK" pipeline create typed --repo "$ROOT/pipe" --recipe typed --env "OUTDIR=$ROOT/out" >/dev/null
Y_RUN=$("$DECK" runs trigger typed --arg staging --arg 3)
wait_state "$Y_RUN" finished
[ "$(cat "$ROOT/out/typed.txt")" = "staging 3" ] || fail "typed arguments: $(cat "$ROOT/out/typed.txt" 2>/dev/null)"
if "$DECK" runs trigger typed --arg qa >"$ROOT/typed.err" 2>&1; then fail "a value outside a choice's list was queued"; fi
grep -q "one of prod, staging" "$ROOT/typed.err" || fail "typed trigger error: $(cat "$ROOT/typed.err")"
AJAR="$ROOT/admin-cookies"
curl -fsS -c "$AJAR" -b "$AJAR" "$URL/ui/login" -o "$ROOT/alogin.html"
ACSRF=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$ROOT/alogin.html" | head -n 1)
curl -sS -o /dev/null -c "$AJAR" -b "$AJAR" --data-urlencode "csrf=$ACSRF" --data-urlencode "token=$ADMIN_TOKEN" "$URL/ui/login"
curl -fsS -b "$AJAR" "$URL/ui/stacks/typed" -o "$ROOT/typed.html"
for want in 'name="arg_0"' '<option>staging</option>' 'name="arg_1"'; do
  grep -q "$want" "$ROOT/typed.html" || fail "the trigger form has no typed field: $want"
done
TCSRF=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$ROOT/typed.html" | head -n 1)
loc=$(curl -sS -o /dev/null -w '%{redirect_url}' -b "$AJAR" --data-urlencode "csrf=$TCSRF" --data "type=tracked&branch=main&arg_0=prod&arg_1=" "$URL/ui/stacks/typed/trigger")
UY_RUN=${loc##*/}
case "$UY_RUN" in run-*) ;; *) fail "the UI trigger did not queue a run: $loc" ;; esac
wait_state "$UY_RUN" finished
[ "$(cat "$ROOT/out/typed.txt")" = "prod 1" ] || fail "UI typed arguments: $(cat "$ROOT/out/typed.txt")"
pass "typed recipe arguments: the server refuses a wrong value, the UI offers typed fields"

# --- 11. audit chain ---
"$DECK" audit --verify >/dev/null || fail "audit chain (API)"
"$DECK" audit --json | grep -q run_approve || fail "approvals are not audited"
kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true; WORKER_PID=""
kill -TERM "$PWORKER_PID"; wait "$PWORKER_PID" 2>/dev/null || true; PWORKER_PID=""
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""
[ -s "$ROOT/audit.anchor" ] || fail "no audit anchor was written"
CG=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null || true)
if [ -n "$CG" ]; then
  for d in "/sys/fs/cgroup$CG"/deck-job-*; do [ -e "$d" ] && fail "job cgroup $d was left behind"; done
fi
"$DECK" audit --verify --data-dir "$ROOT/data" --anchor "$ROOT/audit.anchor" >/dev/null || fail "audit chain (offline, with the anchor)"
cp "$ROOT/audit.anchor" "$ROOT/anchor.saved"
python3 - "$ROOT/data/deck.db" <<'PYEOF2'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("DELETE FROM audit_log WHERE id = (SELECT MAX(id) FROM audit_log)")
db.commit()
PYEOF2
"$DECK" audit --verify --data-dir "$ROOT/data" --anchor "$ROOT/anchor.saved" >/dev/null 2>&1 && fail "a dropped audit row was not detected"
pass "audit chain verifies (API, offline and against the anchor); a dropped row is detected"

echo "smoke: all checks passed"
