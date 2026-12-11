# High availability

One deck server on SQLite is the default, and it is enough for most teams. If you want no
single server to be a point of failure, run two or more servers on one PostgreSQL database.
Put a load balancer in front of them. Each server answers the API, the web UI, webhooks and
workers, and any server can stop without stopping deck.

```sh
deck server --pg-url-file pg.url --pg-ca db-ca.pem --server-name deck-a ...
deck server --pg-url-file pg.url --pg-ca db-ca.pem --server-name deck-b ...
```

`pg.url` holds `postgres://deck:PASSWORD@db.internal:5432/deck`. Every server needs the same
`DECK_MASTER_KEY`, which seals secrets and keys the audit chain. A server whose key differs
from the one the database was set up with refuses to start.

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--pg-url-file F` | `DECK_PG_URL` | a file holding the database URL (`--pg-url URL` also works, but puts the password on the command line) |
| `--pg-ca F` | `DECK_PG_CA` | a PEM bundle of CAs that replaces the system's for the database's certificate |
| `--server-name NAME` | `DECK_SERVER_NAME` | this server's name in logs and in `pg_stat_activity` (default `deck-` and random hex) |

The URL is `postgres://USER:PASSWORD@HOST:PORT/DATABASE`, with `%`-escapes in the user and
password. deck always uses TLS and checks the certificate against the host name (or the
address, for an IPv4 host). This is `sslmode=verify-full`, and it is the only mode deck
takes, except `sslmode=disable` to a loopback address. The first server creates deck's
tables, and later releases migrate them, one server at a time. The user needs to own them.

## How the servers share the work

- **Every change is serialized across the servers.** Each critical section (what one server
  does under its own lock: claiming a run, counting an approval, appending to the audit chain)
  runs in one PostgreSQL transaction that holds the same advisory lock. The servers take
  turns the same way one server's threads do, so a run is claimed once, an approval counts
  once, and there is one audit chain.
- **One server leads.** It holds a PostgreSQL session lock and does the work that must
  happen once: reaping expired worker leases, scheduling drift runs, and sending
  notifications, GitHub statuses and comments. `GET /v1/health` says whether a server leads
  (`"leader":true`).
- **Failover takes seconds.** When the leader stops or dies, PostgreSQL ends its session and
  releases the lock, and another server takes over within a few seconds. If the network
  between a server and the database drops, PostgreSQL ends that session as soon as its TCP
  keepalives fail (within about 30 seconds).
- **A stale leader cannot act.** Taking the lead bumps an epoch in the database, and every
  piece of leader work first checks, inside its own transaction, that the epoch is still its
  own. A server that lost the lead without noticing does no leader work, logs
  `fenced: ... leads now`, and steps down. The leader checks again before every
  notification it sends.
- **A change happens fully or not at all, and deck says which.** A section that does not get
  the lock within 10 seconds (another server stalled while holding it), loses its
  connection, or fails part-way runs none of its changes, and the request answers 503
  ("nothing was changed, try again"). It never runs without the lock, and a 200 always
  means the change committed. A worker's job claim that did not commit was not won.
- **One clock.** Leases, delivery holds and timestamps use the database's clock, carried
  forward by each server's monotonic clock, so a server whose clock is off, or is stepped,
  cannot reap a lease that is still live.
- **A job that never left the server is not a lost worker.** If handing a claimed job to its
  worker fails, the claim is given back and the run is queued again; an approved apply keeps
  its approvals.

A worker can poll any server. Pointing it at the load balancer is the simplest setup.

## Operating it

- **Back up** with `pg_dump`, or the provider's snapshots, plus the master key. To verify
  the audit chain, call `GET /v1/audit/verify` on any server. It reads the chain a few
  thousand rows at a time, so a long chain does not hold up the servers. `deck audit
  --verify --data-dir` reads only SQLite.
- **Upgrade** every server to the same release. Stop the old ones before starting the new
  ones, because the first new server may migrate the schema.
- **Monitor** each server's `GET /v1/health`: `"store":"postgres"`, and exactly one with
  `"leader":true`. A server that cannot reach the database answers 503 and logs that a
  critical section did not get the database lock, at most once a minute. It reconnects by
  itself.
- `--audit-anchor` keeps working per server. Each server mirrors the chain's head as it
  appends.

## Limits

- On macOS, deck's TLS client offers only the X25519 key exchange. PostgreSQL 18 accepts it
  by default. PostgreSQL 17 and older need `ssl_ecdh_curve = 'X25519'`. Linux builds use
  OpenSSL and work with the defaults.
- The servers serialize their changes. That costs a few milliseconds per change, which suits
  deck's load: people and workers, not a data pipeline.

[Security model](../SECURITY.md#several-servers-on-postgresql) has the threat model.
