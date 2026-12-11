# deck

deck runs recipes, on your machine and on a server.

- **Locally**, `deck run` is a task runner like `just`: recipes in a `deck.dcf` file, with
  arguments, dependencies, variables, environment, `cmd` steps that run without a shell and
  `sh` steps that do. No server and no network.
- **On a server**, the same recipes become pipelines: deck queues, gates, approves and runs
  them for repositories in git, with signed webhooks, worker pools, secrets, an approval
  flow, policy gates, drift detection, a tamper-evident audit log, notifications, GitHub
  statuses and pull request comments, single sign-on, and several servers on PostgreSQL
  for high availability. A recipe's `approve`
  step is where a run waits for people, and a commit cannot remove or move that gate.
  [dam](https://github.com/17robots/dam) stacks are the built-in pipeline kind.

Workers dial out to the server, so they can run anywhere, including as
[desk](https://github.com/17robots/desk) workloads.

```
git push ──webhook──▶ deck server ◀──long-poll── deck worker ──▶ git fetch <sha>
                       │  SQLite or PostgreSQL                   steps before the gate (or dam plan)
   reviewer ──approve──┘  runs, artifacts, logs, audit           steps after it, with the approved artifacts
```

Status: 0.2.0. See [docs/ROADMAP.md](docs/ROADMAP.md) for what comes next.

## Recipes

```dcf
//@schema $deck/deck.schema.dcf
shell = [bash, "-euo", pipefail, "-c"]
vars { version { sh = "git describe --tags --always" } }

recipes {
  build {
    doc = "Build the binary"
    cmd = [go, build, "-ldflags", "-X main.version={{version}}", "-o", "build/app", "."]
  }
  test {
    deps = [build]
    args = ["*pkgs"]
    cmd = [go, test, "{{pkgs}}"]
  }
  release {
    args = [target]
    steps {
      package { cmd = [tar, czf, "app.tgz", "build/app"], artifacts = ["app.tgz"] }
      ok      { approve = "Ship app.tgz to {{target}}?" }
      ship    { sh = "scp app.tgz \"$1\":/srv/app/" }
    }
  }
}
```

```sh
deck list                 # recipes, their arguments and docs (also --list)
deck run test ./api ./db  # deps first, each once; arguments are argv
deck run release prod     # asks before `ship`; --yes answers, --dry-run prints the steps
deck show release
deck init                 # a starter deck.dcf
deck schemas              # installs deck.schema.dcf for `dcf lsp` completion
```

Exit codes propagate, Ctrl-C and SIGTERM reach the running step, output streams live.
Recipe `secrets` come from the environment (or `dial run -- deck run ...`), are required,
and are redacted from the output. [The deck.dcf reference](docs/recipes.md) has every
field; [Migrating from just](docs/migrating-from-just.md) maps justfile features to deck.

## A server in a minute

```sh
openssl rand -hex 24 > admin.tok
deck server --addr 127.0.0.1:9300 --data-dir ./deck-data --admin-token-file admin.tok
export DECK_SERVER=http://127.0.0.1:9300 DECK_TOKEN=$(cat admin.tok)

deck token create --subject worker-1 --role worker --json      # prints the token once
DECK_WORKER_TOKEN=deck_... deck worker --server "$DECK_SERVER" &

deck pipeline create app --repo https://github.com/acme/app.git --recipe release --protect '*'
deck runs trigger app --arg prod
deck runs approve run-0123abcd --note "reviewed"
```

> **Set `protected_steps` when you create a pipeline.** A new pipeline's first run has no
> trusted baseline: its gate comes from the commit's own recipe alone, so a first push
> without an approve step would run every step unapproved. `--protect '*'` (or the steps
> that deploy) makes the first run wait too.

Open `http://127.0.0.1:9300/ui` and log in with a token to see pipelines, runs, plans and
logs, and to trigger, approve, reject or cancel runs.

## Documentation

The documentation site is **<https://17robots.github.io/deck/>**. Its pages live in this
repository:

- [Getting started](docs/getting-started.md): the local runner and a server.
- [Server and workers](docs/server.md): pipelines, runs and their states, triggers and
  webhooks, worker pools, roles and tokens.
- [Pipelines, gates and approvals](docs/pipelines.md): how a recipe run waits, who may approve
  it, policy, and exact-plan applies.
- [Migrating from just](docs/migrating-from-just.md).
- [Operations](docs/operations.md): backup and restore, the audit anchor, upgrades.
- [deck.dcf reference](docs/recipes.md), [CLI reference](docs/cli.md) and
  [HTTP API](docs/api.md).
- [Security model](SECURITY.md) and [Roadmap](docs/ROADMAP.md).

## Building

```sh
mise install          # the pinned Dyn SDK, dcf and dam
just deps build       # dyn get; dyn build . --output build/deck
just test             # unit tests, plain, --race and --check-memory --check-overflow
just smoke            # live suites: smoke_local.sh (the recipe runner), smoke.sh (needs dam, git,
                      # curl, python3) and smoke_basic.sh
just site             # the documentation site into build/site (pure Dyn, site/)
just site-check       # build it and check links, anchors and the deck.dcf reference against the schema
```

### Supported dam versions

Workers need dam 0.29.0 through 0.31.0; the smoke suite and CI run 0.31.0, pinned in
`mise.toml` and `.github/workflows/test.yml`. deck relies on `dam-plan/v2` plan files,
`dam plan --out --detailed-exitcode`, `dam policy check --plan --json`, `dam apply PLAN` and
`dam project plan|apply|destroy` with `--policy`/`--policy-json`. A newer dam is supported once
the pin is raised and the suite passes against it.

Serving TLS (`--tls-cert`, `--tls-key`) needs a Linux build; on macOS terminate TLS in front
of deck. See [SECURITY.md](SECURITY.md) for the security model.

## License

MIT
