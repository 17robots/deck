#!/usr/bin/env bash
# High availability smoke test: two `deck server`s sharing one PostgreSQL database over TLS
# (a throwaway postgres:16 container, run with podman or docker), a worker on the follower
# and a webhook receiver (tests/mock_services.py). It checks that exactly one server leads
# and sends notifications, that either server takes any request, that concurrent changes on
# both keep one audit chain, failover (a stopped leader, a killed one), fencing (a leader
# whose epoch was taken over stops at once), recovery after the database restarts, and that
# a server with another master key or an untrusted certificate refuses to start.
#
#   scripts/smoke_ha.sh [path/to/deck]
#
# Needs podman or docker, git, curl, python3 and openssl. Linux.
set -euo pipefail

DECK=${1:-./build/deck}
case "$DECK" in /*) ;; *) DECK="$PWD/$DECK" ;; esac
[ -x "$DECK" ] || { echo "smoke: no deck binary at $DECK" >&2; exit 2; }
for tool in git curl python3 openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "smoke: $tool is required" >&2; exit 2; }
done
ENGINE=""
if command -v podman >/dev/null 2>&1; then ENGINE=podman; elif command -v docker >/dev/null 2>&1; then ENGINE=docker; fi
[ -n "$ENGINE" ] || { echo "smoke: podman or docker is required" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")/.." && pwd -P)

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deck-smoke-ha.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P)
PG_CTR="deck-smoke-ha-$$-$RANDOM"
PG_STARTED=""
PIDS_FILE="$ROOT/pids"
: > "$PIDS_FILE"
MOCK_PID=""
FAILED=0

cleanup() {
  status=$?
  while read -r p; do kill -TERM "$p" 2>/dev/null || true; done < "$PIDS_FILE"
  if [ -n "$MOCK_PID" ]; then kill -TERM "$MOCK_PID" 2>/dev/null || true; fi
  while read -r p; do wait "$p" 2>/dev/null || true; done < "$PIDS_FILE"
  if [ "$status" -ne 0 ] || [ "$FAILED" -ne 0 ]; then
    for f in "$ROOT"/s*.log "$ROOT/worker.log"; do
      [ -f "$f" ] && { echo "--- $f" >&2; tail -n 25 "$f" >&2; }
    done
    if [ -n "$PG_STARTED" ]; then echo "--- postgres" >&2; "$ENGINE" logs "$PG_CTR" 2>&1 | tail -n 15 >&2 || true; fi
  fi
  if [ -n "$PG_STARTED" ]; then "$ENGINE" rm -f -v "$PG_CTR" >/dev/null 2>&1 || true; fi
  if [ -z "${DECK_SMOKE_KEEP:-}" ]; then rm -rf "$ROOT"; else echo "smoke: kept $ROOT" >&2; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
sql() { "$ENGINE" exec "$PG_CTR" psql -U postgres -d deck -Atq -c "$1"; }

# --- PostgreSQL with TLS, its certificate from a CA of this run ---
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=deck smoke CA" \
  -keyout "$ROOT/ca.key" -out "$ROOT/ca.pem" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=localhost" \
  -keyout "$ROOT/server.key" -out "$ROOT/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost\n' > "$ROOT/san.ext"
openssl x509 -req -in "$ROOT/server.csr" -CA "$ROOT/ca.pem" -CAkey "$ROOT/ca.key" -CAcreateserial -days 2 \
  -extfile "$ROOT/san.ext" -out "$ROOT/server.crt" 2>/dev/null
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=another CA" \
  -keyout "$ROOT/other.key" -out "$ROOT/other.pem" 2>/dev/null
chmod 644 "$ROOT/server.key" "$ROOT/server.crt"
PG_PORT=$(free_port)
PG_PASSWORD="pg-$(rand)"
"$ENGINE" run -d --name "$PG_CTR" -e POSTGRES_PASSWORD="$PG_PASSWORD" -e POSTGRES_DB=deck \
  -p "127.0.0.1:$PG_PORT:5432" -v "$ROOT:/certs:ro${ENGINE_VOL_OPT:-}" --entrypoint bash docker.io/library/postgres:16 -c '
    install -o postgres -m 600 /certs/server.key /var/lib/postgresql/server.key
    install -o postgres -m 644 /certs/server.crt /var/lib/postgresql/server.crt
    exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/server.crt -c ssl_key_file=/var/lib/postgresql/server.key' >/dev/null \
  || fail "cannot start postgres:16 with $ENGINE"
PG_STARTED=1
for _ in $(seq 1 120); do
  "$ENGINE" exec "$PG_CTR" pg_isready -q -h 127.0.0.1 -U postgres 2>/dev/null && sql 'SELECT 1' >/dev/null 2>&1 && break
  sleep 0.5
done
sql 'SELECT 1' >/dev/null 2>&1 || fail "postgres did not come up"
sql "SELECT 'ok' FROM pg_settings WHERE name = 'ssl' AND setting = 'on'" | grep -q ok || fail "postgres is not serving TLS"
PG_URL="postgres://postgres:$PG_PASSWORD@localhost:$PG_PORT/deck"
printf '%s\n' "$PG_URL" > "$ROOT/pg.url"
chmod 600 "$ROOT/pg.url"
pass "postgres:16 with TLS ($ENGINE, port $PG_PORT)"

# --- a webhook receiver ---
HOOK_SECRET="hook-$(rand)"
printf '%s\n' "$HOOK_SECRET" > "$ROOT/hook.secret"
mkdir -p "$ROOT/mock"
MOCK_HOOK_SECRET="$HOOK_SECRET" python3 "$HERE/tests/mock_services.py" "$ROOT/mock" > "$ROOT/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 150); do [ -s "$ROOT/mock/ports.json" ] && break; sleep 0.1; done
[ -s "$ROOT/mock/ports.json" ] || fail "the mock services did not start"
MOCK="http://127.0.0.1:$(jget "$(cat "$ROOT/mock/ports.json")" http)"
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

# --- two servers ---
export DECK_MASTER_KEY
DECK_MASTER_KEY=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
ADMIN_TOKEN="ha-admin-$(rand)"
printf '%s\n' "$ADMIN_TOKEN" > "$ROOT/admin.tok"
chmod 600 "$ROOT/admin.tok"
# Fixed ports, so a restarted server is where its worker and the CLI expect it.
printf 's1 %s\ns2 %s\n' "$(free_port)" "$(free_port)" > "$ROOT/ports"
port_of() { awk -v n="$1" '$1 == n { print $2 }' "$ROOT/ports"; }
start_server() { # start_server NAME [extra flags...]
  n=$1
  shift
  rm -f "$ROOT/$n.port"
  "$DECK" server --addr "127.0.0.1:$(port_of "$n")" --data-dir "$ROOT/$n-data" --admin-token-file "$ROOT/admin.tok" \
    --pg-url-file "$ROOT/pg.url" --pg-ca "$ROOT/ca.pem" --server-name "$n" --poll-wait-secs 2 \
    --port-file "$ROOT/$n.port" "$@" >> "$ROOT/$n.log" 2>&1 &
  echo $! > "$ROOT/$n.pid"
  echo $! >> "$PIDS_FILE"
  for _ in $(seq 1 100); do [ -s "$ROOT/$n.port" ] && return 0; sleep 0.1; done
  fail "server $n did not start"
}
url_of() { echo "http://127.0.0.1:$(port_of "$1")"; }
health() { curl -sf "$(url_of "$1")/v1/health" || echo '{}'; }
leading() { [ "$(jget "$(health "$1")" leader)" = true ]; }
leaders() { c=0; for n in "$@"; do if leading "$n"; then c=$((c + 1)); fi; done; echo "$c"; }
wait_leader() { # wait_leader SECONDS SERVERS...: until exactly one of SERVERS leads; prints it
  secs=$1
  shift
  i=0
  while [ "$i" -lt $((secs * 5)) ]; do
    if [ "$(leaders "$@")" = 1 ]; then
      for n in "$@"; do if leading "$n"; then echo "$n"; return 0; fi; done
    fi
    sleep 0.2
    i=$((i + 1))
  done
  fail "no single leader among $* after ${secs}s"
}
stop_server() { kill "-${2:-TERM}" "$(cat "$ROOT/$1.pid")" 2>/dev/null || true; wait "$(cat "$ROOT/$1.pid")" 2>/dev/null || true; }

start_server s1
start_server s2
[ "$(jget "$(health s1)" store)" = postgres ] || fail "s1 is not on PostgreSQL: $(health s1)"
L=$(wait_leader 15 s1 s2)
pass "two servers on one database over TLS; $L leads, the other follows"

dk() { # dk SERVER ARGS...: the CLI against one server
  srv=$1
  shift
  DECK_SERVER="$(url_of "$srv")" DECK_TOKEN="$ADMIN_TOKEN" "$DECK" "$@"
}

# --- either server serves; one worker, on the follower ---
mkdir -p "$ROOT/pipe"
git -C "$ROOT/pipe" init -q
git -C "$ROOT/pipe" symbolic-ref HEAD refs/heads/main
printf 'shell = [sh, "-c"]\nrecipes {\n  ok { sh = "echo fine" }\n}\n' > "$ROOT/pipe/deck.dcf"
git -C "$ROOT/pipe" add -A
git -C "$ROOT/pipe" -c user.name=smoke -c user.email=smoke@example.invalid -c commit.gpgsign=false commit -qm recipes
dk s1 pipeline create ok --repo "$ROOT/pipe" --recipe ok >/dev/null
dk s2 pipeline show ok >/dev/null || fail "the pipeline made on s1 is not on s2"
dk s1 notify set hook --kind webhook --url "$MOCK/hook/ha" --secret-file "$ROOT/hook.secret" --events run.applied >/dev/null
FOLLOWER=s1
[ "$L" = s1 ] && FOLLOWER=s2
# One worker per server; at first only the follower's, so the first run goes through it.
WORKER_TOKEN=$(jget "$(dk s1 token create --subject ha-worker --role worker --json)" token)
start_worker() {
  DECK_WORKER_TOKEN="$WORKER_TOKEN" "$DECK" worker --server "$(url_of "$1")" --name "ha-$1" --work-dir "$ROOT/work-$1" \
    --poll-wait-secs 2 --no-cgroup >> "$ROOT/worker.log" 2>&1 &
  echo $! >> "$PIDS_FILE"
}
start_worker "$FOLLOWER"
wait_run() { # wait_run SERVER RUN STATE
  i=0
  s=""
  while [ "$i" -lt 300 ]; do
    out=$(dk "$1" run show "$2" --json 2>/dev/null) || out=""
    if [ -n "$out" ]; then
      s=$(jget "$out" run.state)
      [ "$s" = "$3" ] && return 0
      case "$s" in failed|discarded|canceled) fail "run $2 ended $s: $(jget "$out" run.error)";; esac
    fi
    sleep 0.2
    i=$((i + 1))
  done
  fail "run $2 stuck in $s, wanted $3"
}
wait_hooks() { # wait_hooks N: the receiver has N deliveries, one per run, and keeps N
  i=0
  while [ "$i" -lt 150 ] && [ "$(events "e['kind'] == 'webhook'")" -lt "$1" ]; do sleep 0.2; i=$((i + 1)); done
  sleep 2
  got=$(events "e['kind'] == 'webhook'")
  [ "$got" = "$1" ] || fail "the webhook receiver has $got deliveries, wanted $1"
  python3 -c '
import json, sys
ids = [json.loads(l)["body"]["run"]["id"] for l in open(sys.argv[1]) if json.loads(l)["kind"] == "webhook"]
sys.exit(0 if len(ids) == len(set(ids)) and all(json.loads(l).get("sig_ok") for l in open(sys.argv[1]) if json.loads(l)["kind"] == "webhook") else 1)' "$ROOT/mock/events.jsonl" \
    || fail "a run's webhook was sent twice, or unsigned"
}
R1=$(dk "$FOLLOWER" run trigger ok)
wait_run "$L" "$R1" finished
wait_hooks 1
pass "a run triggered on the follower ran on a worker polling the follower; the leader sent its webhook once"
start_worker "$L"

# --- concurrent changes on both servers: one order, one audit chain ---
TPIDS=""
for i in $(seq 1 8); do
  dk s1 run trigger ok > "$ROOT/t1.$i" &
  TPIDS="$TPIDS $!"
  dk s2 run trigger ok > "$ROOT/t2.$i" &
  TPIDS="$TPIDS $!"
done
for p in $TPIDS; do wait "$p" || fail "a concurrent trigger failed"; done
[ "$(cat "$ROOT"/t1.* "$ROOT"/t2.* | sort -u | wc -l)" = 16 ] || fail "16 concurrent triggers did not make 16 runs"
for f in "$ROOT"/t1.* "$ROOT"/t2.*; do wait_run s1 "$(cat "$f")" finished; done
wait_hooks 17
dk s1 audit --verify >/dev/null || fail "the audit chain does not verify on s1"
dk s2 audit --verify >/dev/null || fail "the audit chain does not verify on s2"
pass "16 runs triggered at once on both servers: all ran, 17 webhooks in all, one audit chain"

# --- failover: the leader stops ---
OTHER=s2
[ "$L" = s2 ] && OTHER=s1
stop_server "$L" TERM
L2=$(wait_leader 15 "$OTHER")
R2=$(dk "$OTHER" run trigger ok)
wait_run "$OTHER" "$R2" finished
wait_hooks 18
start_server "$L"
[ "$(wait_leader 10 s1 s2)" = "$L2" ] || fail "the restarted server took the lead back"
pass "the leader stopped: $L2 took over within seconds and sends; the restarted $L follows"

# --- failover: the leader is killed ---
stop_server "$L2" KILL
L3=$(wait_leader 20 "$L")
R3=$(dk "$L" run trigger ok)
wait_run "$L" "$R3" finished
wait_hooks 19
start_server "$L2"
pass "the leader was killed: $L3 took over"

# --- fencing: another epoch makes the leader stop at once ---
sql "UPDATE deck_leader SET epoch = epoch + 1, holder = 'intruder' WHERE id = 1" >/dev/null
i=0
while [ "$i" -lt 50 ] && ! grep -q "fenced: intruder leads now" "$ROOT/$L3.log"; do sleep 0.2; i=$((i + 1)); done
grep -q "fenced: intruder leads now" "$ROOT/$L3.log" || fail "the leader did not notice it was fenced"
L4=$(wait_leader 30 s1 s2)
EPOCH=$(sql "SELECT epoch FROM deck_leader WHERE id = 1")
[ "$(sql "SELECT holder FROM deck_leader WHERE id = 1")" = "$L4" ] || fail "deck_leader does not name $L4"
R4=$(dk s1 run trigger ok)
wait_run s2 "$R4" finished
wait_hooks 20
pass "fenced: the leader stopped its leader work when its epoch was taken; $L4 leads at epoch $EPOCH"

# --- the database restarts ---
"$ENGINE" restart -t 2 "$PG_CTR" >/dev/null
for _ in $(seq 1 120); do sql 'SELECT 1' >/dev/null 2>&1 && break; sleep 0.5; done
ok=""
for _ in $(seq 1 60); do
  if R5=$(dk s1 run trigger ok 2>/dev/null); then ok=1; break; fi
  sleep 0.5
done
[ -n "$ok" ] || fail "s1 did not recover after the database restarted"
wait_run s2 "$R5" finished
wait_leader 30 s1 s2 >/dev/null
wait_hooks 21
dk s2 audit --verify >/dev/null || fail "the audit chain does not verify after the restart"
pass "the database restarted: both servers reconnected, a leader was chosen again, nothing was lost"

# --- a section that cannot get the lock in time does nothing ---
# Another session holds the servers' lock well past lock_timeout (10 s), as a stalled server would
# (each section waits its turn for the lock, then up to 10 s for the database's).
RUNS_BEFORE=$(sql 'SELECT COUNT(*) FROM runs')
AUDIT_BEFORE=$(sql 'SELECT COUNT(*) FROM audit_log')
"$ENGINE" exec -e PGAPPNAME=smoke-holder "$PG_CTR" psql -U postgres -d deck -Atq -c 'BEGIN; SELECT pg_advisory_xact_lock(110386622431233); SELECT pg_sleep(45); COMMIT' >/dev/null 2>&1 &
HOLDER=$!
held=""
for _ in $(seq 1 100); do
  [ "$(sql "SELECT COUNT(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid WHERE l.locktype = 'advisory' AND l.granted AND a.application_name = 'smoke-holder'")" = 1 ] && { held=1; break; }
  sleep 0.1
done
[ -n "$held" ] || fail "the other session did not get the lock"
CODE=$(curl -s -o "$ROOT/held.json" -w '%{http_code}' --max-time 44 -X POST -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' -d '{}' "$(url_of s1)/v1/stacks/ok/runs")
[ "$CODE" = 503 ] || fail "a trigger while the lock was held elsewhere answered $CODE: $(cat "$ROOT/held.json")"
wait "$HOLDER" || true
[ "$(sql 'SELECT COUNT(*) FROM runs')" = "$RUNS_BEFORE" ] || fail "a run was written without the lock"
R6=$(dk s1 run trigger ok) || fail "a trigger after the lock was let go"
wait_run s2 "$R6" finished
[ "$(sql 'SELECT COUNT(*) FROM audit_log')" -gt "$AUDIT_BEFORE" ] || fail "nothing audited afterwards"
dk s1 audit --verify >/dev/null || fail "the audit chain forked"
pass "a request that could not get the lock in time answered 503 and wrote nothing; the chain stays whole"

# --- refusals at start ---
if DECK_MASTER_KEY=$(python3 -c 'import secrets; print(secrets.token_hex(32))') timeout 20 "$DECK" server --addr 127.0.0.1:0 \
  --data-dir "$ROOT/bad-data" --pg-url-file "$ROOT/pg.url" --pg-ca "$ROOT/ca.pem" > "$ROOT/badkey.log" 2>&1; then
  fail "a server with another master key started"
fi
grep -q "master key" "$ROOT/badkey.log" || fail "the refusal does not name the master key: $(cat "$ROOT/badkey.log")"
if timeout 20 "$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/bad-data" --pg-url-file "$ROOT/pg.url" \
  --pg-ca "$ROOT/other.pem" > "$ROOT/badca.log" 2>&1; then
  fail "a server trusting another CA connected"
fi
grep -q "certificate" "$ROOT/badca.log" || fail "the refusal does not name the certificate: $(cat "$ROOT/badca.log")"
if timeout 20 "$DECK" server --addr 127.0.0.1:0 --data-dir "$ROOT/bad-data" --pg-url "postgres://postgres:x@db.example.invalid/deck?sslmode=disable" > "$ROOT/badmode.log" 2>&1; then
  fail "sslmode=disable to another host was accepted"
fi
grep -q "loopback" "$ROOT/badmode.log" || fail "the refusal does not explain sslmode=disable"
for f in "$ROOT"/s*.log "$ROOT/badkey.log" "$ROOT/badca.log"; do
  if grep -q "$PG_PASSWORD" "$f"; then fail "the database password is in $f"; fi
done
pass "refused at start: another master key, an untrusted certificate, clear text to another host; the password never logged"

echo "smoke_ha: all checks passed"
