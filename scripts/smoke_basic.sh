#!/usr/bin/env bash
# Server-only smoke test, for release builds on machines without dam: the API, roles,
# webhooks' signature checks, the web UI's login and CSRF check, and the audit chain.
# scripts/smoke.sh is the full suite with a worker running dam.
#
#   scripts/smoke_basic.sh [path/to/deck]
set -euo pipefail

DECK=${1:-./build/deck}
case "$DECK" in /*) ;; *) DECK="$PWD/$DECK" ;; esac
[ -x "$DECK" ] || { echo "smoke: no deck binary at $DECK" >&2; exit 2; }
for tool in curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "smoke: $tool is required" >&2; exit 2; }
done

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deck-smoke-basic.XXXXXX")
SERVER_PID=""
cleanup() {
  status=$?
  if [ -n "$SERVER_PID" ]; then kill -TERM "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$SERVER_PID" ]; then wait "$SERVER_PID" 2>/dev/null || true; fi
  [ "$status" -ne 0 ] && tail -n 30 "$ROOT/server.log" >&2 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; exit 1; }
jget() {
  python3 -c '
import json, sys
v = json.loads(sys.argv[1])
for k in sys.argv[2].split("."):
    v = v[int(k)] if isinstance(v, list) else v.get(k, "")
print(str(v).lower() if isinstance(v, bool) else v)
' "$1" "$2"
}

[ "$("$DECK" version | awk '{print $1}')" = deck ] || fail "deck version"
ADMIN_TOKEN="basic-admin-$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
printf '%s\n' "$ADMIN_TOKEN" > "$ROOT/admin.tok"
printf 'gh-secret-value\n' > "$ROOT/gh.secret"
"$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/data" --admin-token-file "$ROOT/admin.tok" \
  --github-secret-file "$ROOT/gh.secret" --poll-wait-secs 1 --port-file "$ROOT/port" > "$ROOT/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do [ -s "$ROOT/port" ] && break; sleep 0.1; done
[ -s "$ROOT/port" ] || fail "the server did not start"
URL="http://127.0.0.1:$(tr -d '[:space:]' < "$ROOT/port")"
export DECK_SERVER="$URL" DECK_TOKEN="$ADMIN_TOKEN"
[ "$(jget "$(curl -fsS "$URL/v1/health")" status)" = ok ] || fail "health"
[ "$(curl -sS -o /dev/null -w '%{http_code}' "$URL/v1/stacks")" = 401 ] || fail "an anonymous API call was not refused"
pass "server up; anonymous calls refused"

READER=$(jget "$("$DECK" token create --subject reader1 --role reader --json)" token)
"$DECK" stack create app --repo https://git.example.invalid/app.git --secret DB_PASSWORD=hunter2-hunter2 >/dev/null
DECK_TOKEN="$READER" "$DECK" stack create other --repo https://git.example.invalid/o.git >/dev/null 2>&1 && fail "a reader created a stack"
"$DECK" stack show app --json | grep -q hunter2 && fail "a secret value left the server"
"$DECK" token create --subject w --role writer >/dev/null 2>&1 && fail "a writer token without --stacks was created"
"$DECK" stack create creds --repo https://u:hunter3@git.example.invalid/c.git >/dev/null 2>&1 && fail "a repo URL with credentials was accepted"
pass "roles enforced; secret values never returned; writer tokens name their stacks; no credentials in repo URLs"

RUN=$("$DECK" run trigger app)
[ "$(jget "$("$DECK" run show "$RUN" --json)" run.state)" = queued ] || fail "the run is not queued"
DECK_TOKEN="$READER" "$DECK" run cancel "$RUN" >/dev/null 2>&1 && fail "a reader canceled a run"
"$DECK" run cancel "$RUN" >/dev/null
[ "$(jget "$("$DECK" run show "$RUN" --json)" run.state)" = canceled ] || fail "cancel"
pass "manual trigger and cancel"

code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$URL/v1/webhooks/github" -H 'X-GitHub-Event: push' \
  -H 'X-Hub-Signature-256: sha256=00' --data '{}')
[ "$code" = 401 ] || fail "an unsigned GitHub webhook answered $code"
code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$URL/v1/webhooks/generic/app" --data '{}')
[ "$code" = 404 ] || fail "the generic webhook is on without a secret ($code)"
pass "webhook signatures checked"

JAR="$ROOT/cookies"
code=$(curl -sS -o /dev/null -w '%{http_code}' -c "$JAR" -b "$JAR" --data "csrf=bad" --data-urlencode "token=$READER" "$URL/ui/login")
[ "$code" = 403 ] || fail "a login without the form's CSRF token answered $code"
curl -fsS -c "$JAR" -b "$JAR" "$URL/ui/login" -o "$ROOT/login.html"
CSRF=$(sed -n 's/.*name="csrf" value="\([0-9a-f]*\)".*/\1/p' "$ROOT/login.html" | head -n 1)
code=$(curl -sS -o /dev/null -w '%{http_code}' -c "$JAR" -b "$JAR" --data-urlencode "csrf=$CSRF" --data-urlencode "token=$READER" "$URL/ui/login")
[ "$code" = 303 ] || fail "UI login answered $code"
curl -fsS -b "$JAR" "$URL/ui/stacks/app" | grep -q "Stack app" || fail "the stack page"
[ "$(curl -sS -o /dev/null -w '%{http_code}' -b "$JAR" --data "type=tracked" "$URL/ui/stacks/app/trigger")" = 403 ] || fail "a UI POST without CSRF"
pass "web UI login and CSRF"

"$DECK" audit --verify >/dev/null || fail "audit chain (API)"
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""
"$DECK" audit --verify --data-dir "$ROOT/data" >/dev/null || fail "audit chain (offline)"
pass "audit chain verifies"
echo "smoke_basic: all checks passed"
