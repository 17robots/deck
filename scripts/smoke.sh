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
FAILED=0

cleanup() {
  status=$?
  [ -n "$WORKER_PID" ] && kill -TERM "$WORKER_PID" 2>/dev/null || true
  [ -n "$SERVER_PID" ] && kill -TERM "$SERVER_PID" 2>/dev/null || true
  for f in "$ROOT"/out/*.pid; do
    [ -f "$f" ] && kill -KILL "$(cat "$f")" 2>/dev/null || true
  done
  [ -n "$WORKER_PID" ] && wait "$WORKER_PID" 2>/dev/null || true
  [ -n "$SERVER_PID" ] && wait "$SERVER_PID" 2>/dev/null || true
  if [ "$status" -ne 0 ] || [ "$FAILED" -ne 0 ]; then
    echo "--- server log" >&2; tail -n 30 "$ROOT/server.log" >&2 2>/dev/null || true
    echo "--- worker log" >&2; tail -n 30 "$ROOT/worker.log" >&2 2>/dev/null || true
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

# Each slow run gets a new resource name, so every plan has a change to apply.
write_slow() { # write_slow NAME
  cat > "$ROOT/slow/stack.dcf" <<EOF
name = slow
state { path = "$ROOT/state/slow.db" }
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

# --- server and worker ---
"$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/data" --admin-token-file "$ROOT/admin.tok" \
  --github-secret-file "$ROOT/gh.secret" --webhook-secret-file "$ROOT/hook.secret" \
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
WRITER_TOKEN=$(jget "$("$DECK" token create --subject alice --role writer --stacks 'demo,slow' --json)" token)
READER_TOKEN=$(jget "$("$DECK" token create --subject bob --role reader --json)" token)

start_worker() {
  "$DECK" worker --server "$URL" --token-file "$ROOT/worker.tok" --name smoke --work-dir "$ROOT/work" \
    --poll-wait-secs 2 >> "$ROOT/worker.log" 2>&1 &
  WORKER_PID=$!
}
start_worker

"$DECK" stack create demo --repo "$ROOT/demo" --secret DAM_SECRET_greeting=sm0ke-s3cret-v4lue >/dev/null
"$DECK" stack create guarded --repo "$ROOT/guarded" --path infra --policy-file policy/guard.dcf >/dev/null
"$DECK" stack create slow --repo "$ROOT/slow" --timeout 600 >/dev/null
[ "$(jget "$("$DECK" stack show demo --json)" secrets.0)" = DAM_SECRET_greeting ] || fail "stack secrets are listed by name"
"$DECK" stack show demo --json | grep -q sm0ke && fail "a secret value left the server"
pass "stacks created; secret values never returned"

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
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run approve "$RUN" --note "looks good" >/dev/null
wait_state "$RUN" finished
grep -q "v1 sm0ke-s3cret-v4lue" "$ROOT/out/hello.txt" || fail "apply did not write the file with the secret"
"$DECK" run logs "$RUN" | grep -q "applied run" || fail "the apply log is missing"
"$DECK" run logs "$RUN" | grep -q sm0ke && fail "a secret value reached the run log"
[ "$(jget "$("$DECK" stack show demo --json)" last_applied_sha)" = "$SHA1" ] || fail "last applied commit"
pass "push webhook -> plan -> unconfirmed -> approve -> apply -> finished"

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
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run reject "$REJ_RUN" --note "no thanks" >/dev/null
wait_state "$REJ_RUN" discarded
pass "rejected run is discarded"

# --- 6. cancel during apply kills the job's processes ---
CANCEL_RUN=$("$DECK" run trigger slow)
wait_state "$CANCEL_RUN" unconfirmed
"$DECK" run approve "$CANCEL_RUN" >/dev/null
wait_file "$ROOT/out/nap.pid" 30
NAP=$(cat "$ROOT/out/nap.pid")
kill -0 "$NAP" 2>/dev/null || fail "the slow step is not running"
DECK_TOKEN="$WRITER_TOKEN" "$DECK" run cancel "$CANCEL_RUN" >/dev/null
wait_state "$CANCEL_RUN" canceled 30
pid_gone "$NAP" 10 || fail "cancel left the job's process $NAP running"
rm -f "$ROOT/out/nap.pid"
pass "cancel during apply kills the job's process tree"

# --- 7. timeout ---
"$DECK" stack update slow --timeout 3 >/dev/null
write_slow nap2
TO_RUN=$("$DECK" run trigger slow)
wait_state "$TO_RUN" unconfirmed
"$DECK" run approve "$TO_RUN" >/dev/null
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
"$DECK" run approve "$CRASH_RUN" >/dev/null
wait_file "$ROOT/out/nap.pid" 30
kill -KILL "$WORKER_PID"
wait "$WORKER_PID" 2>/dev/null || true
WORKER_PID=""
# The crashed worker's orphaned step is ours to clean up.
kill -KILL "$(cat "$ROOT/out/nap.pid")" 2>/dev/null || true
rm -f "$ROOT/out/nap.pid"
wait_state "$CRASH_RUN" failed 30
run_field "$CRASH_RUN" error | grep -q "worker" || fail "crash error: $(run_field "$CRASH_RUN" error)"
start_worker
pass "a crashed worker's run fails when its lease expires"

# --- 9. generic webhook ---
write_demo "v3"
git_in "$ROOT/demo" commit -qam "demo v3"
printf '{"type":"tracked","message":"generic"}' > "$ROOT/generic.json"
TS=$(date +%s)
printf '%s.' "$TS" > "$ROOT/generic.signed"
cat "$ROOT/generic.json" >> "$ROOT/generic.signed"
GSIG=$(hmac_hex "$HOOK_SECRET" "$ROOT/generic.signed")
code=$(curl -sS -o "$ROOT/hook.out" -w '%{http_code}' -X POST "$URL/v1/webhooks/generic/demo" \
  -H "X-Deck-Timestamp: $TS" -H "X-Deck-Signature: sha256=$GSIG" --data-binary "@$ROOT/generic.json")
[ "$code" = 202 ] || fail "generic webhook answered $code: $(cat "$ROOT/hook.out")"
code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$URL/v1/webhooks/generic/demo" \
  -H "X-Deck-Timestamp: $TS" -H "X-Deck-Signature: sha256=$GSIG" --data-binary "@$ROOT/generic.json")
[ "$code" = 409 ] || fail "a replayed generic webhook answered $code"
GEN_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$GEN_RUN" unconfirmed
pass "generic webhook queues a run; a replay is refused"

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
"$DECK" run approve "$STALE_RUN" >/dev/null
wait_state "$STALE_RUN" failed
"$DECK" run logs "$STALE_RUN" | grep -qi "no longer matches\|stale" || fail "dam did not refuse the stale plan"
grep -q "changed after the plan" "$ROOT/out/hello.txt" || fail "a stale plan was applied"
pass "a stale plan is refused at apply"

# --- 11. audit chain ---
"$DECK" audit --verify >/dev/null || fail "audit chain (API)"
"$DECK" audit --json | grep -q run_approve || fail "approvals are not audited"
kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true; WORKER_PID=""
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""
"$DECK" audit --verify --data-dir "$ROOT/data" >/dev/null || fail "audit chain (offline)"
pass "audit chain verifies (API and offline)"

echo "smoke: all checks passed"
