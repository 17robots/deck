# GitHub

deck takes GitHub's `push` and `pull_request` webhooks to trigger runs
([Server and workers](server.md#triggers)). With a token it also reports back:

- a **commit status** on every proposed and tracked run's commit, with context
  `deck/<pipeline>`: `pending` while the run is queued, planning, waiting for approval or
  applying; `success` when the plan (proposed) or the apply (tracked) finished; `failure`
  when it failed; `error` when it was discarded or canceled. The description holds the plan
  summary; a failure says only "failed; see deck for details" unless the server runs with
  `--github-status-details` (statuses are public on a public repository, and an error can
  quote what the run saw). With `--public-url`, the status links to the run. Require the
  status in branch protection to make merging wait for a clean plan.
- a **comment** on the pull request with the proposed run's plan, its policy result and a
  link. deck keeps one comment per pull request and pipeline and edits it on every new push,
  so the conversation does not fill up with plans.

## Setting it up

```sh
deck server --github-secret-file webhook.secret --github-token-file github.token \
  --public-url https://deck.example.com ...
```

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--github-token-file F` | `DECK_GITHUB_TOKEN_FILE` | a file holding the token, read before every request |
| | `DECK_GITHUB_TOKEN` | the token itself, when there is no file |
| `--github-api URL` | `DECK_GITHUB_API` | the API's base URL (default `https://api.github.com`; GitHub Enterprise Server: `https://HOST/api/v3`) |
| `--github-status-details` | `DECK_GITHUB_STATUS_DETAILS=1` | put a failed run's error in its commit status (off: "failed; see deck for details") |

The token needs, on the repositories deck reports to:

- **Commit statuses: read and write**, for the statuses;
- **Pull requests: read and write** (or Issues), for the comments.

A fine-grained personal access token or a GitHub App installation token both work. An
installation token lasts an hour: let something else (a cron job, a sidecar) write a fresh
one to the token file; deck reads the file before every request, so it never holds a stale
copy. deck does not sign App JWTs itself.

## Which pipelines report

A pipeline reports to the repository of its URL when that is on `github.com`
(`https://github.com/OWNER/NAME`, `git@github.com:OWNER/NAME`). Set `--github-repo
OWNER/NAME` for one hosted elsewhere (GitHub Enterprise, a mirror), and `--github-comments
false` to keep statuses but leave pull requests without comments:

```sh
deck pipeline update app --github-repo acme/app --github-comments false
```

Drift runs report nothing (they check what is already applied).

## Delivery

Statuses and comments go through the same outbox as [notifications](notifications.md): sent
by the server's dispatcher, retried with backoff, listed by `deck notify deliveries` (kind
`github_status` or `github_comment`) and audited. A status that has not been sent yet is
superseded by the run's next one, so a retried request never puts an older state back.
Rate limits (403, 429) and 5xx answers are retried; other 4xx answers (a token without
access, a repository that does not exist) are final.
