# Operations

Running a deck server: what is in its data directory, how to back it up and restore it, how
the audit log is checked, and how to upgrade.

## The data directory

`deck server --data-dir DIR` (or `DECK_DATA_DIR`, default `deck-data`) holds:

| File | What it is |
| --- | --- |
| `deck.db` | the SQLite database (WAL mode, so also `deck.db-wal` and `deck.db-shm` while it runs): pipelines, sealed secrets, runs, logs, artifacts, tokens, sessions, webhook deliveries and the audit chain |
| `master.key` | 32 random bytes as hex, created with mode 0600 on first start unless `DECK_MASTER_KEY` is set |

The master key seals every pipeline secret (ChaCha20-Poly1305) and keys the audit chain. A
database without its master key has unreadable secrets and an unverifiable audit log; a
master key next to a stolen database gives away every secret. Keep them apart: give the
key to the server through `DECK_MASTER_KEY` from a secrets manager (for example
`dial run -- deck server ...`), or keep `master.key` on other storage than the backups.

## Backup

The database can be copied while the server runs with SQLite's online backup:

```sh
sqlite3 deck-data/deck.db ".backup '/backups/deck-$(date +%F).db'"
```

Copying `deck.db` alone with `cp` while the server runs can miss pages still in the WAL file;
use `.backup`, or stop the server first. Back the master key up once, separately, and check a
backup now and then:

```sh
deck audit --verify --data-dir /restore-test     # a directory holding the copy as deck.db and its master.key
```

## Restore

1. Stop the server.
2. Put the backup in place as `DIR/deck.db` (remove stale `deck.db-wal` and `deck.db-shm`)
   and make the master key available.
3. Start the server. Runs that were in progress when the backup was taken have no worker
   any more: their leases expire and they fail; trigger them again.

If the server runs with `--audit-anchor`, it refuses to start after a restore: the backup's
audit log is older than the anchor's head. That is the anchor doing its job (below). Check
that the restore is the one you meant, then move the anchor file away; the server writes a
new one with the next audit entry.

## The audit log and its anchor

Every pipeline and token change, trigger, approval, rejection, policy deny, apply start and
result, drift finding, rollback, identity map change, UI login and rejected webhook is a row
of a hash chain. Each row's link is HMAC-SHA256 under a key derived from the master key, so
someone who can write the database but has not got the master key cannot rewrite it.

```sh
deck audit --limit 50                                    # recent entries (admin)
deck audit --verify                                      # through the API
deck audit --verify --data-dir deck-data                 # the database file, offline
deck audit --verify --data-dir deck-data --anchor /mnt/anchor/deck.anchor
```

A chain alone cannot show that rows were dropped from its end, or that the whole database
was replaced by an older copy. `deck server --audit-anchor FILE` (or `DECK_AUDIT_ANCHOR`)
mirrors the chain's signed head (last id, row count, head hash, with a MAC) to a file after
every entry. Put it on other storage than the database: another disk, a different host's
mount, an append-only bucket synced from it. At start the server checks the database still
reaches the anchor's head and refuses to start when it does not; `deck audit --verify
--data-dir DIR --anchor FILE` does the same check offline.

## Monitoring

- `GET /v1/health` (no token) answers `{"status":"ok","version":"...","tls":...,"store":"sqlite","leader":true}`.
  With several servers on PostgreSQL ([High availability](ha.md)), exactly one has
  `"leader":true`.
- The server and workers log to standard output: worker claims, run state changes, lease
  expiries and the warnings printed at start (pools spanning repositories, no TLS beyond
  loopback, the worker's containment).
- Runs stuck in `queued` mean no worker of that pool is polling: check `deck runs show ID`
  for the pool, and the workers' tokens and logs.

## Upgrades

```sh
deck self-update --check      # is there a newer release?
deck self-update              # replace this binary (or deck self-update 0.2.1)
```

then restart the server and the workers. The database schema is a list of numbered
migrations; a newer server applies the ones it lacks at start, each in its own transaction.
An older binary refuses a database a newer one migrated ("written by a newer deck?"), so
take a backup before upgrading if you might go back.

- **Order.** Upgrade the server first, then the workers. A run in progress survives a short
  server restart: a worker keeps running its job when a heartbeat fails and retries its
  result for about 20 seconds; the run fails only when the lease (`--lease-secs`, default 60)
  runs out without a heartbeat.
- **Artifact formats.** A release can change the recipe artifact format (0.2.0 writes and
  reads only `deck-artifacts/v2`). Runs waiting for approval that were planned by older
  workers are refused at apply; trigger them again after the upgrade.
- **dam.** Workers need a supported dam ([Server and workers](server.md#supported-dam-versions));
  upgrade dam on the workers when deck raises its pin.
- **Release notes.** [GitHub releases](https://github.com/17robots/deck/releases) list what
  changed, including anything that needs action.

## Running workers on desk

`examples/deck-worker.desk.dcf` runs apply-pool workers as a desk workload, with the worker
token delivered by desk's `secrets {}` block, and
`examples/deck-proposed-worker.desk.dcf` a proposed-pool worker on its own. Run one worker
per trust boundary, as a dedicated user with no lingering systemd user manager or crontab
([Security model](../SECURITY.md#worker-isolation)).
