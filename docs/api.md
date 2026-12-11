# HTTP API

The CLI and the web UI are clients of this API. Every call except health and the webhooks
takes `Authorization: Bearer <token>`; bodies and answers are JSON, and errors are
`{"error": "..."}` with a 4xx or 5xx status.

## Routes

| Method and path | Role |
| --- | --- |
| `GET /v1/health` | none |
| `GET /v1/whoami` | any |
| `GET /v1/stacks`, `GET /v1/stacks/:name` | reader |
| `POST /v1/stacks`, `POST /v1/stacks/:name`, `POST /v1/stacks/:name/delete` | admin |
| `POST /v1/stacks/:name/runs` | writer |
| `/v1/pipelines...`: the same routes under the 0.2.0 name | as above |
| `GET /v1/runs?stack=&state=&limit=`, `GET /v1/runs/:id`, `GET /v1/runs/:id/logs?after=`, `GET /v1/runs/:id/plan` | reader |
| `POST /v1/runs/:id/approve`, `/reject`, `/cancel`, `/discard` | writer |
| `GET /v1/tokens`, `POST /v1/tokens`, `POST /v1/tokens/:id/revoke` | admin |
| `GET /v1/identities` | reader |
| `POST /v1/identities` (`identity`, `subject`), `POST /v1/identities/delete` (`identity`) | admin |
| `GET /v1/users`, `POST /v1/users` (`subject`, `role`, `stacks`), `POST /v1/users/revoke` (`subject`) | admin |
| `GET /v1/audit?limit=`, `GET /v1/audit/verify` | admin |
| `GET /v1/channels`, `POST /v1/channels`, `POST /v1/channels/:name/delete`, `POST /v1/channels/:name/test` | admin |
| `GET /v1/deliveries?run=&limit=` | admin |
| `POST /v1/webhooks/github`, `POST /v1/webhooks/generic/:name` | signature |
| `POST /v1/worker/poll`, `POST /v1/worker/runs/:id/progress`, `/complete` | worker |

A writer may act only on the pipelines its token's `stacks` globs match.

The bearer token is a deck token. With `--oidc-api-tokens` it may also be an ID token that
the OpenID Connect provider issued to deck's client, for a person with a grant; the person's
role applies ([Sign-in](sign-in.md#id-tokens-for-the-api)). The web UI's sign-in routes,
`GET /ui/oidc/start` and `GET /ui/oidc/callback`, are for browsers.

## Pipeline bodies

`POST /v1/stacks` (create, with `name`) and `POST /v1/stacks/:name` (update) take:

| Field | Meaning |
| --- | --- |
| `repo`, `branch`, `path` | where the pipeline's code is |
| `stack_file`, `project_file` or `recipe` | what runs there |
| `protected_steps` | recipe pipelines: `["*"]`, `"recipe"` or `"recipe/step"` entries |
| `github_repo`, `github_comments` | where GitHub statuses and comments go ([GitHub](github.md)) |
| `after` | pipelines this one runs after (no cycles; [Dependencies](pipelines.md#dependencies)) |
| `policy_file`, `policy` | the repository's policy file and the policy kept in deck |
| `autodeploy`, `required_approvals`, `allow_self_approval`, `allow_unmapped_authors` | approvals |
| `drift_schedule`, `drift_remediate` | drift runs |
| `worker_pool`, `proposed_pool`, `timeout_secs` | where and how long runs run |
| `env {}`, `secrets {}`, `unset []` | variables, secrets, and names to remove |

A secret is a string, or `{"value": "...", "plan_safe": true}` for one proposed runs get
too. Secret values are sealed with the server's master key (ChaCha20-Poly1305) and never
returned.

```sh
curl -H "Authorization: Bearer $DECK_TOKEN" -X POST "$DECK_SERVER/v1/stacks" --data '{
  "name": "app", "repo": "https://github.com/acme/app.git", "recipe": "release",
  "protected_steps": ["*"], "required_approvals": 2,
  "secrets": {"DEPLOY_KEY": "...", "git_token": {"value": "...", "plan_safe": true}}
}'
```

## Run triggers

`POST /v1/stacks/:name/runs` takes `type` (`tracked`, `proposed`, `drift` or `destroy`),
`branch`, `commit_sha`, `message`, `args []` (recipe pipelines; at most 64 strings of 4 KiB)
and, for admins only, `rollback`. It answers the new run.

```sh
curl -H "Authorization: Bearer $DECK_TOKEN" -X POST "$DECK_SERVER/v1/stacks/app/runs" \
  --data '{"type": "tracked", "args": ["prod"], "message": "release 1.4"}'
```

## Notification channels

`POST /v1/channels` creates or replaces a channel: `name`, `kind` (`webhook`, `slack` or
`email`), `url`, `secret` (a webhook's signing key, or the SMTP password), `events []`,
`stacks` (globs, default `*`) and, for email, `from` and `to []`. `GET /v1/channels` shows
each channel's target as scheme, host and port only; the URL and secret are sealed and never
returned. `GET /v1/deliveries` lists the outbox: `id`, `kind`, `channel`, `event`,
`pipeline`, `run_id`, `state` (`pending`, `delivered` or `failed`), `attempts`,
`last_error`. [Notifications](notifications.md) has the event body and its signature.

## Webhooks

`POST /v1/webhooks/github` takes GitHub's `push` and `pull_request` events signed with
`X-Hub-Signature-256`; `POST /v1/webhooks/generic/:name` takes a body signed with
`X-Deck-Timestamp` and `X-Deck-Signature`. [Server and workers](server.md#triggers) has the
details and a signing example.

## The worker protocol

Workers long-poll `POST /v1/worker/poll`, which answers a job of the token's pool (or 204
after `--poll-wait-secs`), with a lease the worker renews through
`POST /v1/worker/runs/:id/progress` (log output and state) and ends with
`POST /v1/worker/runs/:id/complete` (outcome, plan or artifact bundle, policy report and the
commit range). A worker token can claim and report on runs of its own pool only, and only
while it holds the run's lease.
