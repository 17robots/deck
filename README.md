# deck

deck queues, gates, approves and runs [dam](https://github.com/17robots/dam) plans and applies
for stacks kept in git. It is the run service of the 17robots stack: a single native binary
with a JSON API, a server-rendered web UI, signed webhooks, an approval flow, policy gates,
drift detection and a tamper-evident audit log. Workers dial out to the server, so they can
run anywhere, including as [desk](https://github.com/17robots/desk) workloads.

```
git push ──webhook──▶ deck server ◀──long-poll── deck worker ──▶ git fetch <sha>
                       │  SQLite                                 dam plan --out plan.json
   reviewer ──approve──┘  runs, plans, logs, audit               dam policy check
                                                                 dam apply plan.json
```

Status: milestone 1. See [docs/ROADMAP.md](docs/ROADMAP.md) for what comes next.

## Concepts

- **Stack**: a git repository, a branch, a path inside it, and what dam runs there: one stack
  file (`stack_file`, default `stack.dcf`) or a dam project (`project_file`). A stack can also
  carry a policy (set in deck, and/or a policy file in the repository), environment variables
  and secrets, how many approvals an apply needs and whether a run's author may give one,
  autodeploy, a drift schedule (cron) and two worker pools: `worker_pool` for tracked, drift
  and destroy runs, and `proposed_pool` (default `proposed`) for proposed runs.
- **Run**: one plan (and maybe apply) of a stack at one commit. Types:
  - `tracked`: plan the branch, then apply the reviewed plan once approved. Its commit must be
    on the stack's branch and descend from the last applied commit; an admin can trigger a
    `--rollback` run to apply an older one (audited);
  - `proposed`: plan only (pull requests), on the proposed pool with only `plan_safe` secrets;
  - `drift`: plan the last applied commit to find changes made outside deck;
  - `destroy`: destroy everything the stack manages, after approval.
- **States**: `queued → preparing → planning → unconfirmed → confirmed → applying → finished`,
  or `failed`, `discarded` (rejected) and `canceled`. A plan without changes finishes at once.

Only one tracked or destroy run per stack is past `queued` at a time; proposed and drift runs
run in parallel.

## Quick start

```sh
# Server: a data directory (SQLite database and master key) and a bootstrap admin token.
openssl rand -hex 24 > admin.tok
deck server --addr 127.0.0.1:9300 --data-dir ./deck-data --admin-token-file admin.tok \
  --github-secret-file github-webhook.secret

export DECK_SERVER=http://127.0.0.1:9300 DECK_TOKEN=$(cat admin.tok)

# A stack, and tokens for the two pools' workers.
deck stack create network --repo https://github.com/acme/infra.git --path network \
  --policy-local guardrails.dcf --policy-file policy/extra.dcf --approvals 2 \
  --drift-schedule "0 * * * *" --secret-env DAM_SECRET_api_key=API_KEY \
  --secret-file git_token=github-readonly.token
deck token create --subject worker-1 --role worker --json                    # prints the token once
deck token create --subject pr-worker-1 --role worker --pool proposed --json

# People: a writer token each, and who they are in git and on GitHub (approvals need this).
deck token create --subject alice --role writer --stacks network --json
deck identity map github:alice-gh alice
deck identity map email:alice@acme.example alice

# Workers (anywhere that can reach the server; need dam and git). Proposed-pool workers run
# pull request code: give them their own machine or user (SECURITY.md).
DECK_WORKER_TOKEN=deck_... deck worker --server http://127.0.0.1:9300 --work-dir /var/lib/deck-worker

# Runs.
deck run trigger network                 # a tracked run of the branch head
deck run list --stack network
deck run logs run-0123abcd --follow
deck run approve run-0123abcd --note "reviewed"
```

Open `http://127.0.0.1:9300/ui` and log in with an admin, writer or reader token to see
stacks, runs, plans, policy results and logs, and to trigger, approve, reject or cancel runs.

`examples/deck-worker.desk.dcf` runs workers as a desk workload.

## Triggers

| Trigger | How |
| --- | --- |
| GitHub push | `POST /v1/webhooks/github`, `push` event: a tracked run pinned to the pushed commit for every stack on that repository and branch. Tags and branch deletions are ignored, and so is a push of a commit the stack already applied or planned. |
| GitHub pull request | `pull_request` opened/synchronize/reopened against a stack's branch: a proposed run of the head commit. Pull requests from forks are ignored (their code would run with the stack's secrets). |
| Generic webhook | `POST /v1/webhooks/generic/<stack>` with `X-Deck-Timestamp` (unix seconds, within 5 minutes) and `X-Deck-Signature: sha256=<hex HMAC-SHA256 of "<timestamp>.<stack>.<body>">`. Body: `{"type": "tracked"|"proposed"|"drift", "branch", "commit_sha", "message"}`. A delivery is accepted once: replays, also with the hex in another case, are refused, and the stack name in the signed text stops a delivery for one stack being sent to another. |
| Manual | `deck run trigger`, the UI, or `POST /v1/stacks/<stack>/runs`. |
| Drift schedule | a stack's `drift_schedule` (5-field cron, UTC) queues drift runs of the last applied commit. A drift run that finds changes marks the stack drifted and, with `drift_remediate`, queues a tracked run pinned to the branch head the drift run saw. |

GitHub webhooks need `--github-secret-file` (or `DECK_GITHUB_WEBHOOK_SECRET`) and the
generic one `--webhook-secret-file` (or `DECK_WEBHOOK_SECRET`); each is off without its
secret. Signatures are HMAC-SHA256, compared in constant time. GitHub deliveries are
deduplicated on the SHA-256 of the signed body (the `X-GitHub-Delivery` id is not signed),
so a replayed delivery is refused with 409.

Signing a generic webhook from a shell:

```sh
ts=$(date +%s); body='{"type":"tracked","message":"from CI"}'
sig=$(printf '%s.%s.%s' "$ts" network "$body" | openssl dgst -sha256 -hmac "$DECK_WEBHOOK_SECRET" -r | cut -d' ' -f1)
curl -X POST "$DECK_SERVER/v1/webhooks/generic/network" -H "X-Deck-Timestamp: $ts" \
  -H "X-Deck-Signature: sha256=$sig" --data "$body"
```

## Approvals and gates

A tracked run stops at `unconfirmed` after planning. It needs `required_approvals` approvals
from distinct people with the admin role or the writer role for that stack; one rejection
discards it. Nobody approves their own change: approval is refused to the subject that
triggered the run and, for tracked runs, to anyone mapped to a pusher, author or committer
of the commits between the last applied commit and the planned one, whatever triggered the
run (the worker reports them from `git log`; GitHub pushers come from push deliveries).
People are matched only through an admin-managed identity map:

```sh
deck identity map github:mallory mallory@corp     # a GitHub login
deck identity map email:mallory@corp.example mallory@corp   # a commit author or committer
deck identity list
deck identity unmap github:mallory
```

An approval fails closed, naming the identity, while any pusher or author of the range has
no mapping, unless the stack sets `allow_unmapped_authors`. `allow_self_approval` turns the
whole check off for a stack. With `autodeploy` on, a tracked run whose plan passed policy with
no warnings goes straight to `confirmed`. Destroy runs always need approval.

- **Policy**: two sources, used together. `policy` is DCF an admin sets in deck
  (`--policy-local FILE`); people who can only push to the repository cannot change it.
  `policy_file` is a path in the repository, read from the head of the stack's tracked branch,
  never from the run's commit, so a pull request cannot weaken the policy it is checked
  against. The worker runs `dam policy check --plan` on the saved plan (for a project,
  `dam project plan --policy ... --policy-json`). A deny fails the run before anyone can
  approve it; warnings are shown and stop autodeploy.
- **Plan facts from the artifact**: whether a plan changes anything, its summary and the
  actions shown to reviewers are read by the server from the stored `dam-plan/v2` file, and
  policy counts from the report's violations, not taken from the worker's word.
- **Exactly the reviewed plan**: the plan file is stored with the run (SHA-256 shown in the UI
  and `deck run show`). The apply checks out the same commit, verifies the plan's hash and runs
  `dam apply plan.json`; dam refuses a plan whose live state changed since it was made.
- **Changed base**: changing a stack's settings after a run was planned fails that run at
  approval or before apply; trigger a new run to re-plan.

## Workers

`deck worker` polls `POST /v1/worker/poll` for its token's pool and holds one job at a time
under a lease it renews with heartbeats; a worker token can claim and report on runs of its
own pool only. For each job it creates a fresh workspace, fetches the run's branch (and the
stack's branch) with full history, and checks the run's commit is on that branch (`git
merge-base --is-ancestor`), so a commit that exists only in a fork network or under another
ref is refused; a tracked run's commit must also descend from the last applied commit unless
it is an admin's rollback run. It then checks the commit out and runs dam there with a
minimal environment: `PATH`, `HOME` and `TMPDIR` inside the workspace, the stack's
variables and secrets, `DECK_RUN_ID`, `DECK_STACK`, `DECK_RUN_TYPE`, and any names listed in
`--inherit-env`. Secret values are passed only as environment variables (dam reads
`DAM_SECRET_<name>` for `${secret.<name>}`; `DIAL_ADDR`/`DIAL_TOKEN` let dam read secrets from
dial) and are replaced by `[redacted]` in the logs, also when printed base64-, JSON- or
URL-encoded, each output stream redacted on its own and across reads.

For a private repository, give the stack a `git_token` secret (and optionally a
`git_username` variable, default `x-access-token`). Only git sees it, through a
`GIT_ASKPASS` helper in the workspace: it is never in a URL, a command line or dam's
environment. Repository URLs with credentials in them are refused. Mark the token
`plan_safe` only if proposed runs may read the repository with it.

A cancel, the stack's timeout or SIGTERM kills the job's process tree (dam's process group and
the groups it starts) and nothing else. On Linux the worker is a child subreaper and kills
every process a step left running (also ones that escaped with `setsid`) before the next
step or job; with delegated cgroup v2 each job also gets a cgroup of its own (`--no-cgroup`
turns that off). The worker prints which containment it uses at start. Stacks sharing a
pool share a trust boundary: the server warns at start about pools whose stacks span more
than one repository (SECURITY.md). A worker that dies stops heartbeating; the server fails
its run when the lease expires (`--lease-secs`, default 60).

Stacks must keep dam state in a backend that outlives the workspace (an absolute
`state { path = ... }` on a shared disk, S3, ...), since every run starts from a clean checkout.

## Roles and tokens

| Role | May |
| --- | --- |
| admin | everything: stacks, tokens, audit log, every run |
| writer | read everything; trigger, approve, reject, cancel and discard runs of the stacks matching its `--stacks` globs (`app-*,network`; required: `'*'` for every stack) |
| reader | read stacks, runs, plans and logs |
| worker | poll for jobs of its pool and report on them; nothing else |

Tokens are stored as SHA-256 hashes; `deck token revoke` ends their UI sessions too. The
bootstrap admin token (`--admin-token-file` or `DECK_ADMIN_TOKEN`) is installed as token id
`admin`; once revoked, that value stays revoked across restarts.

## Audit log

Stack changes, token changes, triggers, approvals, rejections, policy denies, apply start and
result, drift findings, rollbacks, UI logins and rejected webhooks are recorded in a hash
chain whose links are HMAC-SHA256 under a key derived from the master key, so someone who can
write the database but has not got the master key cannot rewrite it. `deck audit --verify`
checks it through the API; `deck audit --verify --data-dir DIR` checks the database file
directly. With `deck server --audit-anchor FILE` the chain's signed head is also written to a
file outside the database (put it on other storage); the server refuses to start when the log
no longer matches it, and `deck audit --verify --data-dir DIR --anchor FILE` checks it
offline, which catches a database restored from an older copy.

## API

All API calls take `Authorization: Bearer <token>`.

| Method and path | Role |
| --- | --- |
| `GET /v1/health` | none |
| `GET /v1/whoami` | any |
| `GET /v1/stacks`, `GET /v1/stacks/:name` | reader |
| `POST /v1/stacks`, `POST /v1/stacks/:name`, `POST /v1/stacks/:name/delete` | admin |
| `POST /v1/stacks/:name/runs` | writer |
| `GET /v1/runs?stack=&state=&limit=`, `GET /v1/runs/:id`, `GET /v1/runs/:id/logs?after=`, `GET /v1/runs/:id/plan` | reader |
| `POST /v1/runs/:id/approve`, `/reject`, `/cancel`, `/discard` | writer |
| `GET /v1/tokens`, `POST /v1/tokens`, `POST /v1/tokens/:id/revoke` | admin |
| `GET /v1/identities` | reader |
| `POST /v1/identities` (`identity`, `subject`), `POST /v1/identities/delete` (`identity`) | admin |
| `GET /v1/audit?limit=`, `GET /v1/audit/verify` | admin |
| `POST /v1/webhooks/github`, `POST /v1/webhooks/generic/:stack` | signature |
| `POST /v1/worker/poll`, `POST /v1/worker/runs/:id/progress`, `/complete` | worker |

Stack bodies take `repo`, `branch`, `path`, `stack_file` or `project_file`, `policy_file`,
`policy`, `autodeploy`, `required_approvals`, `allow_self_approval`,
`allow_unmapped_authors`, `drift_schedule`,
`drift_remediate`, `worker_pool`, `proposed_pool`, `timeout_secs`, `env {}`, `secrets {}` and
`unset []`. A secret is a string, or `{"value": "...", "plan_safe": true}` for one proposed
runs get too. Secret values are sealed with the server's master key (ChaCha20-Poly1305) and
never returned. Run triggers take `type`, `branch`, `commit_sha`, `message` and (admins only)
`rollback`.

## Building

```sh
mise install          # the pinned Dyn SDK, dcf and dam
just deps build       # dyn get; dyn build . --output build/deck
just test             # unit tests, plain, --race and --check-memory --check-overflow
just smoke            # live suites: scripts/smoke.sh (needs dam, git, curl, python3) and smoke_basic.sh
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
