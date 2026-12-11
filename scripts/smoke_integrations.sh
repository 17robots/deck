#!/usr/bin/env bash
# Integration smoke test: a real `deck server` and `deck worker` talking to mock services
# (tests/mock_services.py) for notifications (webhook, Slack, SMTP with and without TLS).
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
MOCK_PID=""
FAILED=0

cleanup() {
  status=$?
  for p in "$WORKER_PID" "$SERVER_PID" "$MOCK_PID"; do
    if [ -n "$p" ]; then kill -TERM "$p" 2>/dev/null || true; fi
  done
  for p in "$WORKER_PID" "$SERVER_PID" "$MOCK_PID"; do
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
printf '%s\n' "$ADMIN_TOKEN" > "$ROOT/admin.tok"
printf '%s\n' "$HOOK_SECRET" > "$ROOT/hook.secret"
printf '%s\n' "$SMTP_PASSWORD" > "$ROOT/smtp.pw"
printf 'wrong-password\n' > "$ROOT/smtp.badpw"
chmod 600 "$ROOT/admin.tok" "$ROOT/hook.secret" "$ROOT/smtp.pw" "$ROOT/smtp.badpw"

# --- mock services ---
MOCK_HOOK_SECRET="$HOOK_SECRET" MOCK_SMTP_USER=deck MOCK_SMTP_PASSWORD="$SMTP_PASSWORD" \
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

# --- 5. the audit chain still verifies ---
"$DECK" audit --verify >/dev/null || fail "audit chain"
kill -TERM "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true; WORKER_PID=""
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""
pass "audit chain verifies; server stops with deliveries outstanding"
echo "smoke_integrations: all checks passed"
