# Security model

deck runs infrastructure changes with real credentials, so the questions are who can make a
change happen, what exactly gets applied, which code runs with which secrets, and where
secrets can leak. Please report a vulnerability privately to the maintainers rather than in a
public issue.

## Trust model

| Party | Trusted with | Not trusted with |
| --- | --- | --- |
| deck server | everything: the master key, every secret, the database | |
| Apply-pool workers (`worker_pool`: tracked, drift, destroy runs) | the stack's secrets, applying reviewed plans | deciding what gets applied: the server picks the commit, the plan and its approvals |
| Proposed-pool workers (`proposed_pool`, default `proposed`) | nothing beyond `plan_safe` secrets | any other secret, any other pool's runs, the facts reviewers see |
| People with push access to the repository | proposing changes | approving them; the policy kept in deck; the policy file on the tracked branch, unless they can push to it |
| Webhook senders | nothing: every delivery is signed, checked and accepted once | |

Proposed runs plan pull request code, and planning runs a repository's code (dam stacks,
providers, `local.exec`). Treat proposed-pool workers as running untrusted code: give them
their own machines or users, no network path to production, and only secrets you would hand
to any contributor (`plan_safe`, default none). A proposed-pool worker token can only claim
and report on runs of its own pool.

Apply-pool workers are trusted: they hold the stack's secrets and run the commits that reach
the tracked branch. The server still does not take their word for what a plan does: whether
it changes anything, its summary, the actions reviewers see and the policy counts are read
from the stored `dam-plan/v2` artifact and the policy report itself. What an apply-pool
worker applies is pinned to the reviewed plan by its SHA-256.

## Who can make a change happen

- Every API call needs a Bearer token. Tokens are 160 random bits (`deck_` + 40 hex), stored
  only as SHA-256 hashes, optionally expiring, and revocable; a revocation ends the token's UI
  sessions. The bootstrap admin token stays revoked across restarts once revoked.
- Roles: admin; writer, limited to the stacks it names (a writer token must be created with
  `--stacks`; `'*'` for every stack is explicit); reader; worker, limited to one pool.
- An apply needs `required_approvals` approvals from distinct subjects with the right role,
  or autodeploy with a plan that passed policy without warnings. The run's author (the token
  subject that triggered it, or the GitHub pusher or pull request author, matched to a deck
  subject of the same login) never counts unless the stack sets `allow_self_approval`.
  Destroy always needs approval. A rejection discards the run.
- Webhooks: GitHub deliveries must carry a valid `X-Hub-Signature-256` and are accepted once,
  keyed on the SHA-256 of the signed body (not the unsigned `X-GitHub-Delivery` id). A push
  of a commit the stack already applied or planned is not planned again. Generic webhooks
  sign `"<timestamp>.<stack>.<body>"`, within five minutes, and are accepted once, keyed on the
  signed text (so changing the signature's hex case is still a replay, and a delivery for one
  stack fails the signature check on another). Each is off until its secret is set. Pull
  requests from forks are never planned. A generic webhook cannot trigger a destroy.
- Every trigger, decision, apply, rollback, stack or token change, UI login and rejected
  webhook goes to the audit chain.

## What exactly gets applied

- A run is pinned to one commit: the webhook's commit, or the branch head the worker fetched
  (recorded before planning). The worker fetches the branch with full history (never a bare
  commit id) and refuses a commit that is not on it, so a commit reachable only in a fork
  network, or under another ref, never runs as a tracked run.
- A tracked run's commit must descend from the stack's last applied commit, so a webhook or a
  writer cannot roll the stack back to an older commit. An admin can ask for a rollback run
  (`deck run trigger --rollback --commit SHA`); it is marked in the UI and audited.
- A drift run always plans the last applied commit.
- Policy comes from deck (`policy`, set by an admin) and from `policy_file` read at the head
  of the stack's tracked branch, never from the run's commit.
- The plan file is stored with the run and its SHA-256 shown to reviewers; the worker checks
  the hash before `dam apply plan.json`, and dam refuses a plan whose live state changed.
- A change to the stack's settings after planning (new secrets, policy, target...) fails the
  run at approval or claim; a new run must be planned.
- Only one tracked or destroy run per stack is active past `queued` at a time.

## Secrets

- Stack secrets are sealed with ChaCha20-Poly1305 under a key derived from the master key
  (`DECK_MASTER_KEY`, or `master.key` created 0600 in the data directory), bound to the stack
  and variable name. The API and UI show only their names.
- Proposed runs get only secrets marked `plan_safe`. The `git_token` secret is given to git
  alone, through a `GIT_ASKPASS` helper (mode 0700) in the workspace that reads it from git's
  environment: never in a URL, a command line or dam's environment. Repository URLs with
  credentials are refused, and URLs are shown with any user information redacted.
- A worker receives a job's secrets in the job response, over the same connection as its
  token: serve the API over TLS (`--tls-cert`/`--tls-key`, Linux builds) or behind a TLS proxy
  anywhere beyond loopback. The server warns at startup when it listens elsewhere without TLS.
- The worker passes secrets to dam only as environment variables of the dam process, and
  replaces their values with `[redacted]` in logs, error messages and policy reports. Each
  output stream is redacted separately, holding back (longest pattern - 1) bytes, so a value
  split across reads or heartbeats is still found. Besides the raw value the patterns cover
  base64 (standard and URL alphabets, at every byte alignment, so a value inside a Basic
  credential is found), JSON string escaping and URL encoding. Other transformations (hex,
  hashes, reversing, one character per line) are not caught: redaction protects against
  accidents, not against hostile code, which is what the pools are for. Values under 3 bytes
  are not redacted. dam itself shows secret-derived values as `<sensitive>`.

## The worker token

- Jobs get an environment built from scratch: the worker's own environment is not passed on
  except names listed in `--inherit-env`, and never `DECK_WORKER_*`, `DECK_TOKEN` or
  `DECK_GIT_*` even if listed.
- `--token` on the command line is refused (the process list is readable by everyone). Give
  the token in `DECK_WORKER_TOKEN` or `--token-file`.
- On Linux the worker makes itself non-dumpable (`PR_SET_DUMPABLE`), so a job running as the
  same user cannot read the token from `/proc/<worker>/environ` or its memory.
- A job running as the worker's user can still read any file that user can, the token file
  included. On proposed-pool workers prefer `DECK_WORKER_TOKEN` (as desk's `secrets {}` block
  delivers it) and keep no token file, or run jobs as a separate user: the worker under one
  account that owns the token file (mode 0600), and `--dam`/`--git` pointing at wrappers that
  switch to a job account with no access to it. Simplest of all is one container or VM per
  proposed-pool worker, holding nothing but that worker's token.

## Worker isolation

- Each job runs in a fresh workspace (mode 0700) removed afterwards, with `HOME` and `TMPDIR`
  inside it. Git runs non-interactively with only https, http, ssh, git and file transports,
  without system or user configuration.
- Cancel, timeout and worker shutdown kill the job's process tree and the process groups its
  processes lead (dam runs some commands in groups of their own); nothing outside the job.
  On Linux the tree is read from `/proc` and each process is signalled through a pidfd after
  its start time is checked again, so a pid reused by an unrelated process between the
  snapshot and the kill is never signalled. A group is killed only while its leader is
  verified to be the same process. On macOS the tree comes from `ps` and processes are
  signalled by pid: a pid that exits and is reused within that window could be signalled.
  Run production workers on Linux.
- Workspace isolation is a directory, not a sandbox: a stack's code runs as the worker's
  user. Run workers as a dedicated user, one worker per trust boundary, in pools per
  environment.

## Audit chain

- Each row's hash is HMAC-SHA256, under a key derived from the master key, over the previous
  row's hash and the row's fields. The chain's head (last id, row count, head hash) is kept
  with its own MAC. Editing, reordering, deleting or truncating rows, or recomputing the chain
  without the master key, fails `deck audit --verify` (API) and `--verify --data-dir` (offline).
- `deck server --audit-anchor FILE` mirrors the signed head to a file outside the database;
  put it on other storage. The server refuses to start, and `deck audit --verify --data-dir
  DIR --anchor FILE` fails, when the database no longer reaches that head (a restored older
  copy, dropped rows).
- Someone holding the master key can rewrite everything; keep it apart from database backups.

## Web UI

- Login takes an API token and opens a server-side session: the cookie is random, stored
  hashed, HttpOnly, `SameSite=Strict`, `Path=/ui`, and `Secure` under TLS or
  `--secure-cookies` (set it behind a TLS proxy). Sessions last 12 hours.
- Every form POST carries the session's CSRF token (compared in constant time); the login form
  uses a double-submit token. The API ignores the session cookie entirely.
- Pages use no JavaScript and send `Content-Security-Policy: default-src 'none'; style-src
  'self'; form-action 'self'; frame-ancestors 'none'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer` and `Cache-Control: no-store`. All page text is HTML-escaped.

## Known limits (milestone 1)

- No OIDC login yet; UI users log in with API tokens.
- SQLite on one server; no high availability.
- Approval rules are per stack, not per path or resource.
- Destroy runs have no saved plan to review: they validate in the plan phase and run
  `dam destroy` after approval.
