#!/usr/bin/env bash
# Integration smoke test: a real `deck server` and `deck worker` talking to mock services
# (tests/mock_services.py): notifications (webhook, Slack, SMTP with and without TLS),
# pipeline dependencies, GitHub commit statuses and pull request comments, and sign-in through
# OpenID Connect.
# Nothing here reaches the internet: every service is a mock on the loopback interface.
#
#   scripts/smoke_integrations.sh [path/to/deck]
#
# Needs git, curl, python3 and openssl on PATH. Portable to macOS (bash 3.2, BSD tools).
set -euo pipefail

DECK=${1:-./build/deck}
case "$DECK" in /*) ;; *) DECK="$PWD/$DECK" ;; esac
[ -x "$DECK" ] || { echo "smoke: no deck binary at $DECK" >&2; exit 2; }
for tool in git curl python3 openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "smoke: $tool is required" >&2; exit 2; }
done
HERE=$(cd "$(dirname "$0")/.." && pwd -P)

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deck-smoke-int.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P)
SERVER_PID=""
WORKER_PID=""
PWORKER_PID=""
MOCK_PID=""
FAILED=0

cleanup() {
  status=$?
  for p in "$WORKER_PID" "$PWORKER_PID" "$SERVER_PID" "$MOCK_PID"; do
    if [ -n "$p" ]; then kill -TERM "$p" 2>/dev/null || true; fi
  done
  for p in "$WORKER_PID" "$PWORKER_PID" "$SERVER_PID" "$MOCK_PID"; do
    if [ -n "$p" ]; then wait "$p" 2>/dev/null || true; fi
  done
  if [ "$status" -ne 0 ] || [ "$FAILED" -ne 0 ]; then
    echo "--- server log" >&2; tail -n 30 "$ROOT/server.log" >&2 2>/dev/null || true
    echo "--- worker log" >&2; tail -n 20 "$ROOT/worker.log" >&2 2>/dev/null || true
    echo "--- mock log" >&2; tail -n 20 "$ROOT/mock.log" >&2 2>/dev/null || true
    echo "--- mock events" >&2; tail -n 20 "$ROOT/mock/events.jsonl" >&2 2>/dev/null || true
  fi
  if [ -z "${DECK_SMOKE_KEEP:-}" ]; then rm -rf "$ROOT"; else echo "smoke: kept $ROOT" >&2; fi
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; FAILED=1; exit 1; }

jget() {
  python3 -c '
import json, sys
v = json.loads(sys.argv[1])
for k in sys.argv[2].split("."):
    v = v[int(k)] if isinstance(v, list) else v.get(k, "")
print(str(v).lower() if isinstance(v, bool) else v)
' "$1" "$2"
}
rand() { python3 -c 'import secrets; print(secrets.token_hex(16))'; }

# events WHERE: how many mock events match the Python expression WHERE (over e, a dict).
events() {
  python3 -c '
import json, sys
n = 0
try:
    for line in open(sys.argv[1]):
        e = json.loads(line)
        if eval(sys.argv[2], {}, {"e": e}): n += 1
except FileNotFoundError:
    pass
print(n)
' "$ROOT/mock/events.jsonl" "$1"
}
wait_event() { # wait_event WHERE WHAT [SECONDS]
  i=0
  while [ "$i" -lt $((${3:-30} * 5)) ]; do
    [ "$(events "$1")" -gt 0 ] && return 0
    sleep 0.2
    i=$((i + 1))
  done
  fail "no mock event: $2"
}
delivery() { # delivery CHANNEL FIELD: a field of the newest delivery on CHANNEL
  "$DECK" notify deliveries --json | python3 -c '
import json, sys
for d in json.load(sys.stdin).get("deliveries", []):
    if d["channel"] == sys.argv[1]:
        print(d.get(sys.argv[2], "")); break
' "$1" "$2"
}
wait_delivery() { # wait_delivery CHANNEL STATE [SECONDS]: once it has been tried
  i=0
  while [ "$i" -lt $((${3:-30} * 5)) ]; do
    if [ "$(delivery "$1" state)" = "$2" ] && [ "$(delivery "$1" attempts)" != 0 ]; then return 0; fi
    sleep 0.2
    i=$((i + 1))
  done
  fail "the delivery on $1 is $(delivery "$1" state), wanted $2 ($(delivery "$1" last_error))"
}

mkdir -p "$ROOT/data" "$ROOT/work" "$ROOT/mock" "$ROOT/out"
ADMIN_TOKEN="int-admin-$(rand)"
HOOK_SECRET="hook-$(rand)"
SMTP_PASSWORD="smtp-$(rand)"
GH_TOKEN="ghp_$(rand)"
GH_SECRET="gh-$(rand)"
printf '%s\n' "$ADMIN_TOKEN" > "$ROOT/admin.tok"
printf '%s\n' "$HOOK_SECRET" > "$ROOT/hook.secret"
printf '%s\n' "$SMTP_PASSWORD" > "$ROOT/smtp.pw"
printf 'wrong-password\n' > "$ROOT/smtp.badpw"
printf '%s\n' "$GH_TOKEN" > "$ROOT/gh.token"
printf '%s\n' "$GH_SECRET" > "$ROOT/gh.secret"
OIDC_SECRET="oidc-$(rand)"
printf '%s\n' "$OIDC_SECRET" > "$ROOT/oidc.secret"
chmod 600 "$ROOT/admin.tok" "$ROOT/hook.secret" "$ROOT/smtp.pw" "$ROOT/smtp.badpw" "$ROOT/gh.token" "$ROOT/gh.secret" "$ROOT/oidc.secret"

# --- mock services ---
MOCK_HOOK_SECRET="$HOOK_SECRET" MOCK_SMTP_USER=deck MOCK_SMTP_PASSWORD="$SMTP_PASSWORD" MOCK_GITHUB_TOKEN="$GH_TOKEN" \
  MOCK_OIDC_CLIENT_ID=deck-smoke MOCK_OIDC_CLIENT_SECRET="$OIDC_SECRET" \
  python3 "$HERE/tests/mock_services.py" "$ROOT/mock" > "$ROOT/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 150); do [ -s "$ROOT/mock/ports.json" ] && break; sleep 0.1; done
[ -s "$ROOT/mock/ports.json" ] || fail "the mock services did not start"
PORTS=$(cat "$ROOT/mock/ports.json")
HP=$(jget "$PORTS" http)
MOCK="http://127.0.0.1:$HP"
pass "mock services up (HTTP on $HP; SMTP plain, STARTTLS and TLS)"

# --- a repository of recipes ---
mkdir -p "$ROOT/pipe"
git -C "$ROOT/pipe" init -q
git -C "$ROOT/pipe" symbolic-ref HEAD refs/heads/main
cat > "$ROOT/pipe/deck.dcf" <<'EOF'
shell = [sh, "-c"]
recipes {
  ok { sh = "echo fine" }
  gated {
    steps {
      build { sh = "echo built" }
      ship { approve = "Ship it?" }
      done { sh = "echo shipped" }
    }
  }
  boom { sh = "echo going down; exit 3" }
  produce {
    sh = """
      echo "URL=https://app.example/7" >> "$DECK_OUTPUT"
      echo "TOKEN=$DEPLOY_TOKEN" >> "$DECK_OUTPUT"
      echo "not a line" >> "$DECK_OUTPUT"
      """
  }
  consume {
    sh = """
      printf '%s %s %s %s\n' "$DECK_IN_URL" "$DECK_UPSTREAM" "$DECK_UPSTREAM_RUN" "$DECK_IN_TOKEN" > "$OUTDIR/consumed.txt"
      """
  }
}
EOF
git -C "$ROOT/pipe" add -A
git -C "$ROOT/pipe" -c user.name=smoke -c user.email=smoke@example.invalid -c commit.gpgsign=false commit -qm "recipes"

# --- server and worker ---
"$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/data" --admin-token-file "$ROOT/admin.tok" \
  --public-url https://deck.example.invalid --outbound-ca "$ROOT/mock/ca.pem" \
  --github-secret-file "$ROOT/gh.secret" --github-token-file "$ROOT/gh.token" --github-api "$MOCK" \
  --oidc-issuer "$MOCK" --oidc-client-id deck-smoke --oidc-client-secret-file "$ROOT/oidc.secret" \
  --oidc-label "Mock ID" --oidc-api-tokens \
  --poll-wait-secs 2 --port-file "$ROOT/port" > "$ROOT/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do [ -s "$ROOT/port" ] && break; sleep 0.1; done
[ -s "$ROOT/port" ] || fail "the server did not start"
URL="http://127.0.0.1:$(tr -d '[:space:]' < "$ROOT/port")"
export DECK_SERVER="$URL" DECK_TOKEN="$ADMIN_TOKEN"
WORKER_TOKEN=$(jget "$("$DECK" token create --subject int-worker --role worker --json)" token)
WRITER_TOKEN=$(jget "$("$DECK" token create --subject wanda --role writer --stacks '*' --json)" token)
read -r -a WORKER_FLAGS <<< "${DECK_SMOKE_WORKER_FLAGS:-}"
DECK_WORKER_TOKEN="$WORKER_TOKEN" "$DECK" worker --server "$URL" --name int --work-dir "$ROOT/work" \
  --poll-wait-secs 2 ${WORKER_FLAGS[@]+"${WORKER_FLAGS[@]}"} >> "$ROOT/worker.log" 2>&1 &
WORKER_PID=$!
PWORKER_TOKEN=$(jget "$("$DECK" token create --subject int-proposed --role worker --pool proposed --json)" token)
DECK_WORKER_TOKEN="$PWORKER_TOKEN" "$DECK" worker --server "$URL" --name int-proposed --work-dir "$ROOT/pwork" \
  --poll-wait-secs 2 >> "$ROOT/pworker.log" 2>&1 &
PWORKER_PID=$!
for p in ok gated boom; do "$DECK" pipeline create "$p" --repo "$ROOT/pipe" --recipe "$p" >/dev/null; done
pass "server, worker and three recipe pipelines"

run_field() { jget "$("$DECK" run show "$1" --json)" "run.$2"; }
wait_state() { # wait_state RUN STATE
  i=0
  while [ "$i" -lt 300 ]; do
    s=$(run_field "$1" state)
    [ "$s" = "$2" ] && return 0
    case "$s" in finished|failed|discarded|canceled) fail "run $1 ended $s, wanted $2: $(run_field "$1" error)";; esac
    sleep 0.2
    i=$((i + 1))
  done
  fail "run $1 stuck in $(run_field "$1" state), wanted $2"
}

# --- 1. channels: checked, admin only, their secrets never shown ---
SLACK_PATH="/slack/T0SMOKE/B0SMOKE/$(rand)"
"$DECK" notify set hook --kind webhook --url "$MOCK/hook/all" --secret-file "$ROOT/hook.secret" --events '*' >/dev/null
"$DECK" notify set chat --kind slack --url "$MOCK$SLACK_PATH" --events run.failed --stacks 'boom' >/dev/null
"$DECK" notify set mail --kind email --url "smtps://deck@localhost:$(jget "$PORTS" smtps)" --secret-file "$ROOT/smtp.pw" \
  --from deck@example.com --to ops@example.com,lead@example.com --events run.waiting >/dev/null
"$DECK" notify set mail-starttls --kind email --url "smtp://deck@localhost:$(jget "$PORTS" starttls)" --secret-file "$ROOT/smtp.pw" \
  --from deck@example.com --to ops@example.com --events run.applied --stacks ok >/dev/null
if "$DECK" notify set x --kind webhook --url "http://hooks.example.invalid/x" --events '*' >/dev/null 2>&1; then fail "a plain-HTTP webhook to another host was accepted"; fi
if "$DECK" notify set x --kind webhook --url "http://127.0.0.1.nip.io/x" --events '*' >/dev/null 2>&1; then fail "a host named like a loopback address got plain HTTP"; fi
if "$DECK" notify set x --kind email --url "smtp+insecure://mail.example.invalid" --from a@example.com --to b@example.com --events '*' >/dev/null 2>&1; then fail "plain SMTP to another host was accepted"; fi
if "$DECK" notify set x --kind webhook --url "$MOCK/hook/x" --secret on-the-command-line --events '*' >/dev/null 2>&1; then fail "a secret on the command line was accepted"; fi
if "$DECK" notify set x --kind email --url "smtps://deck@localhost:1" --from a@example.com --to b@example.com --events '*' >/dev/null 2>&1; then fail "an SMTP user without a password was accepted"; fi
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" notify set x --kind webhook --url "$MOCK/hook/x" --events '*' >/dev/null 2>&1; then fail "a writer set up a channel"; fi
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" notify list >/dev/null 2>&1; then fail "a writer listed the channels"; fi
LIST=$("$DECK" notify list --json)
case "$LIST$("$DECK" audit --json)" in *T0SMOKE*|*"$HOOK_SECRET"*|*"$SMTP_PASSWORD"*) fail "a channel's URL path or secret was shown: $LIST";; esac
[ "$(jget "$LIST" channels.1.target)" = "http://127.0.0.1:$HP/..." ] || fail "a channel's target: $(jget "$LIST" channels.1.target)"
python3 - "$ROOT/data/deck.db" "$HOOK_SECRET" "$SMTP_PASSWORD" "T0SMOKE" <<'PYEOF'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for row in db.execute("SELECT * FROM channels"):
    for v in row:
        for s in sys.argv[2:]:
            assert s not in str(v), "a channel secret is stored in the clear"
PYEOF
pass "channels are admin-only and checked; URLs and secrets are sealed and never shown"

# --- 2. run events reach the channels that want them ---
OK_RUN=$("$DECK" run trigger ok --message "smoke ok")
wait_state "$OK_RUN" finished
G_RUN=$("$DECK" run trigger gated)
wait_state "$G_RUN" unconfirmed
B_RUN=$("$DECK" run trigger boom)
wait_state "$B_RUN" failed

wait_event "e['kind'] == 'webhook' and e['event'] == 'run.applied' and e['body']['run']['id'] == '$OK_RUN'" "run.applied webhook"
wait_event "e['kind'] == 'webhook' and e['event'] == 'run.waiting' and e['body']['run']['id'] == '$G_RUN'" "run.waiting webhook"
wait_event "e['kind'] == 'webhook' and e['event'] == 'run.failed' and e['body']['run']['id'] == '$B_RUN'" "run.failed webhook"
[ "$(events "e['kind'] == 'webhook' and e['sig_ok'] is not True")" = 0 ] || fail "a webhook without a valid signature"
[ "$(events "e['kind'] == 'webhook' and e['event'] == 'run.waiting' and e['body']['run']['url'] == 'https://deck.example.invalid/ui/runs/$G_RUN' and e['body']['pipeline'] == 'gated'")" = 1 ] \
  || fail "the run.waiting webhook carries the run's link"
pass "webhooks: signed (HMAC over timestamp and body), one per event, with a link to the run"

wait_event "e['kind'] == 'slack' and '$B_RUN' in e['body']['text'] and 'exit' in e['body']['text']" "Slack message for the failed run"
[ "$(events "e['kind'] == 'slack'")" = 1 ] || fail "the Slack channel got events it did not ask for"
[ "$(events "e['kind'] == 'slack' and e['path'] == '$SLACK_PATH'")" = 1 ] || fail "the Slack message went elsewhere"
pass "Slack: only the events and pipelines the channel asked for"

wait_event "e['kind'] == 'smtp' and e['tls'] and e['port'] == $(jget "$PORTS" smtps) and '$G_RUN' in e['data']" "mail over TLS for the waiting run"
wait_event "e['kind'] == 'smtp' and e['tls'] and e['port'] == $(jget "$PORTS" starttls) and '$OK_RUN' in e['data']" "mail over STARTTLS for the applied run"
[ "$(events "e['kind'] == 'smtp' and e['rcpts'] == ['<ops@example.com>', '<lead@example.com>'] and 'Subject: [deck]' in e['data'] and 'waits for 1 approval' in e['data']")" = 1 ] \
  || fail "the mail's recipients or text"
[ "$(events "e['kind'] == 'smtp_auth' and not e['tls']")" = 0 ] || fail "an SMTP password was sent before TLS"
pass "email: over TLS (smtps:// and STARTTLS), checked against --outbound-ca, AUTH only inside TLS"

# --- 3. failures: recorded, retried, never sent in the clear ---
"$DECK" notify set nostarttls --kind email --url "smtp://deck@localhost:$(jget "$PORTS" smtp)" --secret-file "$ROOT/smtp.pw" \
  --from deck@example.com --to ops@example.com --events run.failed --stacks none >/dev/null
"$DECK" notify set inject --kind email --url "smtp://deck@localhost:$(jget "$PORTS" inject)" --secret-file "$ROOT/smtp.pw" \
  --from deck@example.com --to ops@example.com --events run.failed --stacks none >/dev/null
"$DECK" notify set badpw --kind email --url "smtps://deck@localhost:$(jget "$PORTS" smtps)" --secret-file "$ROOT/smtp.badpw" \
  --from deck@example.com --to ops@example.com --events run.failed --stacks none >/dev/null
"$DECK" notify set flaky --kind webhook --url "$MOCK/hook/flaky" --events run.failed --stacks none >/dev/null
curl -fsS -X POST "$MOCK/control/fail?path=/hook/flaky&times=1" >/dev/null
for c in nostarttls inject badpw flaky; do "$DECK" notify test "$c" >/dev/null; done
wait_delivery flaky pending
[ "$(delivery flaky attempts)" = 1 ] || fail "the flaky delivery's attempts: $(delivery flaky attempts)"
delivery flaky last_error | grep -q 503 || fail "the flaky delivery's error: $(delivery flaky last_error)"
wait_delivery nostarttls pending
delivery nostarttls last_error | grep -q STARTTLS || fail "no STARTTLS: $(delivery nostarttls last_error)"
wait_delivery inject pending
delivery inject last_error | grep -q "before TLS" || fail "STARTTLS injection: $(delivery inject last_error)"
wait_delivery badpw pending
delivery badpw last_error | grep -q AUTH || fail "a wrong SMTP password: $(delivery badpw last_error)"
[ "$(events "e['kind'] == 'smtp_auth' and e['port'] in ($(jget "$PORTS" smtp), $(jget "$PORTS" inject))")" = 0 ] || fail "a password went to a server that did not do TLS"
[ "$(events "e['kind'] == 'smtp' and e['port'] in ($(jget "$PORTS" smtp), $(jget "$PORTS" inject))")" = 0 ] || fail "mail went out without TLS"
"$DECK" notify deliveries --json | grep -q "$SMTP_PASSWORD" && fail "a delivery error shows the SMTP password"
"$DECK" audit --json | python3 -c '
import json, sys
rows = [e for e in json.load(sys.stdin).get("audit", []) if e.get("action") == "delivery"]
assert any(e["target"] == "hook" and e["outcome"] == "ok" for e in rows), "no audited delivery"
assert any(e["target"] == "badpw" and e["outcome"] == "retry" and "AUTH" in e["detail"] for e in rows), "no audited failure"
' || fail "deliveries are not in the audit log"
pass "failed deliveries are retried later and audited; no mail or password without TLS; STARTTLS injection refused"

# --- 4. pipeline dependencies: a run after an upstream applies, with its outputs ---
"$DECK" pipeline create produce --repo "$ROOT/pipe" --recipe produce --secret DEPLOY_TOKEN=d3ploy-t0ken-value >/dev/null
"$DECK" pipeline create consume --repo "$ROOT/pipe" --recipe consume --after produce --env "OUTDIR=$ROOT/out" >/dev/null
if "$DECK" pipeline update produce --after consume >"$ROOT/cycle.err" 2>&1; then fail "a dependency cycle was accepted"; fi
grep -q "produce -> consume -> produce" "$ROOT/cycle.err" || fail "the cycle is not named: $(cat "$ROOT/cycle.err")"
if "$DECK" pipeline delete produce >/dev/null 2>&1; then fail "an upstream was deleted while a pipeline runs after it"; fi
"$DECK" pipeline show consume | grep -q "runs after: *produce" || fail "pipeline show: runs after"
P_RUN=$("$DECK" run trigger produce)
wait_state "$P_RUN" finished
i=0
C_RUN=""
while [ "$i" -lt 100 ] && [ -z "$C_RUN" ]; do
  C_RUN=$("$DECK" run list --stack consume --json | python3 -c 'import json,sys; r=json.load(sys.stdin).get("runs",[]); print(r[0]["id"] if r else "")')
  [ -n "$C_RUN" ] || sleep 0.2
  i=$((i + 1))
done
[ -n "$C_RUN" ] || fail "no run of the downstream pipeline"
wait_state "$C_RUN" finished
[ "$(cat "$ROOT/out/consumed.txt")" = "https://app.example/7 produce $P_RUN [redacted]" ] || fail "the downstream run's inputs: $(cat "$ROOT/out/consumed.txt")"
SHOWC=$("$DECK" run show "$C_RUN" --json)
if [ "$(jget "$SHOWC" run.trigger)" != upstream ] || [ "$(jget "$SHOWC" inputs.upstream)" != produce ]; then fail "the downstream run's record: $SHOWC"; fi
"$DECK" run logs "$P_RUN" | grep -q "DECK_OUTPUT line 3" || fail "a bad DECK_OUTPUT line is not reported"
"$DECK" run show "$P_RUN" --json | grep -q d3ploy && fail "a secret in an output was stored"
pass "a pipeline runs after its upstream applies, with its outputs (secrets redacted); cycles refused"

# --- 5. GitHub: commit statuses, and one comment per pull request kept up to date ---
git_c() { git -C "$ROOT/gh" -c user.name=smoke -c user.email=smoke@example.invalid -c commit.gpgsign=false "$@"; }
mkdir -p "$ROOT/gh"
git -C "$ROOT/gh" init -q
git -C "$ROOT/gh" symbolic-ref HEAD refs/heads/main
cat > "$ROOT/gh/deck.dcf" <<'EOF'
shell = [sh, "-c"]
recipes {
  deploy {
    steps {
      build { sh = "echo 'built <b>@everyone</b>'" }
      ship { approve = "Ship it?" }
      done { sh = "echo shipped" }
    }
  }
}
EOF
git_c add -A
git_c commit -qm "deploy"
GH_MAIN=$(git -C "$ROOT/gh" rev-parse HEAD)
git_c checkout -qb feature
echo "// v2" >> "$ROOT/gh/deck.dcf"
git_c commit -qam "v2"
GH_PR1=$(git -C "$ROOT/gh" rev-parse HEAD)
git_c checkout -q main
"$DECK" pipeline create ghp --repo "$ROOT/gh" --recipe deploy --github-repo acme/app >/dev/null
github_pr() { # github_pr ACTION SHA: a signed pull_request delivery for PR 7
  cat > "$ROOT/pr.json" <<EOF
{"action":"$1","number":7,
 "pull_request":{"number":7,"title":"try v2","user":{"login":"dev"},
   "head":{"ref":"feature","sha":"$2","repo":{"full_name":"acme/app"}},
   "base":{"ref":"main","sha":"$GH_MAIN","repo":{"full_name":"acme/app"}}},
 "repository":{"full_name":"acme/app","clone_url":"$ROOT/gh"}}
EOF
  sig=$(python3 -c 'import hashlib, hmac, sys; print(hmac.new(sys.argv[1].encode(), open(sys.argv[2], "rb").read(), hashlib.sha256).hexdigest())' "$GH_SECRET" "$ROOT/pr.json")
  curl -sS -o "$ROOT/hook.out" -w '%{http_code}' -X POST "$URL/v1/webhooks/github" -H 'X-GitHub-Event: pull_request' \
    -H "X-GitHub-Delivery: $(rand)" -H "X-Hub-Signature-256: sha256=$sig" -H 'Content-Type: application/json' --data-binary "@$ROOT/pr.json"
}
code=$(github_pr opened "$GH_PR1")
[ "$code" = 202 ] || fail "pull_request webhook answered $code: $(cat "$ROOT/hook.out")"
PR1_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$PR1_RUN" finished
wait_event "e['kind'] == 'github' and e['path'] == '/repos/acme/app/statuses/$GH_PR1' and e['body']['state'] == 'success' and e['body']['context'] == 'deck/ghp'" "a success status for the pull request's head"
[ "$(events "e['kind'] == 'github' and e['body'].get('target_url') == 'https://deck.example.invalid/ui/runs/$PR1_RUN' and e['version'] == '2022-11-28' and e['accept'] == 'application/vnd.github+json'")" -ge 1 ] || fail "the status links the run"
wait_event "e['kind'] == 'github' and e['method'] == 'POST' and e['path'] == '/repos/acme/app/issues/7/comments' and '<!-- deck:ghp -->' in e['body']['body'] and '$PR1_RUN' in e['body']['body']" "a comment on the pull request"
git_c checkout -q feature
echo "// v3" >> "$ROOT/gh/deck.dcf"
git_c commit -qam "v3"
GH_PR2=$(git -C "$ROOT/gh" rev-parse HEAD)
git_c checkout -q main
code=$(github_pr synchronize "$GH_PR2")
[ "$code" = 202 ] || fail "synchronize answered $code"
PR2_RUN=$(jget "$(cat "$ROOT/hook.out")" runs.0)
wait_state "$PR2_RUN" finished
wait_event "e['kind'] == 'github' and e['method'] == 'PATCH' and e['path'] == '/repos/acme/app/issues/comments/1001' and '$PR2_RUN' in e['body']['body']" "the comment updated in place"
[ "$(events "e['kind'] == 'github' and e['method'] == 'POST' and e['path'].endswith('/comments')")" = 1 ] || fail "a second comment was posted"
[ "$(events "e['kind'] == 'github_unauthorized'")" = 0 ] || fail "a GitHub request without the token"
pass "GitHub: statuses for a pull request's runs, one comment kept up to date"

T_GH=$("$DECK" run trigger ghp)
wait_state "$T_GH" unconfirmed
wait_event "e['kind'] == 'github' and e['path'] == '/repos/acme/app/statuses/$GH_MAIN' and e['body']['state'] == 'pending' and 'waiting for 1 approval' in e['body']['description']" "a status for the tracked run waiting for approval"
# A token that stops working: the request fails (401 is final), and the file is read again
# for the next one.
printf 'ghp_revoked\n' > "$ROOT/gh.token"
"$DECK" run discard "$T_GH" >/dev/null
wait_event "e['kind'] == 'github_unauthorized'" "the revoked token reaching the mock"
gh_failed() {
  "$DECK" notify deliveries --json | python3 -c '
import json, sys
d = [x for x in json.load(sys.stdin)["deliveries"] if x["kind"] == "github_status" and x["run_id"] == sys.argv[1]]
sys.exit(0 if d and d[0]["state"] == "failed" and "401" in d[0]["last_error"] else 1)' "$1"
}
i=0
while [ "$i" -lt 100 ] && ! gh_failed "$T_GH"; do sleep 0.2; i=$((i + 1)); done
[ "$i" -lt 100 ] || fail "a refused GitHub request is not recorded as failed"
printf '%s\n' "$GH_TOKEN" > "$ROOT/gh.token"
T_GH2=$("$DECK" run trigger ghp)
wait_state "$T_GH2" unconfirmed
wait_event "e['kind'] == 'github' and e['body'].get('target_url', '').endswith('$T_GH2')" "a status after the token file was fixed"
"$DECK" run discard "$T_GH2" >/dev/null
for f in "$ROOT/server.log" "$ROOT/worker.log" "$ROOT/pworker.log"; do
  if grep -q "$GH_TOKEN" "$f"; then fail "the GitHub token is in $f"; fi
done
if { "$DECK" notify deliveries --json; "$DECK" audit --json --limit 1000; "$DECK" run logs "$PR1_RUN"; } | grep -q "$GH_TOKEN"; then fail "the GitHub token was shown"; fi
pass "GitHub: a revoked token fails the request, the token file is read again, the token is never shown"

# --- 6. sign-in through OpenID Connect: mapped and granted people only, every check enforced ---
cat > "$ROOT/oidc_login.py" <<'EOF'
# oidc_login.py DECK_URL PUBLIC_URL HINT [ATTACK]: a browser's sign-in, by hand (no redirects
# followed, cookies kept per host). Prints JSON: each step's status, whether a session cookie
# was set, and whether that session reaches /ui.
import http.client, json, re, sys, urllib.parse

deck, public, hint = sys.argv[1], sys.argv[2], sys.argv[3]
attack = sys.argv[4] if len(sys.argv) > 4 else ""

def get(url, cookie=""):
    u = urllib.parse.urlsplit(url)
    c = http.client.HTTPConnection(u.hostname, u.port, timeout=20)
    c.request("GET", u.path + ("?" + u.query if u.query else ""), headers={"Cookie": cookie} if cookie else {})
    r = c.getresponse()
    body = r.read().decode(errors="replace")
    cookies = {}
    for k, v in r.getheaders():
        if k.lower() == "set-cookie":
            name, _, rest = v.partition("=")
            cookies[name] = (rest.split(";")[0], v)
    return r.status, r.getheader("Location", ""), cookies, body

out = {}
s, loc, ck, _ = get(deck + "/ui/oidc/start?login_hint=" + urllib.parse.quote(hint))
out["start"] = s
state_cookie = ck.get("deck_oidc", ("", ""))
out["state_cookie"] = state_cookie[1]
s, back, _, _ = get(loc)
out["authorize"] = s
if not back.startswith(public + "/ui/oidc/callback?"):
    out["error"] = "the provider sent the browser to " + back
    print(json.dumps(out)); sys.exit(0)
callback = deck + back[len(public):]
cookie = "deck_oidc=" + state_cookie[0]
if attack == "other_state":
    cookie = "deck_oidc=" + "0" * 64
elif attack == "no_cookie":
    cookie = ""
elif attack == "swap_state":
    callback = re.sub(r"state=[0-9a-f]+", "state=" + "1" * 64, callback)
    cookie = "deck_oidc=" + "1" * 64
elif attack == "tamper":
    v = state_cookie[0]
    i = len(v) - 3
    cookie = "deck_oidc=" + v[:i] + ("0" if v[i] != "0" else "1") + v[i + 1:]
s, _, ck, body = get(callback, cookie)
out["callback"] = s
out["error_text"] = " ".join(re.findall(r'<p class="error">(.*?)</p>', body))
sid = ck.get("deck_session", ("", ""))[0]
out["session"] = bool(sid)
if sid:
    s, _, _, page = get(deck + "/ui", "deck_session=" + sid)
    out["ui"] = s
    m = re.search(r'<span class="muted">([^<]*)</span><form method="post" action="/ui/logout"', page)
    out["who"] = m.group(1) if m else ""
    out["sid"] = sid
if attack == "replay":
    s, _, ck, _ = get(callback, cookie)
    out["replay"] = s
    out["replay_session"] = "deck_session" in ck
print(json.dumps(out))
EOF
oidc_login() { python3 "$ROOT/oidc_login.py" "$URL" https://deck.example.invalid "$@"; }

L=$(oidc_login carol)
if ! { [ "$(jget "$L" start)" = 302 ] || [ "$(jget "$L" start)" = 303 ]; }; then fail "sign-in start: $L"; fi
case "$(jget "$L" state_cookie)" in *HttpOnly*SameSite=Lax*|*SameSite=Lax*HttpOnly*) ;; *) fail "the state cookie: $(jget "$L" state_cookie)";; esac
if ! { [ "$(jget "$L" callback)" = 403 ] && [ "$(jget "$L" session)" = false ]; }; then fail "an unmapped person was let in: $L"; fi
case "$(jget "$L" error_text)" in *"deck identity map oidc:sub-carol"*) ;; *) fail "the refusal does not say what to do: $L";; esac
"$DECK" identity map oidc:sub-carol carol >/dev/null
L=$(oidc_login carol)
if ! { [ "$(jget "$L" callback)" = 403 ] && [ "$(jget "$L" session)" = false ]; }; then fail "a person without a role was let in: $L"; fi
case "$(jget "$L" error_text)" in *"deck user grant carol"*) ;; *) fail "the refusal does not say what to do: $L";; esac
if DECK_TOKEN="$WRITER_TOKEN" "$DECK" user grant carol --role admin >/dev/null 2>&1; then fail "a writer granted a role"; fi
"$DECK" user grant carol --role writer --stacks 'ok' >/dev/null
"$DECK" user list | grep -q "^carol .*writer .*ok" || fail "user list: $("$DECK" user list)"
"$DECK" identity list | grep -q "^oidc:$MOCK#sub-carol " || fail "the mapping does not name its issuer: $("$DECK" identity list)"
if "$DECK" identity map "oidc:https://other-idp.example#sub-carol" carol >/dev/null 2>&1; then fail "a mapping for another issuer was taken"; fi
L=$(oidc_login carol replay)
if ! { [ "$(jget "$L" callback)" = 200 ] && [ "$(jget "$L" session)" = true ]; }; then fail "a granted person cannot sign in: $L"; fi
if ! { [ "$(jget "$L" ui)" = 200 ] && [ "$(jget "$L" who)" = "carol (writer)" ]; }; then fail "the session's page: $L"; fi
if ! { [ "$(jget "$L" replay)" != 200 ] && [ "$(jget "$L" replay_session)" = false ]; }; then fail "the same callback worked twice: $L"; fi
CAROL_SID=$(jget "$L" sid)
ui_status() { curl -s -o /dev/null -w '%{http_code}' -H "Cookie: deck_session=$1" "$URL/ui"; }
[ "$(ui_status "$CAROL_SID")" = 200 ] || fail "carol's session"
pass "sign-in: unmapped and ungranted people refused with what to do; a granted person signs in once per code"

denied_for() { # denied_for TEXT: the newest refused sign-in's audited reason holds TEXT
  "$DECK" audit --json --limit 5 | python3 -c '
import json, sys
d = [a for a in json.load(sys.stdin)["audit"] if a["action"] == "ui_login" and a["outcome"] == "denied"]
sys.exit(0 if d and sys.argv[1] in max(d, key=lambda a: a["id"])["detail"] else 1)' "$1"
}
denied_for "already used" || fail "the replayed callback was refused for another reason: $("$DECK" audit --json --limit 2)"
for attack in other_state no_cookie swap_state tamper; do
  L=$(oidc_login carol "$attack")
  if ! { [ "$(jget "$L" callback)" = 400 ] && [ "$(jget "$L" session)" = false ]; }; then fail "sign-in with $attack: $L"; fi
  denied_for "does not match" || fail "sign-in with $attack was refused for another reason"
done
for case_ in "wrong_aud:another client" "expired:expired" "wrong_nonce:nonce does not match" "wrong_iss:another issuer" \
  "alg_none:algorithm 'none'" "bad_sig:signature does not verify" "no_id_token:no ID token"; do
  mode=${case_%%:*}
  L=$(oidc_login "carol:$mode")
  case "$(jget "$L" callback)" in 401|502) ;; *) fail "a token with $mode: $L";; esac
  [ "$(jget "$L" session)" = false ] || fail "a session from a token with $mode"
  denied_for "${case_#*:}" || fail "a token with $mode was refused for another reason: $("$DECK" audit --json --limit 1)"
done
[ "$(events "e['kind'] == 'oidc_token_refused'")" = 0 ] || fail "deck sent the provider a bad client, code or PKCE verifier"
pass "sign-in: a state from another browser, a forged or changed state cookie, and tokens for another client, expired, replayed across sign-ins, from another issuer, unsigned or forged, all refused"

mint() { jget "$(curl -sf "$MOCK/mint?user=$1&mode=${2:-}")" id_token; }
api_status() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "$URL/v1/stacks"; }
[ "$(api_status "$(mint carol)")" = 200 ] || fail "an ID token for the API"
[ "$(jget "$(curl -s -H "Authorization: Bearer $(mint carol)" "$URL/v1/whoami")" subject)" = carol ] || fail "whoami with an ID token"
for mode in wrong_aud expired alg_none bad_sig unknown_kid; do
  [ "$(api_status "$(mint carol "$mode")")" = 401 ] || fail "an API ID token with $mode was accepted"
done
[ "$(api_status "$(mint dave)")" = 401 ] || fail "an unmapped person's ID token was accepted"
L=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $(mint carol)" -H 'Content-Type: application/json' -d '{"subject":"carol","role":"admin"}' "$URL/v1/users")
[ "$L" = 403 ] || fail "a writer's ID token granted a role ($L)"
pass "API: ID tokens for deck's client work as bearer tokens, within the person's role; bad ones refused"

"$DECK" user revoke carol >/dev/null
[ "$(ui_status "$CAROL_SID")" != 200 ] || fail "carol's session outlived her grant"
[ "$(api_status "$(mint carol)")" = 401 ] || fail "carol's ID token outlived her grant"
"$DECK" user grant carol --role reader >/dev/null
L=$(oidc_login carol)
[ "$(jget "$L" who)" = "carol (reader)" ] || fail "signing in again: $L"
"$DECK" identity unmap oidc:sub-carol >/dev/null
[ "$(ui_status "$(jget "$L" sid)")" != 200 ] || fail "carol's session outlived her mapping"
if grep -q "$OIDC_SECRET" "$ROOT/server.log"; then fail "the client secret is in the server log"; fi
if { "$DECK" audit --json --limit 1000; "$DECK" user list --json; } | grep -q "$OIDC_SECRET"; then fail "the client secret was shown"; fi
[ "$(events "e['kind'] == 'oidc_token'")" -ge 8 ] || fail "the mock saw too few code exchanges"
"$DECK" audit --json --limit 1000 | python3 -c '
import json, sys
sys.exit(0 if any(a["action"] == "ui_login" and a["target"] == "oidc:" + sys.argv[1] + "#sub-carol" and a["outcome"] == "denied" for a in json.load(sys.stdin)["audit"]) else 1)' "$MOCK" || fail "refused sign-ins are not audited"
pass "sign-in: revoking the grant or unmapping the identity ends sessions at once; the client secret is never shown"

# --- 7. the audit chain still verifies ---
"$DECK" audit --verify >/dev/null || fail "audit chain"
kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true; WORKER_PID=""
kill -TERM "$PWORKER_PID"; wait "$PWORKER_PID" 2>/dev/null || true; PWORKER_PID=""
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""
pass "audit chain verifies; server stops with deliveries outstanding"
echo "smoke_integrations: all checks passed"
