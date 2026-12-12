#!/usr/bin/env bash
# The local recipe runner, end to end: deps, arguments, env and vars, sh against cmd, exit
# codes and signals, approve steps, dry runs, secrets and dam steps (with a stand-in dam).
# No server, no network.
#
#   scripts/smoke_local.sh [path/to/deck]
set -euo pipefail

DECK=${1:-./build/deck}
case "$DECK" in /*) ;; *) DECK="$PWD/$DECK" ;; esac
[ -x "$DECK" ] || { echo "smoke: no deck binary at $DECK" >&2; exit 2; }

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/deck-smoke-local.XXXXXX")
ROOT=$(cd "$ROOT" && pwd -P) # macOS: /var is a symlink, and deck reports physical paths
BG_PID=""
cleanup() {
  if [ -n "$BG_PID" ]; then kill -KILL "$BG_PID" 2>/dev/null || true; fi
  rm -rf "$ROOT"
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; [ -s "$ROOT/out" ] && tail -n 20 "$ROOT/out" >&2; exit 1; }

P="$ROOT/proj"
mkdir -p "$P/sub" "$P/bin"
cat > "$P/bin/dam" <<'EOF'
#!/bin/sh
# A stand-in for dam: logs its arguments; a plan writes its --out file and reports changes.
echo "dam $*" >> "$DAM_LOG"
out=""
prev=""
for a in "$@"; do
  if [ "$prev" = --out ]; then out=$a; fi
  prev=$a
done
if [ "$1" = plan ]; then
  if [ -n "$out" ]; then mkdir -p "$(dirname "$out")"; echo plan > "$out"; fi
  exit 2
fi
exit 0
EOF
chmod +x "$P/bin/dam"
printf 'FROM_DOTENV=dotenv-value\nWHO=from-dotenv\n' > "$P/.env"

cat > "$P/deck.dcf" <<'EOF'
shell = [bash, "-euo", pipefail, "-c"]
dotenv = ".env"
vars {
  greeting = "hello"
  who { env = WHO, default = "world" }
  outdir { default = "out", path = true }
}
env { GREETING = "{{greeting}}" }
default = build

recipes {
  build {
    doc = "Build it"
    group = "dev"
    sh = """
      echo build >> "$LOG"
      """
  }
  test {
    doc = "Test after building"
    deps = [build, "_note first"]
    aliases = [t]
    cmd = [sh, "-c", "echo test >> \"$LOG\""]
  }
  _note {
    args = [what]
    sh = """
      echo "note $what $1" >> "$LOG"
      """
  }
  greet {
    args = [name, "punct=!"]
    cmd = [printf, "%s %s%s\n", "{{greeting}}", "{{name}}", "{{punct}}"]
  }
  each {
    args = ["+files"]
    cmd = [printf, "<%s>\n", "{{files}}"]
  }
  quote {
    args = [text]
    sh = """
      printf '[%s]\n' "$1"
      """
  }
  envs {
    env { RECIPE_LEVEL = "r-{{who}}" }
    steps {
      show {
        dir = "sub"
        env { STEP_LEVEL = "s" }
        sh = """
          echo "$GREETING $RECIPE_LEVEL $STEP_LEVEL $FROM_DOTENV $(basename "$PWD") $DECK_RECIPE/$DECK_STEP {{outdir}}"
          """
      }
    }
  }
  fails { sh = "exit 7" }
  after_fail {
    deps = [fails]
    sh = """
      echo never >> "$LOG"
      """
  }
  sleeper { cmd = [sleep, "30"] }
  ship {
    steps {
      build {
        sh = """
          echo built > artifact.txt; echo ship-build >> "$LOG"
          """
        artifacts = ["artifact.txt"]
      }
      ok { approve = "Ship it?" }
      push {
        sh = """
          echo "ship-push $(cat artifact.txt)" >> "$LOG"
          """
      }
    }
  }
  secret {
    secrets = [SMOKE_TOKEN]
    sh = """
      echo "token is $SMOKE_TOKEN"
      """
  }
  infra {
    steps {
      plan { dam { action = plan, stack = "stack.dcf" } }
      ok { approve = "Apply?" }
      apply { dam { action = apply, stack = "stack.dcf" } }
    }
  }
  loop_a { deps = [loop_b], cmd = ["true"] }
  loop_b { deps = [loop_a], cmd = ["true"] }
}
EOF

export LOG="$ROOT/log" DAM_LOG="$ROOT/dam.log"
cd "$P/sub"
d() { "$DECK" "$@" < /dev/null > "$ROOT/out" 2>&1; }
dq() { "$DECK" "$@" < /dev/null 2> "$ROOT/err"; }

d list || fail "deck list"
for want in build 'Test after building' 'greet name punct='; do
  grep -q "$want" "$ROOT/out" || fail "deck list shows '$want'"
done
grep -q '_note' "$ROOT/out" && fail "deck list shows a private recipe"
grep -q 'alias' "$ROOT/out" || fail "deck list shows aliases"
d --list || fail "deck --list"
pass "list (from a subdirectory), groups, aliases, private recipes hidden"

: > "$LOG"
d run test || fail "deck run test"
[ "$(tr '\n' ' ' < "$LOG")" = "build note first first test " ] || fail "deps in order, each once: $(cat "$LOG")"
: > "$LOG"
d run t || fail "an alias"
[ "$(grep -c build "$LOG")" = 1 ] || fail "the alias ran its deps once"
: > "$LOG"
d run || fail "the default recipe"
[ "$(cat "$LOG")" = build ] || fail "the default recipe is build"
pass "deps run first and once, alias, default recipe"

: > "$LOG"
d test || fail "deck <recipe> shorthand"
[ "$(tr '\n' ' ' < "$LOG")" = "build note first first test " ] || fail "shorthand ran deps and recipe: $(cat "$LOG")"
: > "$LOG"
d t || fail "deck <alias> shorthand"
[ "$(grep -c build "$LOG")" = 1 ] || fail "shorthand alias ran deps once"
[ "$(dq greet ada '?' | tail -n 1)" = "hello ada?" ] || fail "deck <recipe> passes args"
[ "$(dq quote --help | tail -n 1)" = "[--help]" ] || fail "deck <recipe> passes --help to recipe"
d nope && fail "unknown command still fails"
grep -q "unknown command 'nope'" "$ROOT/out" || fail "unknown command reports unknown command"
: > "$LOG"
d r || fail "deck r default recipe"
[ "$(cat "$LOG")" = build ] || fail "deck r ran default recipe"
[ "$(dq r -q --set greeting=yo greet ada)" = "yo ada!" ] || fail "deck r accepts local flags and args"
pass "shorthand deck <recipe>/<alias>, --help passthrough, unknown command, and deck r"

[ "$(dq run --quiet greet ada)" = "hello ada!" ] || fail "args with a default"
[ "$(dq run -q greet ada '?')" = "hello ada?" ] || fail "a default overridden"
[ "$(dq run -q --set greeting=hi greet ada)" = "hi ada!" ] || fail "--set overrides a var"
[ "$(dq run -q each a 'b c' d | tr '\n' ' ')" = "<a> <b c> <d> " ] || fail "a variadic expands to one argv element per value"
d run each && fail "a '+' variadic needs a value"
grep -q 'takes +files' "$ROOT/out" || fail "a missing arg prints the recipe's arguments"
INJECT='x"; touch '"$ROOT"'/pwned; echo "'
[ "$(dq run -q quote "$INJECT")" = "[$INJECT]" ] || fail "an argument reaches sh as \$1"
[ -e "$ROOT/pwned" ] && fail "an argument was run as shell code"
pass "args: defaults, --set, variadics, usage, injection stays an argument"

out=$(WHO=env-who dq run -q envs)
[ "$out" = "hello r-env-who s dotenv-value sub envs/show $P/out" ] || fail "env layering: $out"
out=$(dq run -q envs)
[ "$out" = "hello r-from-dotenv s dotenv-value sub envs/show $P/out" ] || fail "dotenv fills the environment: $out"
pass "env, vars, dotenv (the environment wins), step dir, path vars"

set +e
"$DECK" run fails < /dev/null > "$ROOT/out" 2>&1; rc=$?
set -e
[ "$rc" = 7 ] || fail "exit status 7 propagates (got $rc)"
: > "$LOG"
d run after_fail && fail "a failing dep stops the recipe"
[ -s "$LOG" ] && fail "a step after a failing dep ran"
d run loop_a && fail "a dependency cycle"
grep -q 'cycle' "$ROOT/out" || fail "a cycle is named"
d run nope && fail "an unknown recipe"
pass "exit codes propagate; failing deps stop; cycles found"

"$DECK" run sleeper < /dev/null > "$ROOT/out" 2>&1 &
BG_PID=$!
sleep 1
kill -TERM "$BG_PID"
set +e
wait "$BG_PID"; rc=$?
set -e
BG_PID=""
[ "$rc" = 143 ] || fail "SIGTERM is forwarded and reported as 143 (got $rc)"
pass "signals are forwarded"

: > "$LOG"
d run ship && fail "an approve step without a terminal or --yes"
grep -q 'needs an answer' "$ROOT/out" || fail "the approve step says why it stopped"
[ "$(cat "$LOG")" = ship-build ] || fail "steps before the gate ran, the ones after it did not"
: > "$LOG"
d run --yes ship || fail "--yes approves"
[ "$(tr '\n' ' ' < "$LOG")" = "ship-build ship-push built " ] || fail "the approved steps ran: $(cat "$LOG")"
: > "$LOG"
rm -f "$P/artifact.txt"
d run --dry-run ship || fail "--dry-run"
[ -s "$LOG" ] && fail "--dry-run ran a step"
[ -e "$P/artifact.txt" ] && fail "--dry-run wrote a file"
grep -q 'ship/push' "$ROOT/out" || fail "--dry-run prints the steps"
d show ship || fail "deck show"
grep -q 'Ship it?' "$ROOT/out" || fail "deck show prints the gate"
pass "approve: refused without a terminal, --yes, --dry-run, show"

d run secret && fail "a missing secret"
grep -q 'SMOKE_TOKEN is not set' "$ROOT/out" || fail "a missing secret is named"
SMOKE_TOKEN=s3cr3t-value-xyz d run secret || fail "a recipe with a secret"
grep -q 's3cr3t-value-xyz' "$ROOT/out" && fail "a secret value was printed"
grep -q 'token is' "$ROOT/out" || fail "the secret step's output"
pass "secrets: required and redacted"

: > "$DAM_LOG"
d run --dam "$P/bin/dam" --yes infra || fail "dam steps"
grep -q '^dam plan .*--out .*\.deck/plans/.*\.plan.*--detailed-exitcode' "$DAM_LOG" || fail "dam plan saves a plan: $(cat "$DAM_LOG")"
grep -q '^dam apply .*\.deck/plans/.*\.plan' "$DAM_LOG" || fail "dam apply takes the saved plan: $(cat "$DAM_LOG")"
pass "dam steps: plan saves a plan, apply applies it"

d schemas --help || fail "deck schemas --help"
[ ! -e "$P/sub/--help" ] || fail "deck schemas --help created ./--help"
d schemas --bogus && fail "deck schemas rejects unknown flag"
[ ! -e "$P/sub/--bogus" ] || fail "deck schemas --bogus created ./--bogus"
HOME="$ROOT/home" XDG_CONFIG_HOME="$ROOT/xdg" "$DECK" schemas "$ROOT/schemas" < /dev/null > "$ROOT/out" 2>&1 || fail "deck schemas DIR"
[ -f "$ROOT/schemas/deck.schema.dcf" ] || fail "deck schemas wrote deck.schema.dcf"
grep -q "deck = \"$ROOT/schemas\"" "$ROOT/xdg/dcf/prefixes.dcf" || fail "deck schemas registered \$deck prefix"
pass "schemas: --help safe, unknown flags rejected, installs schema and registers prefix"

echo "smoke_local: all checks passed"
