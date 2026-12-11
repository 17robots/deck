# Getting started

deck is one binary with two jobs. On your machine, `deck run` runs recipes from a
`deck.dcf` file, like `just`. On a server, the same recipes become pipelines that deck
queues, gates, approves and runs for repositories in git. This page sets up both.

## Install

With [mise](https://mise.jdx.dev):

```sh
mise use -g github:17robots/deck@0.3.1
deck --version
```

Or download a release archive from
[GitHub releases](https://github.com/17robots/deck/releases) (Linux x86_64 and aarch64,
macOS aarch64) and put `deck` on your `PATH`. `deck self-update` replaces the binary with
the latest release later.

To build from source you need the pinned Dyn SDK (`mise install` in a checkout installs it):

```sh
mise install
deck run deps
deck run release       # build/deck
```

## The local runner

### A first deck.dcf

`deck init` writes a starter file in the current directory. Edit it, or start from this one:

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
    doc = "Run the tests"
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

### Running recipes

```sh
deck list                 # recipes, their arguments and docs (also deck --list)
deck run test ./api ./db  # deps first, each once; arguments are argv
deck run release prod     # asks before `ship`; --yes answers, --dry-run prints the steps
deck show release         # a recipe's arguments, deps and steps
```

deck looks for `deck.dcf` in the current directory and its parents, and runs recipes from
the file's directory. Exit codes propagate, Ctrl-C and SIGTERM reach the running step, and
output streams live. `cmd` steps run without a shell; arguments are data and never become
shell code unless a recipe explicitly opts in.

### Editor support

```sh
deck schemas
```

installs `deck.schema.dcf` under `~/.deck/schemas` and registers the `$deck` prefix with dcf,
so a file starting with `//@schema $deck/deck.schema.dcf` gets completion and checks from
`dcf lsp`. [The deck.dcf reference](recipes.md) covers every field, and
[Migrating from just](migrating-from-just.md) maps justfile features to deck.

## A server

A deck server keeps pipelines, runs, logs, artifacts and the audit log in SQLite under a
data directory, and hands jobs to workers that dial out to it.

### Start the server

```sh
openssl rand -hex 24 > admin.tok
deck server --addr 127.0.0.1:9300 --data-dir ./deck-data --admin-token-file admin.tok \
  --audit-anchor /mnt/other-disk/deck-audit.anchor

export DECK_SERVER=http://127.0.0.1:9300 DECK_TOKEN=$(cat admin.tok)
deck stack list
```

The first start creates `deck-data/deck.db` and `deck-data/master.key` (mode 0600). The
master key seals secrets and keys the audit chain: back it up apart from the database
([Operations](operations.md)). Serve TLS with `--tls-cert`/`--tls-key` (Linux builds) or
behind a TLS proxy anywhere beyond loopback.

### Add workers

Workers need `git` (and `dam` for dam stacks and `dam` steps). Each pool gets its own token:

```sh
deck token create --subject worker-1 --role worker --json                    # prints the token once
deck token create --subject pr-worker-1 --role worker --pool proposed --json

DECK_WORKER_TOKEN=deck_... deck worker --server http://127.0.0.1:9300 --work-dir /var/lib/deck-worker
```

Proposed-pool workers run pull request code: give them their own machine or user
([Security model](../SECURITY.md#worker-isolation)).
`examples/deck-worker.desk.dcf` runs workers as a desk workload.

### A first pipeline

A recipe pipeline runs one recipe of the repository's `deck.dcf` on every push:

```sh
deck pipeline create app --repo https://github.com/acme/app.git --recipe release \
  --protect '*' --approvals 1
deck runs trigger app --arg prod
deck runs list --stack app
deck runs logs run-0123abcd --follow
deck runs approve run-0123abcd --note "reviewed"
```

> **Set `protected_steps` when you create a pipeline.** A new pipeline's first run has no
> trusted baseline: its gate comes from the commit's own recipe alone. `--protect '*'` (or
> the steps that deploy) makes the first run wait too.

A dam stack is the other pipeline kind:

```sh
deck stack create network --repo https://github.com/acme/infra.git --path network \
  --approvals 2 --drift-schedule "0 * * * *" --secret-file git_token=github-readonly.token
```

### People and the web UI

```sh
deck token create --subject alice --role writer --stacks 'app,network' --json
deck identity map github:alice-gh alice
deck identity map email:alice@acme.example alice
```

Open `http://127.0.0.1:9300/ui` and log in with an admin, writer or reader token to see
pipelines, runs, plans, policy results and logs, and to trigger, approve, reject or cancel
runs. The identity map is how deck knows who wrote a change, so nobody approves their own
([Pipelines, gates and approvals](pipelines.md#approvals)).

### Webhooks

```sh
openssl rand -hex 32 > github-webhook.secret
deck server ... --github-secret-file github-webhook.secret
```

Point a GitHub webhook (content type `application/json`, the `push` and `pull_request`
events) at `https://deck.example/v1/webhooks/github` with that secret. Pushes queue tracked
runs; pull requests queue proposed runs. [Server and workers](server.md#triggers) has the
generic webhook too.

## Next steps

- [Server and workers](server.md): runs, states, triggers, pools, roles.
- [Pipelines, gates and approvals](pipelines.md): how a run waits, and for whom.
- [Operations](operations.md): backups, the audit anchor and upgrades.
- [Security model](../SECURITY.md): what deck defends against, and what it does not.
