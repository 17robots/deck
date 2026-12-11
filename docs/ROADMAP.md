# Roadmap

Milestone 1 (0.1.0) is the run service itself: stacks, runs and their state machine,
GitHub and generic webhooks, manual and scheduled drift runs, approvals with policy gates,
exact-plan applies, dial-out workers in separate pools for proposed and applying runs, roles,
the web UI with token login, the keyed audit chain and the CLI. SECURITY.md has the trust
model.

0.2.0 makes deck a general runner: `deck run` runs recipes from `deck.dcf` on a laptop like
`just`, and a pipeline runs a recipe on the server with approve steps a commit cannot remove,
artifacts bound to the approval, and dam stacks as the built-in kind. The 17robots
repositories keep using just until a pilot conversion.

## Milestone 2

- **Sign-in through OpenID Connect** (done). The authorization code flow with PKCE, ID
  tokens verified against the provider's keys (RS256, ES256), and people let in by an
  `oidc:<sub>` identity mapping plus a role an admin grants (`deck user grant`). ID tokens
  also work on the API when the server allows it. Group claims mapped to roles are next.
- **GitHub statuses and pull request comments** (done). Commit statuses for proposed and
  tracked runs, and one comment per pull request with the plan, kept up to date; a token
  file that something else can refresh. Check runs (which need a GitHub App) are next.
- **Notifications** (done). Signed webhooks, Slack-compatible webhooks and email over SMTP
  for runs waiting on approval, applied, failed and drift, retried from an outbox and audited.
- **Postgres and high availability** (done). Several servers on one PostgreSQL database over
  checked TLS: every change serialized by one advisory lock, one leader (with a fencing epoch)
  for leases, drift and the outbox, failover in seconds.
- **Dependencies between pipelines** (done). `after` queues a tracked run of a pipeline when
  an upstream applies a change, with the upstream recipe's `DECK_OUTPUT` values as inputs.
  dam stack outputs as inputs are next (the worker would read them from the stack's state).

## Recipes, next

- **A pilot conversion** of one 17robots repository from just to deck.dcf.
- **Several gates per server run**, each with its own approvals and artifacts.
- **Per-OS recipes and conditions** (`[linux]`/`[macos]`-like selectors), parallel deps.
- **Recipe arguments in the UI** trigger form, with each recipe's parameters.

## Later
- **Approval policy by path.** Who may approve which stacks, paths or resource kinds (for
  example: changes under `network/` need the network team), beyond the per-stack writer role.
- **Plan artifacts outside the database.** Large plans in object storage.
- **Exact-plan destroys.** Destroy runs validate in the plan phase and run `dam destroy` after
  approval; they will apply a saved destroy plan once dam can save one.
