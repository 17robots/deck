# Server and workers

```
git push ──webhook──▶ deck server ◀──long-poll── deck worker ──▶ git fetch <sha>
                       │  SQLite or PostgreSQL                   steps before the gate (or dam plan)
   reviewer ──approve──┘  runs, artifacts, logs, audit           steps after it, with the approved artifacts
```

`deck server` keeps pipelines, runs, logs, artifacts, tokens and the audit log, and serves
the API, the web UI and the webhooks. `deck worker` dials out to it, claims jobs and runs
them in fresh workspaces, so workers can run anywhere that reaches the server, including as
[desk](https://github.com/17robots/desk) workloads.

## Pipelines

A **pipeline** (or stack; the two names are one resource, and `deck stack` and
`deck pipeline` are one command) is a git repository, a branch, a path inside it, and what
runs there:

- a recipe of the `deck.dcf` there (`recipe`): a [recipe pipeline](pipelines.md#recipe-pipelines);
- one dam stack file (`stack_file`, default `stack.dcf`);
- a dam project (`project_file`).

A pipeline can also carry a policy (set in deck, and/or a policy file in the repository),
environment variables and secrets, how many approvals an apply needs and whether a run's
author may give one, autodeploy, a drift schedule (cron), `protected_steps` (recipe
pipelines), a timeout, and two worker pools: `worker_pool` for tracked, drift and destroy
runs, and `proposed_pool` (default `proposed`) for proposed runs.

```sh
deck pipeline create app --repo https://github.com/acme/app.git --recipe release --protect release/ship
deck stack create network --repo https://github.com/acme/infra.git --path network \
  --policy-local guardrails.dcf --policy-file policy/extra.dcf --approvals 2 \
  --drift-schedule "0 * * * *" --secret-env DAM_SECRET_api_key=API_KEY \
  --secret-file git_token=github-readonly.token
deck stack update network --autodeploy true
deck stack show network
```

[The CLI reference](cli.md#pipelines) lists every setting.

## Runs

A **run** is one plan (and maybe apply) of a pipeline at one commit. For a recipe pipeline
the "plan" is the steps before the gate and the "apply" is the steps after it.

| Type | What it does |
| --- | --- |
| `tracked` | plans the branch, then applies the reviewed plan once approved. Its commit must be on the pipeline's branch and descend from the last applied commit; an admin can trigger a `--rollback` run to apply an older one (audited) |
| `proposed` | plan only (pull requests), on the proposed pool with only `plan_safe` secrets |
| `drift` | plans the last applied commit to find changes made outside deck |
| `destroy` | destroys everything a dam stack manages, after approval |

### States

`queued → preparing → planning → unconfirmed → confirmed → applying → finished`, or
`failed`, `discarded` (rejected) and `canceled`. A plan without changes finishes at once.
`unconfirmed` is where a run waits for approval ([Pipelines, gates and
approvals](pipelines.md#approvals)).

Only one tracked or destroy run per pipeline is past `queued` at a time; proposed and drift
runs run in parallel.

## Triggers

| Trigger | How |
| --- | --- |
| GitHub push | `POST /v1/webhooks/github`, `push` event: a tracked run pinned to the pushed commit for every pipeline on that repository and branch. Tags and branch deletions are ignored, and so is a push of a commit the pipeline already applied or planned. |
| GitHub pull request | `pull_request` opened/synchronize/reopened against a pipeline's branch: a proposed run of the head commit. Pull requests from forks are ignored (their code would run with the pipeline's secrets). |
| Generic webhook | `POST /v1/webhooks/generic/<pipeline>`, signed (below). |
| Manual | `deck runs trigger`, the UI, or `POST /v1/stacks/<name>/runs`. |
| Drift schedule | a pipeline's `drift_schedule` (5-field cron, UTC) queues drift runs of the last applied commit. A drift run that finds changes marks the pipeline drifted and, with `drift_remediate`, queues a tracked run pinned to the branch head the drift run saw. |

GitHub webhooks need `--github-secret-file` (or `DECK_GITHUB_WEBHOOK_SECRET`) and the
generic one `--webhook-secret-file` (or `DECK_WEBHOOK_SECRET`); each is off without its
secret. Signatures are HMAC-SHA256, compared in constant time. GitHub deliveries are
deduplicated on the SHA-256 of the signed body (the `X-GitHub-Delivery` id is not signed),
so a replayed delivery is refused with 409.

### The generic webhook

A generic delivery carries `X-Deck-Timestamp` (unix seconds, within 5 minutes) and
`X-Deck-Signature: sha256=<hex HMAC-SHA256 of "<timestamp>.<pipeline>.<body>">`. The body is
`{"type": "tracked"|"proposed"|"drift", "branch", "commit_sha", "message", "args"}`. A
delivery is accepted once: replays, also with the hex in another case, are refused, and the
pipeline name in the signed text stops a delivery for one pipeline being sent to another.

```sh
ts=$(date +%s); body='{"type":"tracked","message":"from CI"}'
sig=$(printf '%s.%s.%s' "$ts" network "$body" | openssl dgst -sha256 -hmac "$DECK_WEBHOOK_SECRET" -r | cut -d' ' -f1)
curl -X POST "$DECK_SERVER/v1/webhooks/generic/network" -H "X-Deck-Timestamp: $ts" \
  -H "X-Deck-Signature: sha256=$sig" --data "$body"
```

## Workers

`deck worker` polls `POST /v1/worker/poll` for its token's pool and holds one job at a time
under a lease it renews with heartbeats; a worker token can claim and report on runs of its
own pool only. For each job it creates a fresh workspace, fetches the run's branch (and the
pipeline's branch) with full history, and checks the run's commit is on that branch (`git
merge-base --is-ancestor`), so a commit that exists only in a fork network or under another
ref is refused; a tracked run's commit must also descend from the last applied commit unless
it is an admin's rollback run.

It then checks the commit out and runs the recipe's steps (or dam) there with a minimal
environment: `PATH`, `HOME` and `TMPDIR` inside the workspace, the pipeline's variables and
secrets, `DECK_RUN_ID`, `DECK_STACK`, `DECK_RUN_TYPE`, `DECK_OUTPUT` (recipe pipelines) and
`DECK_IN_*` ([Dependencies](pipelines.md#dependencies)), and any names listed in
`--inherit-env`. Secret values are passed only as environment variables (dam reads
`DAM_SECRET_<name>` for `${secret.<name>}`; `DIAL_ADDR`/`DIAL_TOKEN` let dam read secrets
from dial) and are replaced by `[redacted]` in the logs, also when printed base64-, JSON- or
URL-encoded, each output stream redacted on its own and across reads.

```sh
DECK_WORKER_TOKEN=deck_... deck worker --server https://deck.acme.example \
  --work-dir /var/lib/deck-worker --inherit-env SSL_CERT_FILE
```

### Private repositories

Give the pipeline a `git_token` secret (and optionally a `git_username` variable, default
`x-access-token`). Only git sees it, through a `GIT_ASKPASS` helper in the workspace: it is
never in a URL, a command line or a step's environment. Repository URLs with credentials in
them are refused. Mark the token `plan_safe` only if proposed runs may read the repository
with it.

### Containment

A cancel, the pipeline's timeout or SIGTERM kills the job's process tree (and the process
groups it starts) and nothing else. On Linux the worker is a child subreaper and kills every
process a step left running (also ones that escaped with `setsid`) before the next step or
job; with delegated cgroup v2 each job also gets a cgroup of its own (`--no-cgroup` turns
that off). The worker prints which containment it uses at start.

Pipelines sharing a pool share a trust boundary: the server warns at start about pools
whose pipelines span more than one repository ([Security model](../SECURITY.md#worker-isolation)).
A worker that dies stops heartbeating; the server fails its run when the lease expires
(`--lease-secs`, default 60).

### State for dam stacks

Stacks must keep dam state in a backend that outlives the workspace (an absolute
`state { path = ... }` on a shared disk, S3, ...), since every run starts from a clean
checkout.

### Supported dam versions

Workers that run `dam` stacks need dam 0.29.0 through 0.33.7 (optional for recipe-only pipelines); the smoke suite and CI run 0.33.7, pinned in
`mise.toml` and `.github/workflows/test.yml`. deck relies on `dam-plan/v2` plan files,
`dam plan --out --detailed-exitcode`, `dam policy check --plan --json`, `dam apply PLAN` and
`dam project plan|apply|destroy` with `--policy`/`--policy-json`. A newer dam is supported
once the pin is raised and the suite passes against it.

## Roles and tokens

| Role | May |
| --- | --- |
| admin | everything: pipelines, tokens, people's grants, the identity map, the audit log, every run |
| writer | read everything; trigger, approve, reject, cancel and discard runs of the pipelines matching its `--stacks` globs (`app-*,network`; required: `'*'` for every pipeline) |
| reader | read pipelines, runs, plans and logs |
| worker | poll for jobs of its pool and report on them; nothing else |

```sh
deck token create --subject alice --role writer --stacks 'app-*,network' --ttl 7776000 --json
deck token list
deck token revoke tok-0123abcd
```

Tokens are stored as SHA-256 hashes; `deck token revoke` ends their UI sessions too. The
bootstrap admin token (`--admin-token-file` or `DECK_ADMIN_TOKEN`) is installed as token id
`admin`; once revoked, that value stays revoked across restarts.

## The web UI

`/ui` shows pipelines, runs, plans, policy results and logs, and lets people trigger,
approve, reject or cancel runs. Login takes an admin, writer or reader token, or a sign-in
through an OpenID Connect provider ([Sign-in](sign-in.md)), and opens a 12-hour server-side
session; the pages use no JavaScript. Behind a TLS proxy, pass
`--secure-cookies`.

## TLS

`--tls-cert` and `--tls-key` serve HTTPS (Linux builds; on macOS terminate TLS in front of
deck). Workers and clients trust a private CA with `--ca FILE` (or `DECK_CA`). The server
warns at start when it listens beyond loopback without TLS: job responses carry secrets.
