# deck.dcf reference

A `deck.dcf` file holds recipes. `deck run` finds it in the current directory or the
nearest parent (or takes `--file F`) and runs recipes there, from the file's directory. The
same file drives recipe pipelines on a deck server ([Pipelines, gates and
approvals](pipelines.md#recipe-pipelines)).

The schema is `schemas/deck.schema.dcf`, also built into the binary: `deck schemas` installs
it under `~/.deck/schemas` and registers the `$deck` prefix with dcf, so a file starting with
`//@schema $deck/deck.schema.dcf` gets completion and checks from `dcf lsp`. The field
tables on this page are checked against that schema (`deck run site-check`), so they list every
field it has.

## Quickstart

A bare-minimum `deck.dcf` is four lines:

```dcf
recipes {
  test { cmd = [go, test, "./..."] }
  build { cmd = [go, build, "."] }
}
```

Run it locally with `deck test` (shorthand for `deck run test` / `deck r test`), or bring up a
local server, worker, and zero-JS web portal in one command with `deck server --dev` (toggle
**Simple | Full** in the sidebar footer to switch between everyday run controls and full admin
views).

## The file

```dcf
//@schema $deck/deck.schema.dcf
shell = [bash, "-euo", pipefail, "-c"]   // for sh steps; default [sh, -eu, -c]
dotenv = ".env"                           // KEY=value lines, loaded when the file exists
dotenv_required = false                   // true: fail when it is missing
default = build                           // `deck run` with no name (default: the first public recipe)
secrets = [API_TOKEN]                     // required for every recipe, never printed

vars {
  profile = "release"                                   // a plain value
  registry { env = REGISTRY, default = "ghcr.io/acme" }  // from the environment, or a default
  version { sh = "git describe --tags --always" }       // a command's trimmed output
  outdir { default = "build", path = true }             // made absolute (relative to deck.dcf)
}
env {                                     // every step's environment; values may hold {{...}}
  CARGO_PROFILE = "{{profile}}"
}

recipes {
  build { doc = "Build", cmd = [cargo, build, "--profile", "{{profile}}"] }
}
```

Unquoted words that start with `-` read as numbers in DCF, so quote flags: `"-euo"`.

| Field | Meaning |
| --- | --- |
| `shell` | the program and flags `sh` steps run with (default `[sh, -eu, -c]`) |
| `dotenv` | a file of `KEY=value` lines loaded into the environment when it exists (not on a server) |
| `dotenv_required` | fail when the dotenv file is missing |
| `vars` | variables usable as `{{name}}` (see Vars) |
| `env` | environment for every step; values may hold `{{...}}` |
| `secrets` | environment variables every recipe needs and that are never printed (see Secrets) |
| `default` | the recipe `deck run` runs with no name (default: the first public one) |
| `recipes` | the recipes, by name (1 to 63 characters) |

### Vars

A var is a plain string, or a table:

| Field | Meaning |
| --- | --- |
| `env` | the environment variable that sets it when present |
| `default` | the value when `env` is unset (may hold `{{...}}`) |
| `sh` | a shell command (run with the file's `shell`) whose trimmed standard output is the value; run at most once per invocation, and only when the var is used |
| `path` | make the value an absolute path, relative to the directory of deck.dcf |

## Recipes

| Field | Meaning |
| --- | --- |
| `doc` | one line for `deck list` and `deck show` |
| `args` | parameters in order: `"name"`, `"name=default"`, `"+name"` (one or more) or `"*name"` (zero or more); a variadic one is last, and parameters with defaults come after those without |
| `deps` | recipes to run first: `"name"` or `"name arg ..."` (may hold `{{...}}`); each distinct dep with its arguments runs once per invocation; cycles are an error naming the loop |
| `env` | environment over the file's `env` |
| `dir` | working directory, relative to the file's directory |
| `private` | hidden from `deck list` (as is any name starting with `_`); still runnable and usable as a dep |
| `aliases` | other names `deck run` accepts |
| `group` | a heading `deck list` groups the recipe under |
| `shell` | the shell for this recipe's `sh` steps |
| `secrets` | environment variables this recipe needs (see Secrets) |
| `interpolate_args` | DANGEROUS: allow `{{arg}}` in `sh` (see Arguments) |
| `cmd`, `sh`, `dam` | a one-step recipe |
| `steps` | named steps, run in order |

A recipe has either one of the shorthands or `steps`.

### Steps

Each step has exactly one action:

- `cmd = [program, arg, ...]`: run without a shell. `program` is looked up on `PATH`. An
  element that is exactly `"{{name}}"` of a variadic argument becomes one element per value.
- `sh = "..."`: run with the shell (`shell` of the step, recipe or file). The script gets
  the recipe's name as `$0` and its arguments as `"$1"`... (and `"$@"`), and each argument
  as an environment variable of its name.
- `dam { action = plan|apply|destroy|drift, stack = "stack.dcf" | project = "project.dcf", policy = [...] }`:
  run [dam](https://github.com/17robots/dam). `plan` saves `.deck/plans/<target>.plan`
  (`dam plan --out ... --detailed-exitcode`); a later `apply` of the same target applies
  that saved plan and is skipped when the plan found no changes; `drift` runs a detailed
  plan and reports changes. `deck run --dam PATH` (or `$DAM`) picks the binary.
- `approve = "question"`: a gate. Locally, deck asks `[y/N]` on the terminal; `--yes`
  answers yes; without a terminal and without `--yes` the run fails with exit status 1
  before any later step. On a server the run waits for `approvals` people.

| Field | Meaning |
| --- | --- |
| `cmd`, `sh`, `dam`, `approve` | the step's action: exactly one of them |
| `doc` | what the step does, for `deck show` and the UI |
| `env` | environment over the recipe's |
| `dir` | working directory, relative to the recipe's directory |
| `shell` | the shell for `sh`, e.g. `[python3, "-c"]`; default the recipe's |
| `approvals` | for `approve`: how many distinct people must approve on a server (1 to 10; at least the pipeline's own count) |
| `artifacts` | files or directories the step writes, relative to the recipe's directory; on a server, those of steps before the gate are bound to the approval, and a symbolic link in or on the way to an artifact fails the run |
| `changes_exit_code` | an exit status that means "changes found": the step succeeds, and a drift run reports the pipeline drifted |

### dam steps

| Field | Meaning |
| --- | --- |
| `action` | `plan`, `apply`, `destroy` or `drift` |
| `stack` | the stack file, relative to the recipe's directory |
| `project` | the project file (`dam project ...`), relative to the recipe's directory; a step has `stack` or `project` |
| `policy` | policy files dam checks (`--policy`); on a server deck adds the pipeline's policies |

Add `.deck/` to `.gitignore`.

## Arguments

`deck run greet ada "!"` binds `ada` and `!` to the recipe's parameters in order. Too few or
too many arguments is an error that prints the recipe's parameters.

### Typed arguments

An argument can also be a table with a type. deck checks every value against it before
any step runs, locally and on a server, and the server's web UI shows a field of that type
in its trigger form:

```dcf
recipes {
  deploy {
    args = [
      { name = target, type = choice, choices = [prod, staging], doc = "where to deploy" },
      { name = replicas, type = int, default = "2" },
      { name = canary, type = bool, default = "false" },
      "*extra",
    ]
    cmd = [./deploy.sh, "{{target}}", "{{replicas}}", "{{canary}}", "{{extra}}"]
  }
}
```

| Field | Meaning |
| --- | --- |
| `name` | the name as in the short form: `name`, or `+name`/`*name` for a variadic argument |
| `doc` | what the argument is for, for `deck show` and the UI |
| `default` | the value when the argument is not given (may hold `{{...}}`; a variadic argument has none) |
| `type` | `string` (the default: anything), `int` (an optional `-` and up to 18 digits), `bool` (`true` or `false`) or `choice` |
| `choices` | the values a `choice` accepts |

A wrong value fails before anything runs: `argument 'target' must be one of prod, staging;
got 'qa'`. A type is part of what a step is (its canonical text), so changing an argument's
type in a pipeline's recipe moves the approval gate like any other change; a `doc` is not.

### Arguments are data

Arguments are data. In `cmd`, `"{{name}}"` puts an argument in one argv element; it is never
split or parsed by a shell. In `sh`, use `"$1"` or `"$name"`. `{{name}}` of an argument inside
`sh` is refused when the file is loaded, because it would paste the argument's text into
shell code, and arguments of server runs come from webhooks and the UI. A recipe can opt in
with `interpolate_args = true`; any argument can then run commands as the recipe's user.
Don't, unless every caller is trusted.

## Interpolation

Strings in `cmd`, `sh`, `env`, `dir`, `deps`, artifacts, dam paths and var defaults may hold
`{{name}}`:

| Name | Value |
| --- | --- |
| an argument | its value (in `sh` only with `interpolate_args`) |
| a var | the var's value (`--set name=value` overrides it) |
| `env.NAME` | the environment variable (fails if unset; use a `var` with `env` and `default` for a fallback) |
| `deck.dir` | the directory of deck.dcf |
| `deck.invocation_dir` | the directory `deck run` was started in |
| `deck.os`, `deck.arch` | `linux` or `macos`; `x86_64`, `aarch64` or `riscv64` |
| `deck.recipe` | the recipe being run |

A var's value comes from `--set`, then its `env` variable, then `default`, then `sh`. A
`sh` var runs at most once per invocation and only when something uses it.

On a server, deps and argument defaults cannot use a var computed by `sh` (directly or
through another var): they are resolved to place the approval gate, before any of the
commit's commands may run, and such a run fails. Use them in steps instead.

## Environment

A step's environment is deck's own environment (plus the dotenv file's entries for names not
already set: the real environment wins), then the file's `env`, the recipe's `env`, the
arguments by name, the step's `env`, and `DECK_RECIPE`, `DECK_STEP` and `DECK_DIR`.

## Secrets

`secrets` (file or recipe) lists environment variables that hold secrets. `deck run` fails
before running anything when one is unset: export it, or run under dial
(`dial run -- deck run deploy`). While such a recipe runs, its output goes through a
redactor that replaces each secret value (of 3 bytes or more), also base64-, JSON- or
URL-encoded; deck's own `$ command` lines are redacted the same way.

On a server, a step's secrets are the pipeline's secrets (proposed runs get only the
`plan_safe` ones); the dotenv file is not read there.

## Running

```
deck run | r [--file F] [--dry-run|-n] [--yes|-y] [--quiet|-q] [--set VAR=VALUE]... [--dam PATH] [RECIPE [ARG...]]
deck RECIPE [ARG...]
deck list | deck --list | deck -l
deck show RECIPE
deck init [FILE]
deck schemas [DIR]
```

- `deck r` is a short alias for `deck run` (local recipes only, with the same flags).
- `deck RECIPE [ARG...]` runs a matching recipe (or alias) directly when `RECIPE` is not a
  built-in command (`server`, `worker`, `stack`, `runs`, `audit`, etc.). Use `deck run` (or
  `deck r`) for recipes whose name matches a built-in, or when passing runner flags like
  `--dry-run`, `--yes`, or `--set`.
- Dependencies run first, in order, each once. The first failure stops the run, and deck
  exits with that step's exit status (128 + the signal number when a signal killed it).
- Ctrl-C and SIGTERM go to the running step; output streams as it is written.
- `--dry-run` prints each step's resolved command and runs no step. It still evaluates the
  `sh` vars the printed commands use. Approve steps print their question.
- `--quiet` drops deck's own `deck: recipe/step` and `$ command` lines.
- `deck run list|show|logs|plan|trigger|approve|reject|cancel|discard` are server commands
  (`deck runs ...`) unless deck.dcf has a recipe of that name.
