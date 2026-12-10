# Roadmap

Milestone 1 (this release) is the run service itself: stacks, runs and their state machine,
GitHub and generic webhooks, manual and scheduled drift runs, approvals with policy gates,
exact-plan applies, dial-out workers in separate pools for proposed and applying runs, roles,
the web UI with token login, the keyed audit chain and the CLI. SECURITY.md has the trust
model.

## Milestone 2

- **OIDC login for the UI.** desk's OIDC support is built into its own server and session
  model; deck will take the same approach (authorization code flow with PKCE, ID token
  verification against the issuer's keys, group claims mapped to deck roles per stack) rather
  than share code with it. Until then the UI logs in with API tokens.
- **GitHub pull request comments and check runs.** Post the plan summary and policy result
  on the pull request and report proposed runs as checks, via a GitHub App.
- **Notifications.** Slack and outgoing webhooks for runs waiting on approval, failures,
  policy denies and drift.

## Later

- **Postgres and high availability.** Several servers sharing one Postgres database, with the
  same leases and audit chain, as desk does.
- **Stack dependencies.** Trigger downstream stacks after an upstream apply, using dam
  project outputs.
- **Approval policy by path.** Who may approve which stacks, paths or resource kinds (for
  example: changes under `network/` need the network team), beyond the per-stack writer role.
- **Plan artifacts outside the database.** Large plans in object storage.
- **Exact-plan destroys.** Destroy runs validate in the plan phase and run `dam destroy` after
  approval; they will apply a saved destroy plan once dam can save one.
