# Migrating from just

deck covers the justfile features the 17robots repositories use. This page maps them, shows
a converted justfile, and lists what deck does differently. [recipes.md](recipes.md) is the
full reference.

## Commands

| just | deck |
| --- | --- |
| `just` | `deck run` (the `default` recipe, or the first public one) |
| `just build` | `deck run build` |
| `just test a b` | `deck run test a b` |
| `just --list`, `just -l` | `deck list`, `deck --list`, `deck -l` |
| `just --show build` | `deck show build` |
| `just --dry-run build` | `deck run --dry-run build` |
| `just --set x v build` | `deck run --set x=v build` |
| `just --justfile F` | `deck run --file F` |
| `just --yes` (for `[confirm]`) | `deck run --yes` |

## Settings and variables

| justfile | deck.dcf |
| --- | --- |
| `set shell := ["bash", "-euo", "pipefail", "-c"]` | `shell = [bash, "-euo", pipefail, "-c"]` |
| `set positional-arguments` | always on: `sh` steps get the arguments as `"$1"`... and `"$@"` |
| `set dotenv-load` | `dotenv = ".env"` (`dotenv_required = true` to insist) |
| `x := "v"` | `vars { x = "v" }` |
| `export X := "v"` | `env { X = "v" }` (or a var plus `env { X = "{{x}}" }`) |
| `x := env('X', 'd')`, `env_var_or_default` | `vars { x { env = X, default = "d" } }` |
| `x := env('X')`, `env_var('X')` | `vars { x { env = X } }`, or `{{env.X}}` |
| `` x := `cmd` `` | `vars { x { sh = "cmd" } }` (run only when used) |
| `absolute_path(p)` | a var with `path = true` |
| `justfile_directory()` | `{{deck.dir}}` |
| `invocation_directory()` | `{{deck.invocation_dir}}` |
| `os()`, `arch()` | `{{deck.os}}`, `{{deck.arch}}` |
| `a / "b"` | `"{{a}}/b"` |

## Recipes

| justfile | deck.dcf |
| --- | --- |
| `# Build it` above a recipe | `doc = "Build it"` |
| `test arg:` | `args = [arg]` |
| `test arg="x":` | `args = ["arg=x"]` |
| `test *flags:`, `test +names:` | `args = ["*flags"]`, `args = ["+names"]` |
| `test: build lint` | `deps = [build, lint]` |
| `test: (build "release")` | `deps = ["build release"]` |
| `_helper:`, `[private]` | `_helper`, or `private = true` |
| `alias b := build` | `aliases = [b]` in `build` |
| `[group('dev')]` | `group = "dev"` |
| `[confirm("Deploy?")]` | a step `ok { approve = "Deploy?" }` before the steps it guards |
| `{{arg}}` in a recipe body | `"$1"` or `"$arg"` in `sh`; `"{{arg}}"` as a `cmd` element |
| `{{flags}}` of `*flags` in a body | `"$@"` in `sh`; `"{{flags}}"` as a `cmd` element (one element per value) |
| `{{var}}` in a body | `{{var}}` (vars may be interpolated anywhere) |
| a body of shell lines | `sh = """ ... """` (one script, see below) or `cmd = [...]` |
| `#!/usr/bin/env python3` body | `shell = [python3, "-c"]` on the recipe or step |
| `@` before a line | `deck run --quiet` (deck echoes per step, on stderr) |
| `-` before a line | `cmd || true` in `sh` |

## An example

```just
set shell := ["bash", "-euo", "pipefail", "-c"]
export DYN := `python3 scripts/dyn_path.py`
export DYN_LIBRARY_PATH := justfile_directory() / "build/deps/install/lib"
build_dir := absolute_path(env('BUILD', 'build'))

alias b := build

# Build the compiler
build profile="debug":
    $DYN build . --profile {{profile}} --output {{build_dir}}/dyn

# Run the tests (extra flags go to dyn test)
test *flags: build
    $DYN test core {{flags}}

_smoke: build
    ./scripts/smoke.sh {{build_dir}}/dyn
```

```dcf
//@schema $deck/deck.schema.dcf
shell = [bash, "-euo", pipefail, "-c"]
vars {
  dyn { sh = "python3 scripts/dyn_path.py" }
  build_dir { env = BUILD, default = "build", path = true }
}
env {
  DYN = "{{dyn}}"
  DYN_LIBRARY_PATH = "{{deck.dir}}/build/deps/install/lib"
}

recipes {
  build {
    doc = "Build the compiler"
    aliases = [b]
    args = ["profile=debug"]
    sh = """
      "$DYN" build . --profile "$profile" --output "{{build_dir}}/dyn"
      """
  }
  test {
    doc = "Run the tests (extra flags go to dyn test)"
    args = ["*flags"]
    deps = [build]
    sh = """
      "$DYN" test core "$@"
      """
  }
  _smoke {
    deps = [build]
    cmd = ["./scripts/smoke.sh", "{{build_dir}}/dyn"]
  }
}
```

## Differences

- **A `sh` step is one script**, like a just shebang or `[script]` recipe: `cd` and variables
  carry from line to line, and the shell's flags (`-e`) decide whether a failing line stops
  it. just runs each line in a new shell.
- **Arguments are argv.** `{{arg}}` inside `sh` is refused unless the recipe sets
  `interpolate_args = true` (dangerous: argument text becomes shell code). just pastes
  arguments into the script text.
- **Dependencies with arguments** run once per distinct argument list, and a dependency
  cycle is an error that names the loop.
- **Variables are lazy**: a `sh` var runs at most once, and only when something uses it.
  Vars are interpolated before a step runs; just evaluates every assignment at startup.
- **dotenv**: the real environment wins over the file, as in just.
- **Echo**: deck prints `deck: recipe/step` and `$ command` on stderr before each step, not
  each line; `--quiet` turns it off.
- **Approval**: an `approve` step needs a terminal or `--yes`; a non-interactive run
  without `--yes` fails before the steps after it.
- **Secrets**: `secrets = [NAME]` makes a variable required and redacts it from the output.
- **Not supported**: `if`/`else` expressions and most functions, `[linux]`/`[macos]`
  attributes (use `case {{deck.os}} in ...` in `sh`), `import` and `mod`, `[no-cd]`,
  `[parallel]`, `set fallback`, and running recipes from several justfiles at once.

`.deck/` holds dam plans that `dam` steps save; add it to `.gitignore`.
