# Notifications

deck tells people when a run waits for approval, applies, fails, or finds drift. A
**channel** is one destination: an outgoing webhook, a Slack-compatible incoming webhook, or
email over SMTP. An admin sets channels up; each one picks the events and the pipelines it
wants.

```sh
deck notify set ops-hook --kind webhook --url https://hooks.example.com/deck \
  --secret-file hook.secret --events '*'
deck notify set chat --kind slack --url-env SLACK_WEBHOOK_URL --events run.waiting,run.failed --stacks 'prod-*'
deck notify set oncall --kind email --url smtps://deck@mail.example.com --secret-file smtp.password \
  --from deck@example.com --to oncall@example.com,lead@example.com --events run.failed,stack.drifted
deck notify test ops-hook
deck notify deliveries
```

## Events

| Event | When |
| --- | --- |
| `run.waiting` | a run's plan (or a recipe's steps before its gate) finished and it waits for approval |
| `run.applied` | a tracked run applied a change, or a recipe without a gate finished |
| `run.failed` | a run failed (an error, a policy deny, a timeout, a lost worker) |
| `stack.drifted` | a drift check found changes |
| `test` | `deck notify test NAME` |

`--events '*'` takes them all. `--stacks` takes pipeline names and globs, comma-separated
(default `*`).

## Channel kinds

**webhook** POSTs the event as JSON to an `https://` URL (`http://` only to a loopback
address):

```json
{
  "delivery": 1042,
  "event": "run.waiting",
  "pipeline": "prod",
  "run": {
    "id": "run-3f4467683069ad39", "type": "tracked", "state": "unconfirmed",
    "trigger": "push", "triggered_by": "github:alice", "branch": "main",
    "commit_sha": "b2ff969e…", "pr_number": 0, "message": "",
    "summary": "1 to add, 0 to change, 0 to destroy", "error": "",
    "approvals_needed": 1, "url": "https://deck.example.com/ui/runs/run-3f4467683069ad39"
  },
  "at": 1796980148,
  "text": "deck: tracked run run-3f44… of prod waits for 1 approval(s) …"
}
```

with headers `X-Deck-Event`, `X-Deck-Delivery` (the delivery's id, the same on every retry),
`X-Deck-Timestamp` and, when the channel has a secret, `X-Deck-Signature:
sha256=<hex>`: HMAC-SHA256 under the secret of `<timestamp>.<body>`. A receiver should
recompute it over the raw body, compare in constant time, and refuse timestamps more than a
few minutes old.

**slack** POSTs `{"text": "..."}` to a Slack (or Mattermost, Rocket.Chat, Discord's
`/slack` endpoint) incoming-webhook URL. The URL is the credential, so a Slack channel has no
secret. `&`, `<` and `>` in the text are escaped, so a run's error cannot mention a channel
or disguise a link.

**email** sends a plain-text mail through an SMTP server:

| URL | Transport |
| --- | --- |
| `smtps://[user@]host[:465]` | TLS from the first byte |
| `smtp://[user@]host[:587]` | STARTTLS, required: a server that does not offer it gets no mail |
| `smtp+insecure://host[:25]` | no TLS, only to a loopback address (a local relay) |

A user in the URL logs in with AUTH PLAIN, only inside TLS (or on the loopback relay); give
the password with `--secret-file` or `--secret-env`. `--to` takes up to 20 addresses.

`--url-file` and `--url-env` keep a URL that is itself a credential out of the command line
and shell history; `--secret` on the command line is refused for the same reason.

## Links

Set `--public-url` (or `DECK_PUBLIC_URL`) on the server to the address people open deck at,
and every event carries a link to its run.

## Delivery and retries

Events go into an outbox table in the database as the run changes state, and a dispatcher
thread in the server sends them from there, so a restart loses nothing and a slow receiver
never holds up a run. A delivery that
fails (a connection error, a timeout, a 5xx, 408 or 429) is retried after 30 seconds, then
1, 2, 4… minutes, at most an hour apart, eight attempts in all; a 4xx answer is final.
`deck notify deliveries [--run ID]` lists recent deliveries with their state, attempts and
last error, and every attempt is recorded in the audit log (`delivery`, with outcome `ok`,
`retry` or `failed`). Delivered and failed rows are kept for 30 days.

Delivery is at least once: a server that stops in the middle of a request sends it again
after it restarts, and so may another server after a failover. Receivers can use the
delivery id (`"delivery"` in the signed body, also in `X-Deck-Delivery`) to drop
duplicates. A dispatcher holds a delivery for five minutes; it starts no send in the last
minute of that hold, and records a result only while it still holds the delivery, so a late
result never overwrites a newer one.

## TLS and private CAs

Outgoing connections check certificates against the system's roots. `--outbound-ca FILE`
(`DECK_OUTBOUND_CA`) replaces them with a PEM bundle, for an internal CA. Redirects are
never followed, and every request times out after 15 seconds.
