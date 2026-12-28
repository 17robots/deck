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

Status: 0.3.24. See [docs/ROADMAP.md](docs/ROADMAP.md) for what comes next, or walk through [`starter-stack`](https://github.com/17robots/starter-stack) (Stages 1–7).

![Deck Web Console](https://17robots.github.io/screenshots/deck.png)

## Install

```bash
# Homebrew (macOS Apple Silicon & Linux)
brew tap 17robots/tap && brew install deck

# Or mise (pinned & SLSA-attested)
mise use -g github:17robots/deck@latest

# Or verified one-shot installer (no brew or mise required)
curl -fsSL https://17robots.github.io/install.sh | sh -s -- deck
```

## Recipes

Bare-minimum `deck.dcf` (4 lines):

```dcf
recipes {
  test { cmd = [go, test, "./..."] }
  build { cmd = [go, build, "."] }
}
```

Run `deck test` (or `deck r test` / `deck run test`). A fuller example with variables,
dependencies, artifacts, and an approval gate:

```dcf
//@schema $deck/deck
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
deck list [--json]        # recipes, their arguments and docs (also --list)
deck test ./api ./db      # shorthand when the name isn't a built-in (same as `deck run` / `deck r`)
deck r -n release prod    # short alias with runner flags: --dry-run (-n), --yes (-y), --set
deck run release prod     # asks before `ship`; --yes answers, --dry-run prints the steps
deck show release [--json]
deck doctor [--json]      # check deck.dcf, $deck schemas, git/dam/dcf, active context & server
deck init                 # a starter deck.dcf
deck schemas              # installs deck.schema.dcf for `dcf lsp` (`//@schema $deck/deck`)
```

Exit codes propagate, Ctrl-C and SIGTERM reach the running step, output streams live.
Recipe `secrets` come from the environment (or `dial run -- deck run ...`), are required,
and are redacted from the output. [The deck.dcf reference](docs/recipes.md) has every
field; [Migrating from just](docs/migrating-from-just.md) maps justfile features to deck.

## A server in a minute

For local development, bring up a server, an embedded worker, an auto-configured `dev` CLI
context, and the zero-JS web portal (with automatic localhost Suite Switcher links to sibling
`desk`/`dial`/`door` dev servers) in one command:

```sh
deck server --dev         # pass --no-dev-worker to disable the embedded worker
```

In another terminal, `deck whoami`, `deck stack list`, and `deck runs list` work immediately
without manually exporting `DECK_SERVER` or `DECK_TOKEN`. Manage multiple servers with saved
contexts (`~/.config/deck/config.dcf`, mode `0600`):

```sh
deck login https://deck.example.com --name prod --token-file admin.tok   # or prompt via hidden TTY input / DECK_TOKEN
deck context list                                                        # list saved contexts (* marks active)
deck context use prod                                                    # switch active context
deck context current [--json]                                            # show active context
deck context rm prod                                                     # remove a saved context
deck logout                                                              # remove the active context
```

For production, pass `--config deck.server.dcf` (or drop `deck.server.dcf` in the working
directory) instead of repeating CLI flags:

```dcf
addr = "127.0.0.1:9300"
data_dir = "./deck-data"
admin_token_file = "admin.tok"
```

```sh
openssl rand -hex 24 > admin.tok
deck server --config deck.server.dcf
deck login http://127.0.0.1:9300 --token-file admin.tok

deck token create --subject worker-1 --role worker --json      # prints the token once
DECK_WORKER_TOKEN=deck_... deck worker --server http://127.0.0.1:9300 &  # dam is optional for recipe pipelines

deck pipeline create app --repo https://github.com/acme/app.git --recipe release --protect '*'
deck runs trigger app --arg prod
deck runs approve run-0123abcd --note "reviewed"
```

> **Set `protected_steps` when you create a pipeline.** A new pipeline's first run has no
> trusted baseline: its gate comes from the commit's own recipe alone, so a first push
> without an approve step would run every step unapproved. `--protect '*'` (or the steps
> that deploy) makes the first run wait too.

Open `http://127.0.0.1:9300/ui` and log in with a token to see pipelines, runs, plans and
logs, and to trigger, approve, reject or cancel runs. Use the **Simple | Full** toggle in the
sidebar footer to switch between focused pipeline/run operations and full administration
(tokens, users & identities, notifications, audit log). Configure `DIAL_UI_URL`,
`DOOR_UI_URL`, `DESK_UI_URL`, or `DECK_UI_URL` to show the zero-JS 17robots suite switcher.

## Verifying a release

Releases from v0.3.0 on publish, beside the archives, `SHA256SUMS.txt`, its Ed25519
signature `SHA256SUMS.txt.minisig`, and GitHub build provenance attestations for every
archive and `SHA256SUMS.txt`.

- `deck self-update` checks the signature against the 17robots release keys built into the
  binary before it trusts `SHA256SUMS.txt`, and refuses a release from v0.3.0 on whose
  signature is missing, does not verify, names another release or comes from an unknown key.
  mise (`github:17robots/deck`) checks the attestations on install.
- By hand, next to the downloaded archive, `SHA256SUMS.txt` and `SHA256SUMS.txt.minisig`:

  ```sh
  minisign -Vm SHA256SUMS.txt -P RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix
  sha256sum -c --ignore-missing SHA256SUMS.txt
  gh attestation verify deck-VERSION-linux-x86_64.tar.gz -R 17robots/deck \
    --signer-workflow 17robots/kit/.github/workflows/release.yml
  ```

The release key is `13081604649E754A`; [kit](https://github.com/17robots/kit#release-signing) holds
the trusted keys and describes the format and key rotation. In an emergency (say, a release
signed by a key this binary does not know yet) `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` skips the
signature check; the archive is still checked against `SHA256SUMS.txt`.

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
mise install                      # the pinned Dyn SDK, dcf, deck and dam
deck run deps && deck run build   # dyn get; dyn build . --output build/deck
deck run check                    # type-check host and aarch64-macos
deck run test                     # unit tests (core & cli), plain, --race and --check-memory
deck run schemas                  # validate schemas/deck.schema.dcf
deck run install                  # build release binary and install to ~/.local/bin/deck
deck run smoke                    # live suites: smoke_local.sh, smoke.sh (needs dam, git, curl, python3), smoke_basic.sh
deck run site                     # the documentation site into build/site (pure Dyn, site/)
deck run site-check               # build it and check links, anchors and the deck.dcf reference against the schema
```

### Supported dam versions

Workers only need `dam` when executing `dam` stacks/projects or `dam` recipe steps (recipe-only
pipelines run without `dam`). When used, workers support dam 0.29.0 through 0.33.7; the smoke
suite and CI run 0.33.7, pinned in `mise.toml` and `.github/workflows/test.yml`. deck relies on
`dam-plan/v2` plan files, `dam plan --out --detailed-exitcode`, `dam policy check --plan --json`,
`dam apply PLAN` and `dam project plan|apply|destroy` with `--policy`/`--policy-json`. A newer
dam is supported once the pin is raised and the suite passes against it.

Serving TLS (`--tls-cert`, `--tls-key`) needs a Linux build; on macOS terminate TLS in front
of deck. See [SECURITY.md](SECURITY.md) for the security model.

## License

MIT
