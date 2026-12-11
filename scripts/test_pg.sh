#!/usr/bin/env bash
# The unit tests again with every store on PostgreSQL: a throwaway postgres:16 container (podman
# or docker) on a loopback port, each test in its own schema.
#
#   scripts/test_pg.sh [dyn test flags...]
#
# Needs podman or docker. Linux.
set -euo pipefail

ENGINE=""
if command -v podman >/dev/null 2>&1; then ENGINE=podman; elif command -v docker >/dev/null 2>&1; then ENGINE=docker; fi
[ -n "$ENGINE" ] || { echo "test_pg: podman or docker is required" >&2; exit 2; }
DYN=${DYN:-mise exec -- dyn}
CTR="deck-test-pg-$$-$RANDOM"
PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
PASSWORD=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
cleanup() { "$ENGINE" rm -f -v "$CTR" >/dev/null 2>&1 || true; }
trap cleanup EXIT
"$ENGINE" run -d --name "$CTR" -e POSTGRES_PASSWORD="$PASSWORD" -p "127.0.0.1:$PORT:5432" \
  --tmpfs /var/lib/postgresql/data docker.io/library/postgres:16 >/dev/null
for _ in $(seq 1 120); do
  "$ENGINE" exec "$CTR" pg_isready -q -h 127.0.0.1 -U postgres 2>/dev/null && break
  sleep 0.5
done
"$ENGINE" exec "$CTR" pg_isready -q -h 127.0.0.1 -U postgres || { echo "test_pg: postgres did not come up" >&2; exit 1; }
export DECK_TEST_PG_URL="postgres://postgres:$PASSWORD@127.0.0.1:$PORT/postgres?sslmode=disable"
# shellcheck disable=SC2086
$DYN test core "$@"
