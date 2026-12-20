# Security model

deck runs recipes and infrastructure changes with real credentials, so the questions are who
can make a change happen, what exactly runs after approval, which code runs with which
secrets, and where secrets can leak. Please report a vulnerability privately to the maintainers rather than in a
public issue.

## Trust model

| Party | Trusted with | Not trusted with |
| --- | --- | --- |
| deck server | everything: the master key, every secret, the database | |
| Apply-pool workers (`worker_pool`: tracked, drift, destroy runs) | the stack's secrets, applying reviewed plans, placing a recipe run's gate by the rule below | deciding what gets applied: the server picks the commit, the plan or artifact and its approvals |
| Proposed-pool workers (`proposed_pool`, default `proposed`) | nothing beyond `plan_safe` secrets | any other secret, any other pool's runs, the facts reviewers see |
| People with push access to the repository | proposing changes; adding approve steps | approving them; removing, moving or weakening an approve step or a protected step; the policy kept in deck; the policy file on the tracked branch, unless they can push to it |
| Webhook senders | nothing: every delivery is signed, checked and accepted once | |
| The PostgreSQL database (with `--pg-url`) | everything the server holds except the master key: sealed secrets, tokens' hashes, runs and the audit chain (whose MACs need the key) | |
| The OpenID Connect provider (when set up) | saying who a person is (`sub`) | what they may do: the identity map and grants in deck decide |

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

## Recipe pipelines: the gate

> **A new pipeline's first run has no trusted baseline.** Until a run of the pipeline has
> been applied (and unless the branch head differs from the run's commit), the gate comes
> from the commit's own recipe alone: a first push without an approve step runs every step
> unapproved. Set `protected_steps` when you create a pipeline (`deck pipeline create ...
> --protect '*'`, or the steps that deploy) so its first run already waits.

A recipe pipeline's run executes the steps before its **gate** at once, and the steps from
the gate on only after approval. The gate cannot be weakened by the commit it guards: a
commit can add gates, never remove or move them, in one commit or over several. The worker
places it before any of the commit's code runs:

1. Start at the commit's own first `approve` step (or after the last step when it has none).
2. Trusted sources are the recipe at the pipeline's last applied commit, and the recipe at
   the head of the tracked branch when that is not the run's commit. A source's gate is its
   first approve step, or the first of its steps the pipeline protects, whichever comes
   first. When any trusted source has a gate, **the run waits for approval**, whatever its
   own recipe says. It may run steps before approval only while they are, one for one, the
   steps that source runs before its gate, compared by canonical text. The first
   difference, or the source's gate, whichever comes first, becomes the gate when it is
   earlier. Deleting the approve step, moving it later, renaming or changing a step before
   it, or inserting a step before it all leave the gate where the trusted recipe had it. A
   recipe that ends before the source's gate (cut short, or emptied) waits for approval
   after its last step, so it cannot become the last applied commit, and so the next run's
   trusted source, without an approval: a gate cannot be dropped over two commits either.
3. The pipeline's `protected_steps` (set by an admin: `"*"`, `"recipe"` or `"recipe/step"`)
   move the gate before the first matching step.
4. The approvals needed are the most any source's approve steps ask for, and at least the
   pipeline's `required_approvals` and one.

**No command of the commit's runs while the gate is placed.** The worker reads the recipe
and resolves its deps and argument defaults without running anything: a `sh` var that a dep
or an argument default uses fails the run ("computed by a shell command, which is not allowed
here"), because computing it would run the commit's code with every secret of the pipeline
in its environment before anyone approved. `sh` vars are computed only when a step that uses
them runs (in its command, script, env, dir, dam paths or artifacts): a step before the gate,
which runs the commit's code anyway, or a step after approval. The worker reads no dotenv
file; the recipes of the trusted sources are resolved the same way.

A step's canonical text holds the step's fields, its recipe's settings, the bound arguments
and the file-level settings (shell, dotenv, vars, env, secrets), so a commit that edits any
of those moves the gate to the first step. A trusted recipe that no longer parses or
flattens fails closed: the gate moves to the first step. A trusted source without an approve
step or a protected step imposes nothing, so a pipeline's first run follows the commit's own
recipe: set `protected_steps` when creating a pipeline whose first run must already wait.

The server does not take the worker's word for everything: it refuses an artifact whose
arguments are not the run's or that ran a protected step before the gate, asks for the larger
of the manifest's and the pipeline's approvals, never finishes a tracked run whose manifest
says it waits (even with no step left after the gate) without them, and applies the same self-approval and
identity-map rules as for dam runs (the commit range is reported the same way).

What the gate does not cover:

- **Steps before the gate run the commit's code with the pipeline's secrets**, as a dam
  plan does. Canonical text covers the step, not the scripts or programs in the repository it
  calls: a commit can change `./build.sh` that a pre-gate step runs. If any of a commit's
  code must not run with the pipeline's secrets before review, put the approve step first or
  protect every step (`protected_steps = ["*"]`): then nothing runs before approval (and
  gate questions are rendered without pipeline secrets and redacted).
- **Multiple approval gates** in one recipe pause sequentially: each gate's approval satisfies
  only that gate, runs the steps up to the next gate, produces a fresh artifact bundle, and
  waits for fresh approvals before continuing.

**Artifacts.** The steps before the gate produce a `deck-artifacts/v2` bundle: a manifest
(the recipe, its arguments, the gate, whether the run waits, each step's canonical-text
SHA-256) and the files the steps listed as `artifacts` plus saved dam plans (8 MiB in all,
relative paths only). The server refuses a bundle in another format, or one whose manifest
does not say whether the run waits. **Artifacts never follow symbolic links**: a link as an
artifact, inside an artifact directory or on the way to one (the recipe's directory
included), or anything but a regular file or directory, fails the run, so a link committed
to the repository cannot make the worker read its environment, its token file or anything
else it can read into a bundle readers can download. Files are opened with `O_NOFOLLOW`
and checked to be the file that was inspected. On restore, no directory on the way may be
a link, and a file already there (a link included) is unlinked and created anew with
`O_EXCL`, never written through. deck.dcf itself and the plan files dam writes are read the
same way. It is
stored with the run under its SHA-256, shown to reviewers. After approval the worker checks
out the same commit, checks the bundle's hash, checks that the recipe still flattens to the
same steps with the same canonical hashes, restores the files and only then runs the steps
after the gate, so what runs is what was approved, with the artifacts that were reviewed.

**Arguments.** Run arguments (API, UI, `--arg`, generic webhook `args`) are at most 64
strings of 4 KiB without NUL bytes, recorded in the audit log, and reach steps as argv
elements, `"$1"`... and environment variables. They are never pasted into `sh` code: a recipe
that uses `{{arg}}` inside `sh` is refused when loaded, unless it sets `interpolate_args`,
which lets anyone who can trigger a run with arguments run commands. dam stacks take no
arguments. Typed arguments (`int`, `bool`, `choice`) are checked by the worker against the
recipe at the run's commit before any step runs; the server's check of a trigger against the
parameters the last tracked run reported is a convenience, not the enforcement. Only tracked
runs' reports, from the apply pool, update what the server shows: a pull request's recipe
does not change the trigger form.

**Pull requests.** Proposed runs run only the steps before the gate (placed by the same
rule, against the tracked branch's head and the last applied commit), in the proposed pool
with `plan_safe` secrets only. A tracked run always checks out a commit on the tracked
branch, so a pull request's recipe is never what a tracked run executes.

**Locally**, `deck run` trusts deck.dcf as `just` trusts a justfile: it is code. Recipe
`secrets` are read from the environment only and redacted from the output.

## Who can make a change happen

- Every API call needs a Bearer token. Tokens are 160 random bits (`deck_` + 40 hex), stored
  only as SHA-256 hashes, optionally expiring, and revocable; a revocation ends the token's UI
  sessions. The bootstrap admin token stays revoked across restarts once revoked.
- Roles: admin; writer, limited to the stacks it names (a writer token must be created with
  `--stacks`; `'*'` for every stack is explicit); reader; worker, limited to one pool.
- An apply needs `required_approvals` approvals from distinct subjects with the right role,
  or autodeploy with a plan that passed policy without warnings. Destroy always needs
  approval. A rejection discards the run.
- Nobody approves their own change (unless the stack sets `allow_self_approval`). For a
  tracked run, whatever triggered it (a push, a generic webhook, a person, drift
  remediation), the apply-pool worker reports every commit between the last applied commit
  and the planned one, with its author and committer email (`git log --no-mailmap`); the
  server adds the GitHub pushers of those commits, recorded from verified push deliveries as
  they arrive. Approval is refused when the approver is any of those identities, or the
  subject that triggered the run. Identities are matched only through an admin-managed map
  (`deck identity map github:<login> <subject>`, `email:<address>`; audited), never by name:
  GitHub login `mallory` is not deck subject `mallory@corp` unless an admin says so. If any
  pusher or author has no mapping, approval fails closed with a message naming it, unless
  the stack sets `allow_unmapped_authors`. A range over 1000 commits also fails closed.
  Because the rule follows the commits, not the run, discarding a run and re-triggering it
  (by hand, by a CI webhook or through drift remediation) does not launder who wrote it.
  Drift remediation is pinned to the branch head the drift run saw. Git authors can be
  forged, but a forged author can only block approval, never clear an approver; commits pushed
  without a webhook delivery have no recorded pusher, so only their authors and committers
  count.
- Webhooks: GitHub deliveries must carry a valid `X-Hub-Signature-256` and are accepted once,
  keyed on the SHA-256 of the signed body (not the unsigned `X-GitHub-Delivery` id). A push
  of a commit the stack already applied or planned is not planned again. Generic webhooks
  sign `"<timestamp>.<stack>.<body>"`, within five minutes, and are accepted once, keyed on the
  signed text (so changing the signature's hex case is still a replay, and a delivery for one
  stack fails the signature check on another). Each is off until its secret is set. Pull
  requests from forks are never planned. A generic webhook cannot trigger a destroy.
- Pipeline dependencies (`after`) are set by admins only, never in a cycle. A downstream run
  is an ordinary tracked run of the head of its own branch, with its own policy, gates and
  approvals (or its own autodeploy, which an admin chose), so whoever can make the upstream
  apply can queue it but not apply it. It keeps the upstream run's author for the
  self-approval rule. An upstream's outputs reach it only as `DECK_IN_<NAME>` variables
  (names checked on the worker and again on the server; DECK_ names cannot be set by a
  pipeline's own variables), never as code; proposed runs neither record nor receive them.
  Outputs are stored in the clear, with the job's secret values replaced by `[redacted]`.
- Every trigger, decision, apply, rollback, stack or token change, UI login and rejected
  webhook goes to the audit chain.

## What exactly gets applied

- A run is pinned to one commit: the webhook's commit, or the branch head the worker fetched
  (recorded before planning). The worker fetches the branch with full history (never a bare
  commit id) and refuses a commit that is not on it, so a commit reachable only in a fork
  network, or under another ref, never runs as a tracked run.
- A tracked run's commit must descend from the stack's last applied commit, so a webhook or a
  writer cannot roll the stack back to an older commit. An admin can ask for a rollback run
  (`deck runs trigger --rollback --commit SHA`); it is marked in the UI and audited.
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
- The worker reads `DECK_WORKER_TOKEN` (and `DECK_TOKEN`) once at start, then overwrites
  those entries in its own environment block, the memory `/proc/self/environ` (on macOS
  `KERN_PROCARGS2`) shows, and checks they are gone before it does anything else; it
  refuses to start if it cannot. Nothing the worker later reads, even through a path a job
  chose, holds the token.
- On Linux the worker makes itself non-dumpable (`PR_SET_DUMPABLE`), so a job running as the
  same user cannot read `/proc/<worker>/environ`, its memory or its descriptors.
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
- Nothing a job starts outlives it. On Linux the worker is a child subreaper
  (`PR_SET_CHILD_SUBREAPER`), so a process a step double-forks into a session of its own
  (`setsid`) is reparented to the worker instead of init; after every step and every job the
  worker kills all its remaining descendants, before it takes the next job. When cgroup v2
  is delegated to the worker's user (as in a systemd user scope or a container with its own
  cgroup namespace), each job also runs in a cgroup of its own (`deck-job-<worker pid>-...`)
  emptied with `cgroup.kill` and removed afterwards; a worker that starts removes the job
  cgroups a killed worker left, killing what is in them. `--no-cgroup` turns cgroups off.
  The limit: a job can still ask a service outside the worker's process tree to run
  something for it (`systemd-run --user`, `at`, cron, a user's D-Bus services). Run workers
  as a user with no such services (no lingering systemd user manager, no crontab access).
  On macOS there is no subreaper: an escaped `setsid` process survives the job.
- Workspace isolation is a directory, not a sandbox: a stack's code runs as the worker's
  user, so it can read whatever that user can, including (while a job runs) other jobs'
  files on the same worker. Everything that shares a worker pool shares one trust
  boundary: a stack whose repository can be pushed to by one team can attack jobs of
  another team's stack in the same pool. Give each set of repositories with different
  writers its own pool. The server prints a warning at start for each pool whose stacks use
  more than one repository. Run workers as a dedicated user, one worker per trust
  boundary, in pools per environment.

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

## Outgoing connections and notifications

- Only admins create, change, list or test notification channels. A channel's URL (a Slack
  webhook URL is itself a credential) and its secret (a webhook signing key or an SMTP
  password) are sealed like stack secrets, bound to the channel's name; the API, the UI, the
  audit log and delivery errors show only the scheme, host and port. The CLI takes them from a
  file or the environment and refuses a secret on the command line.
- Webhook bodies are signed: `X-Deck-Signature` is HMAC-SHA256 under the channel's secret of
  `<X-Deck-Timestamp>.<body>`. Plain `http://` is accepted only to a loopback address
  (`localhost`, a strict 127.x.y.z literal of four decimal octets without leading zeros, or
  `[::1]`; not a name that merely starts with `127.`, nor `127..0.1` or `127.999.0.1`), and
  so is `smtp+insecure://`. The same rule decides where `sslmode=disable` is allowed.
- SMTP uses TLS: `smtps://` from the first byte, or `smtp://` with STARTTLS required (a server
  that does not offer it, or a man in the middle that strips it, gets neither mail nor
  password). Anything the server sent after its STARTTLS reply and before the handshake is
  refused rather than read as coming from inside TLS. AUTH PLAIN is sent only inside TLS, or
  to a loopback relay. Header fields have control characters removed. In the body every line
  ends in CRLF, a CR anywhere else becomes a space (so no bare CR or LF reaches the wire, and
  text such as `\n\r.\r\n` in a run's error cannot end the data early on a lenient relay:
  SMTP smuggling), and lines starting with a dot are doubled.
- Event text is untrusted: a run's error and plan summary come from the code being run. Slack
  text has `&`, `<` and `>` escaped, so it cannot mention `<!channel>` or a user, or show a
  link under a misleading label; webhook bodies are JSON; mail is plain text.
- Certificates are checked against the system's roots, or only against `--outbound-ca`.
  Redirects are never followed (a redirect could move a signed request elsewhere), and every
  connection times out after 15 seconds. Sending happens on the dispatcher thread, outside
  the store's lock, so a slow or hostile receiver delays only notifications.
- deck does not block private addresses: a channel can point at an internal service. Only an
  admin can set one up; deck only POSTs to it (or speaks SMTP), and shows at most a 200-byte
  excerpt of an answer that failed.
- Every delivery attempt is audited (`delivery`: `ok`, `retry` or `failed`).

## GitHub

- The GitHub token (`--github-token-file` or `DECK_GITHUB_TOKEN`) is sent only in the
  `Authorization` header of requests to `--github-api` (https, or http to a loopback
  address), never logged, stored, audited or shown; delivery errors show the API's host
  and a short excerpt of its answer. The token file is read before each request, so a
  revoked or rotated token takes effect without a restart.
- Give the token the least it needs: commit statuses and pull requests (write) on the
  repositories deck reports to. It is not used for webhooks (their own secret) or for
  cloning (each pipeline's `git_token`).
- What deck posts comes from runs, and a proposed run's plan is pull request code's output:
  in comments, plan and error text is HTML-escaped inside a `<pre>` block (no markup, links
  or @-mentions), and status descriptions are one line of at most 140 characters. A failed
  run's status says only "failed; see deck for details" and links to the run: statuses are
  public on a public repository, and an error can quote anything the run saw (a tracked
  run sees the pipeline's secrets). `--github-status-details` puts the error there instead,
  for private repositories. deck
  comments only on pull requests that triggered a run of a pipeline reporting to that
  repository, and only edits comments it posted (their ids are kept per pipeline and pull
  request).

## Several servers on PostgreSQL

- The database holds what SQLite holds. Secrets stay sealed with the master key, which never
  leaves the servers, and the audit chain stays keyed by it. Anyone who can write to the
  database can still delete or reorder rows, and `GET /v1/audit/verify` (or `--audit-anchor`)
  catches that, as with SQLite. Give deck its own database and user.
- The connection always uses TLS with the certificate checked against the host name
  (`sslmode=verify-full`). The only exception is `sslmode=disable`, and only to a loopback
  address; deck refuses `require`, `prefer` and `verify-ca`. `--pg-ca` replaces the
  system's CAs. Linux uses OpenSSL with TLS 1.2 or later; macOS uses deck's TLS 1.3 client.
  The password comes from a file or the environment and is never logged.
- Every server must hold the same master key. The first server records a MAC of a fixed
  text, and a server with another key refuses to start rather than seal secrets or chain
  audit rows the others cannot read.
- Every critical section is one transaction holding one advisory lock, so the servers
  serialize their changes exactly as one server's threads do. The checks that guard
  approvals, the apply slot and leases therefore hold across servers. Each write runs under a
  savepoint, so a refused write does not silently undo the rest of the section.
- A section never runs without the lock. If the lock is not had within `lock_timeout` (10
  seconds), the connection fails, or a read aborts the transaction, every statement of the
  section fails and its end reports that nothing committed. The request then answers 503,
  never success, and a worker's claim that did not commit counts as not won. So a stalled
  server cannot make another append to the audit chain out of turn (forking it), schedule
  a second drift run, or take a sign-in's state twice. `GET /v1/audit/verify` reads the
  chain in short sections and checks the MACs outside the lock, so verifying never holds
  up the servers. Schema changes that lock tables run only when the catalog says they are
  needed. Sessions pin `read committed`.
- Leases, outbox holds and timestamps use the database's clock, carried forward by each
  server's monotonic clock (measured against the database every 30 seconds). A server
  whose wall clock is off, or is stepped by NTP, cannot reap a lease that is still live.
- A worker's claim counts as a lost worker only once its job was handed out (recorded in
  the same section that builds the job). A claim whose job never left the server (that
  section did not commit) is given back at once in a section of its own, or else by the
  reaper when the lease runs out: the run is queued again, and an approved apply keeps its
  approvals. A job that was handed out and then goes silent still fails the run, since the
  worker may have started applying.
- Leader-only work (lease reaping, drift scheduling, the outbox) is fenced. Taking the lead
  bumps an epoch under the same lock, and each leader section checks the epoch in its own
  transaction before acting. A server that lost its session, even one paused or cut off
  without noticing, cannot reap, schedule or claim deliveries after another server took
  over. The dispatcher checks the epoch and its claim again before each delivery, starts
  none late in its five-minute hold (and gives back what it did not send), and records a
  result only under its own claim, so a late result never overwrites a newer one. A
  delivery already under way may still be sent twice, as after a crash: the outbox
  delivers at least once, and each webhook carries its delivery id (in the signed body and
  `X-Deck-Delivery`) so receivers can drop duplicates.
- Sessions set `lock_timeout`, `statement_timeout`, `idle_in_transaction_session_timeout`
  and TCP keepalives, so a server that hangs or disappears does not hold the lock for long.

## Sign-in (OpenID Connect)

- The provider authenticates; deck authorizes. A person gets in only when an admin mapped
  their identity (`oidc:<issuer>#<sub>`: a `sub` is unique only at its issuer) to a deck
  subject and granted that subject a role (admin,
  writer with its pipelines, or reader; never worker). deck reads no groups, roles or
  email addresses from the token to decide access. An email address can be reused, and a
  provider that lets anyone create an account would otherwise let anyone in. The mapping
  and the grant are checked on every request, so revoking either ends the person's
  sessions at once.
- Mappings are keyed by issuer. `oidc:<sub>` given to `deck identity map` takes the
  configured issuer, and a mapping naming another issuer is refused, so changing
  `--oidc-issuer` never lets the new provider's holder of an old `sub` in. Sessions carry
  the full key and end when it no longer matches. Mappings from before keys named their
  issuer move to the configured issuer at startup in one transaction (audited as
  `identity_rescope`, and the ended sessions as `session_end`); a server that cannot do
  that refuses to start.
- The flow is the authorization code flow with PKCE (S256). The `state` (256 random bits),
  the nonce and the PKCE verifier live only in a cookie, sealed with ChaCha20-Poly1305 under
  a key of their own derived from the master key and bound to the issuer and client
  (`deck_oidc`, or `__Host-deck_oidc` under TLS: HttpOnly, SameSite=Lax, ten minutes; the
  expiry is inside the sealed value). The callback's `state` must equal the sealed one
  (constant time), so a callback cannot be carried to another browser, and a forged,
  changed or expired cookie is refused. Starting a sign-in stores nothing on the server,
  so no visitor can use up an allowance others need. Each state is taken once: before the
  code goes to the provider, its hash is recorded until the cookie expires, and a second
  callback with it is refused.
- The ID token comes straight from the token endpoint, which deck reaches with the client
  secret over a checked TLS connection. deck still verifies everything:
  - the signature: RS256 with a key of at least 2048 bits, or ES256 on P-256, by a published
    key whose `kty`, `alg` and `use` agree. `none`, HMAC (no key confusion with an RSA key)
    and `crit` headers are refused.
  - the claims: `iss` exactly, `aud` (and `azp`), `exp`, `iat` and `nbf` with 60 seconds of
    skew, the sign-in's nonce in constant time, and a printable `sub`.
  - the encoding: strict base64url. A header or claims with a key twice is refused,
    because parsers disagree about which copy counts.
- Discovery must name the configured issuer exactly, and its endpoints must be https (or
  http to a loopback address). The keys are cached for five minutes. No lock is held while
  fetching, one fetch runs at a time (others wait for it, at most 20 seconds), and a failed
  fetch is remembered for ten seconds, so a slow or failing provider cannot stall the
  server or be hammered. A token signed with an
  unknown key id refetches them at most once every ten seconds, so forged tokens cannot make
  deck hammer the provider.
- With `--oidc-api-tokens`, the API accepts ID tokens for deck's client as bearer tokens
  until they expire. They are bearer credentials like API tokens. Without the flag, ID
  tokens are not accepted on the API.
- The client secret is read from a file or the environment and sent only in the
  `Authorization` header to the token endpoint. It is never logged, stored or shown.
  Refused sign-ins are audited with the reason. Anyone can send a callback, so refused
  callbacks are audited one by one up to 20 a minute per server; past that they are
  counted and audited as one row per minute, and junk traffic cannot grow the audit log
  without bound.

## Web UI

- Login takes an API token, or a sign-in through OpenID Connect (above), and opens a
  server-side session: the cookie is random, stored hashed, HttpOnly and
  `SameSite=Strict`. Under TLS or `--secure-cookies` (set it behind a TLS proxy) every UI
  cookie is a `__Host-` cookie (`__Host-deck_session`: `Secure`, `Path=/`, no `Domain`), so
  a sibling subdomain or a plain-HTTP page cannot plant or overwrite it; without TLS the
  session cookie is `deck_session` with `Path=/ui`. Sessions last 12 hours.
- Every form POST carries the session's CSRF token (compared in constant time); the login form
  uses a double-submit token. The API ignores the session cookie entirely.
- Pages use no JavaScript and send `Content-Security-Policy: default-src 'none'; style-src
  'self'; form-action 'self'; frame-ancestors 'none'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer` and `Cache-Control: no-store`. All page text is HTML-escaped.

## Known limits

- Group claims from the identity provider are not used; each person is granted a role in
  deck.
- SMTP logs in with AUTH PLAIN only (inside TLS); servers that want other mechanisms need a
  local relay.
- With PostgreSQL, the servers serialize every change. deck's TLS client on macOS offers only
  X25519 (PostgreSQL 17 and older need `ssl_ecdh_curve = 'X25519'`).
- Approval rules are per stack, not per path or resource.
- The apply-pool worker, not the server, reads the repository and places a recipe run's gate;
  the server checks the result against `protected_steps` and the run's arguments.
- Destroy runs have no saved plan to review: they validate in the plan phase and run
  `dam destroy` after approval.

## Release Integrity

- Releases from v0.3.0 on carry `SHA256SUMS.txt.minisig`, a minisign (Ed25519)
  signature of `SHA256SUMS.txt` made in CI with the 17robots release key `13081604649E754A`
  (public key `RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix`). `deck self-update` refuse such a
  release when its signature is missing, does not verify, names another release, or comes
  from a key they do not trust.
- Each archive and `SHA256SUMS.txt` has a GitHub build provenance attestation (Sigstore),
  made by kit's reusable release workflow:
  `gh attestation verify FILE -R 17robots/deck --signer-workflow 17robots/kit/.github/workflows/release.yml`.
- `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` disables the signature check; use it only in an
  emergency and only for a release you have verified another way.
- Report a suspected compromise of the release key like any vulnerability; the key is then
  rotated as kit's README ("Release signing") describes.
