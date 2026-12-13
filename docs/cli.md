# CLI reference

`deck` with no arguments, or `deck --help`, prints this summary. `deck --version`, `deck -V`, or `deck version` prints the version.

## Recipes

These read `deck.dcf` in the current directory or the nearest parent and need no server.
[The deck.dcf reference](recipes.md) describes the file.

```
deck run [--file F] [--dry-run|-n] [--yes|-y] [--quiet|-q] [--set VAR=VALUE]... [--dam PATH] [RECIPE [ARG...]]
deck list | deck --list | deck -l
deck show RECIPE
deck init [FILE]
deck schemas [DIR]
deck completions <bash|zsh|fish>
```

| Command | What it does |
| --- | --- |
| `deck run RECIPE ARG...` | runs the recipe's deps (each once), then its steps, with the arguments as argv. With no name, the file's `default` recipe or its first public one |
| `deck list` | the public recipes, grouped by `group`, with their arguments and docs |
| `deck show RECIPE` | a recipe's arguments, deps and steps, resolved |
| `deck init [FILE]` | writes a starter `deck.dcf` (refuses to overwrite) |
| `deck schemas [DIR]` | installs `deck.schema.dcf` (default `~/.deck/schemas`) and registers the `$deck` prefix for `dcf lsp` |
| `deck completions <bash\|zsh\|fish>` | prints a shell completion script with dynamic tab-completion for recipes in `deck.dcf` (`eval "$(deck completions bash)"`) |

| Flag | Meaning |
| --- | --- |
| `--file F` | the recipe file (default: `deck.dcf` here or in a parent) |
| `--dry-run`, `-n` | print each step's resolved command and run nothing (`sh` vars the commands use are still computed) |
| `--yes`, `-y` | answer yes to `approve` steps; without a terminal and without `--yes`, an approve step fails the run |
| `--quiet`, `-q` | drop deck's own `deck: recipe/step` and `$ command` lines |
| `--set VAR=VALUE` | override a var |
| `--dam PATH` | the dam binary for `dam` steps (default `$DAM`, then `dam` on `PATH`) |

`deck run` exits with the failing step's exit status (128 + the signal number when a signal
killed it), 1 for an approval answered no, and 2 for a usage error or an invalid file.
`deck run list|show|logs|plan|trigger|approve|reject|cancel|discard` are the server's
`deck runs` commands unless `deck.dcf` has a recipe of that name.

## Server

```
deck server [--dev] [--addr 127.0.0.1:9300] [--data-dir DIR] [--admin-token-file F] [--tls-cert C --tls-key K]
            [--github-secret-file F] [--webhook-secret-file F] [--lease-secs 60] [--poll-wait-secs 25]
            [--secure-cookies] [--port-file F] [--audit-anchor F] [--public-url URL] [--outbound-ca F]
            [--github-token-file F] [--github-api URL] [--github-status-details]
            [--oidc-issuer URL --oidc-client-id ID --oidc-client-secret-file F] [--oidc-scopes S]
            [--oidc-label TEXT] [--oidc-api-tokens]
            [--pg-url-file F] [--pg-ca F] [--server-name NAME]
```

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--addr` | `DECK_ADDR` | listen address (default `127.0.0.1:9300`; port 0 picks one) |
| `--data-dir` | `DECK_DATA_DIR` | the SQLite database (unless `--pg-url-file`) and `master.key` (default `deck-data`) |
| | `DECK_MASTER_KEY` | the master key as 64 hex digits, instead of `master.key` |
| `--admin-token-file` | `DECK_ADMIN_TOKEN` | the bootstrap admin token (at least 24 characters), installed as token id `admin` |
| `--tls-cert`, `--tls-key` | | serve HTTPS (Linux builds) |
| `--github-secret-file` | `DECK_GITHUB_WEBHOOK_SECRET` | turns on `POST /v1/webhooks/github` |
| `--webhook-secret-file` | `DECK_WEBHOOK_SECRET` | turns on `POST /v1/webhooks/generic/:name` |
| `--lease-secs` | | how long a worker holds a run without a heartbeat (5-3600, default 60) |
| `--poll-wait-secs` | | how long a worker's poll waits for a job (0-120, default 25) |
| `--secure-cookies` | | mark UI cookies `Secure` behind a TLS proxy |
| `--port-file` | | write the port the server listens on to this file |
| `--audit-anchor` | `DECK_AUDIT_ANCHOR` | mirror the audit chain's signed head to this file and check it at start ([Operations](operations.md#the-audit-log-and-its-anchor)) |
| `--public-url` | `DECK_PUBLIC_URL` | the address people open deck at, for links in notifications and the sign-in redirect |
| `--outbound-ca` | `DECK_OUTBOUND_CA` | a PEM bundle of CAs that replaces the system's for outgoing connections (notifications, GitHub) |
| `--github-token-file` | `DECK_GITHUB_TOKEN_FILE`, `DECK_GITHUB_TOKEN` | a GitHub token for commit statuses and pull request comments ([GitHub](github.md)) |
| `--github-api` | `DECK_GITHUB_API` | the GitHub API's base URL (default `https://api.github.com`) |
| `--github-status-details` | `DECK_GITHUB_STATUS_DETAILS=1` | a failed run's commit status shows its error (off: a generic text and the link) |
| `--oidc-issuer` | `DECK_OIDC_ISSUER` | turns on sign-in through this OpenID Connect provider ([Sign-in](sign-in.md)); needs `--public-url` |
| `--oidc-client-id` | `DECK_OIDC_CLIENT_ID` | deck's client id at the provider |
| `--oidc-client-secret-file` | `DECK_OIDC_CLIENT_SECRET` | the client secret |
| `--oidc-scopes` | | scopes to ask for (default `openid email profile`) |
| `--oidc-label` | | the sign-in button's text (default "single sign-on") |
| `--oidc-api-tokens` | | accept the provider's ID tokens for deck on the API |
| `--pg-url-file` | `DECK_PG_URL` | keep the state in this PostgreSQL database instead of SQLite, shared with other servers ([High availability](ha.md)) |
| `--pg-ca` | `DECK_PG_CA` | a PEM bundle of CAs that replaces the system's for the database's certificate |
| `--server-name` | `DECK_SERVER_NAME` | this server's name among the others (default `deck-` and random hex) |

## Worker

```
deck worker --server URL [--token-file F] [--name N] [--work-dir DIR] [--dam PATH] [--git PATH]
            [--inherit-env A,B] [--ca FILE] [--once] [--keep-workspaces] [--no-cgroup] [--poll-wait-secs 25]
```

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--server` | `DECK_SERVER` | the server's URL |
| `--token-file` | `DECK_WORKER_TOKEN` | the worker token; `--token` on the command line is refused |
| `--name` | `DECK_WORKER_NAME` | the name runs show (default the host name) |
| `--work-dir` | | where job workspaces are created (default `$TMPDIR/deck-worker`) |
| `--dam`, `--git` | | the binaries to run (default: found on `PATH`) |
| `--inherit-env` | | names of the worker's environment variables jobs also get (never `DECK_WORKER_*`, `DECK_TOKEN` or `DECK_GIT_*`) |
| `--ca` | `DECK_CA` | a PEM bundle to trust for the server's certificate |
| `--once` | | exit after one job |
| `--keep-workspaces` | | keep job workspaces for debugging (they hold the job's files) |
| `--no-cgroup` | | do not put jobs in cgroups of their own (Linux) |

## Pipelines

`deck stack` and `deck pipeline` are the same command.

```
deck stack list | show NAME | delete NAME
deck stack create|update NAME [flags]
```

| Flag | Setting |
| --- | --- |
| `--repo URL` | the git repository (https, ssh or file; no credentials in the URL) |
| `--branch B` | the tracked branch (default `main`) |
| `--path P` | the directory inside the repository |
| `--stack-file F`, `--project-file F`, `--recipe R` | what runs: a dam stack (default `stack.dcf`), a dam project, or a recipe of `deck.dcf` |
| `--protect STEP,...` | recipe pipelines: steps that always need approval: `*`, `recipe` or `recipe/step` |
| `--github-repo OWNER/NAME`, `--github-comments true\|false` | where statuses and pull request comments go, and whether to comment ([GitHub](github.md)) |
| `--after PIPELINE,...` | queue a tracked run when a tracked run of one of these applies a change (`''` for none; [Dependencies](pipelines.md#dependencies)) |
| `--policy-file F` | a policy file in the repository, read at the head of the tracked branch |
| `--policy-local FILE`, `--clear-policy-local` | a policy kept in deck (admin), or remove it |
| `--approvals N` | approvals an apply needs (`required_approvals`) |
| `--autodeploy true\|false` | apply tracked runs whose plan passed policy without warnings, unapproved |
| `--allow-self-approval true\|false` | let people approve their own changes |
| `--allow-unmapped-authors true\|false` | allow approval when a pusher or author has no identity mapping |
| `--drift-schedule CRON` | a 5-field cron (UTC) for drift runs |
| `--drift-remediate true\|false` | queue a tracked run when drift is found |
| `--pool P`, `--proposed-pool P` | the worker pools for tracked/drift/destroy runs and for proposed runs |
| `--timeout SECS` | a run's time limit (default 3600) |
| `--env K=V`, `--unset K` | set or remove a variable |
| `--secret K=V`, `--secret-file K=PATH`, `--secret-env K=ENVVAR` | set a secret from a value, a file or an environment variable of the CLI |
| `--plan-safe-secret K=V`, `--plan-safe-secret-file K=PATH` | a secret proposed runs get too |

## Runs

```
deck runs list [--stack S] [--state X] [--limit N]
deck runs show ID | logs ID [--follow] | plan ID [--out F]
deck runs trigger NAME [--type tracked|proposed|drift|destroy] [--branch B] [--commit SHA] [--message M] [--arg VALUE]... [--rollback]
deck runs approve|reject|cancel|discard ID [--note TEXT]
```

| Command | What it does |
| --- | --- |
| `list` | runs, newest first, filtered by pipeline and state |
| `show` | a run: state, commit, plan summary, policy result, artifact SHA-256, approvals |
| `logs` | the run's log; `--follow` streams it until the run ends |
| `plan` | the stored plan or artifact bundle (`--out F` writes it to a file) |
| `trigger` | queue a run (default `tracked` of the branch head); `--arg` passes recipe arguments; `--rollback` (admin) applies an older `--commit` |
| `approve`, `reject` | decide on a run waiting at `unconfirmed` |
| `cancel` | stop a queued or running run (its process tree is killed) |
| `discard` | drop a run waiting for approval |

## Tokens, people, identities and the audit log

```
deck token create --subject S --role admin|writer|reader|worker [--stacks GLOBS|'*'] [--pool P] [--ttl SECS]
deck token list | revoke ID
deck user list | grant SUBJECT --role admin|writer|reader [--stacks GLOBS] | revoke SUBJECT
deck identity list | map github:LOGIN|email:ADDRESS|oidc:SUB SUBJECT | unmap IDENTITY
deck audit [--limit N] | --verify [--data-dir DIR [--anchor F]]
```

A writer token needs `--stacks` (`'*'` for every pipeline); a worker token belongs to one
`--pool` (default `default`). `--ttl` makes a token expire. `deck token create` prints the
token once. [Server and workers](server.md#roles-and-tokens) describes the roles, and
[Pipelines, gates and approvals](pipelines.md#nobody-approves-their-own-change) the identity
map. `deck user` grants roles to people who sign in through OpenID Connect; they also need
an `oidc:<sub>` mapping ([Sign-in](sign-in.md)). Revoking a grant, or unmapping the
identity, ends their sessions.

## Notifications

```
deck notify set NAME --kind webhook|slack|email --url URL|--url-file F|--url-env VAR --events E,...|'*'
                [--stacks GLOBS] [--secret-file F|--secret-env VAR] [--from ADDR --to ADDR,...]
deck notify list | delete NAME | test NAME
deck notify deliveries [--run ID] [--limit N]
```

Admin only. `set` creates or replaces a channel; `test` queues a `test` event on it;
`deliveries` lists recent deliveries with their state and last error.
[Notifications](notifications.md) describes the kinds, events and retries.

## Self-update

```
deck self-update [VERSION] [--check] [--force]
```

Replaces the binary with the latest release (or `VERSION`) from GitHub, after checking its
SHA-256 against the release's `SHA256SUMS.txt`. `--check` only reports whether there is a
newer one. Restart running servers and workers afterwards.

## Client options

Every command that talks to a server reads:

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--server URL` | `DECK_SERVER` | the server (default `http://127.0.0.1:9300`) |
| `--token T`, `--token-file F` | `DECK_TOKEN` | the API token |
| `--ca FILE` | `DECK_CA` | a PEM bundle to trust |
| `--json` | | print the server's JSON answer |

Exit status: 0 on success, 1 on a failure, 2 on a usage error, 3 when the token is refused
(401 or 403) and 4 when the thing asked for does not exist (404).
