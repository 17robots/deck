# Security model

deck runs infrastructure changes with real credentials, so the questions are who can make a
change happen, what exactly gets applied, and where secrets can leak. This is what milestone 1
does about each; please report a vulnerability privately to the maintainers rather than in a
public issue.

## Who can make a change happen

- Every API call needs a Bearer token. Tokens are 160 random bits (`deck_` + 40 hex), stored
  only as SHA-256 hashes, optionally expiring, and revocable; a revocation ends the token's UI
  sessions. The bootstrap admin token stays revoked across restarts once revoked.
- Roles: admin; writer, limited to stacks matching its globs; reader; worker. A worker token
  can only poll its pool and report on the runs it holds; it cannot read the API.
- An apply needs `required_approvals` approvals from distinct subjects with the right role,
  or autodeploy with a plan that passed policy without warnings. Destroy always needs approval.
  A rejection discards the run.
- Webhooks: GitHub deliveries must carry a valid `X-Hub-Signature-256`; generic webhooks a
  signature over the timestamp and body, within five minutes, never reused. Each is off until
  its secret is set. Pull requests from forks are never planned, because planning runs the
  repository's code (dam stacks, providers) with the stack's secrets. A generic webhook cannot
  trigger a destroy.
- Every trigger, decision, apply, stack or token change, UI login and rejected webhook goes to
  a hash-chained audit log (`deck audit --verify`, also offline from the database file).

## What exactly gets applied

- A run is pinned to one commit: the webhook's commit, or the branch head the worker fetched
  (recorded before planning). The apply fetches that commit again and checks HEAD.
- The plan file is stored with the run and its SHA-256 shown to reviewers; the worker checks
  the hash before `dam apply plan.json`, and dam refuses a plan whose live state changed.
- A change to the stack's settings after planning (new secrets, policy file, target...) fails
  the run at approval or claim; a new run must be planned.
- Only one tracked or destroy run per stack is active past `queued` at a time.

## Secrets

- Stack secrets are sealed with ChaCha20-Poly1305 under a key derived from the master key
  (`DECK_MASTER_KEY`, or `master.key` created 0600 in the data directory), bound to the stack
  and variable name. The API and UI show only their names.
- A worker receives a job's secrets in the job response, over the same connection as its
  token: serve the API over TLS (`--tls-cert`/`--tls-key`, Linux builds) or behind a TLS proxy
  anywhere beyond loopback. The server warns at startup when it listens elsewhere without TLS.
- The worker passes secrets to dam only as environment variables of the dam process (never in
  files deck writes or on command lines), and replaces their values with `[redacted]` in logs,
  error messages and policy reports. Short values (under 3 bytes) are not redacted. dam itself
  shows secret-derived values as `<sensitive>`.
- A job's environment is minimal: the worker's own environment is not passed on except names
  listed in `--inherit-env`.

## Web UI

- Login takes an API token and opens a server-side session: the cookie is random, stored
  hashed, HttpOnly, `SameSite=Strict`, `Path=/ui`, and `Secure` under TLS or
  `--secure-cookies` (set it behind a TLS proxy). Sessions last 12 hours.
- Every form POST carries the session's CSRF token (compared in constant time); the login form
  uses a double-submit token. The API ignores the session cookie entirely.
- Pages use no JavaScript and send `Content-Security-Policy: default-src 'none'; style-src
  'self'; form-action 'self'; frame-ancestors 'none'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer` and `Cache-Control: no-store`. All page text is HTML-escaped.

## Worker isolation

- Each job runs in a fresh workspace (mode 0700) removed afterwards, with `HOME` and `TMPDIR`
  inside it. Git runs non-interactively with only https, http, ssh, git and file transports.
- Cancel, timeout and worker shutdown kill the job's process group and every group its
  processes lead (dam runs some commands in groups of their own); nothing outside the job.
- Workspace isolation is a directory, not a sandbox: a stack's code runs as the worker's
  user. Run workers as a dedicated user, one worker per trust boundary, in pools per
  environment (`--pool` on the worker token, `worker_pool` on the stack).

## Known limits (milestone 1)

- No OIDC login yet; UI users log in with API tokens.
- SQLite on one server; no high availability.
- Approval rules are per stack, not per path or resource.
