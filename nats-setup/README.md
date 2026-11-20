# NATS → ClickHouse

Everything needed to run NATS next to the ClickHouse installation and stream
messages into it. One script, `nats.sh`; all NATS commands run inside the
`nats-box` pod and all SQL inside a ClickHouse pod, so locally you only need
`kubectl` and `helm`.

New here? Read **[SETUP-GUIDE.md](SETUP-GUIDE.md)** first: a TL;DR plus a
step-by-step walkthrough of what the script does.

```
nats-setup/
├── SETUP-GUIDE.md             TL;DR + step-by-step setup guide
├── nats.sh                    setup | configure | monitor | status | test | teardown
├── values.yaml                Helm values for nats/nats (JetStream + monitoring on)
└── sql/
    ├── storage.sql            nats_demo.events  (ReplicatedMergeTree, kept on reconfigure)
    ├── consumer-core.sql      NATS engine table + MV, core NATS with a queue group
    └── consumer-jetstream.sql NATS engine table + MV, JetStream durable pull consumer
```

## Quick start

```bash
./nats.sh setup        # helm upgrade --install my-nats, create stream EVENTS + consumer
./nats.sh configure    # create nats_demo.events / events_queue / events_mv ON CLUSTER main
./nats.sh test 100     # publish 100 msgs, verify each replica gets exactly +100 rows
./nats.sh monitor      # live dashboard, refreshes every $INTERVAL seconds (default 5)
```

Publish your own data — one JSON object per message, any subject under `events.`:

```bash
kubectl -n clickhouse exec deploy/my-nats-box -- \
  nats pub events.click '{"ts":"2026-11-19 20:00:00.000","event_type":"click","user_id":42,"payload":"hi"}'
```

## How it fits together

```
publisher ──► NATS subject events.*  ──► JetStream stream EVENTS (7d history, on a PVC)
                    │
                    ├─ core mode:      queue group "clickhouse" ─┐
                    └─ jetstream mode: durable consumer "clickhouse" ┤ each message → ONE replica
                                                                     ▼
                       nats_demo.events_queue (ENGINE = NATS) ─► events_mv ─► nats_demo.events
                                                                       (ReplicatedMergeTree → all replicas)
```

Both modes guarantee each message is inserted once; replication then copies it
to the other replicas. Without the queue group / shared consumer, every replica
would insert every message and you'd get duplicates.

### core vs jetstream

`configure` picks the mode automatically (`MODE=auto`), or force it:
`./nats.sh configure core|jetstream`.

| | core | jetstream |
|---|---|---|
| Needs | any ClickHouse with the NATS engine | ClickHouse with `nats_stream` / `nats_consumer_name` settings |
| ClickHouse down | messages published meanwhile are **lost** to ClickHouse | kept in the stream, ingested on restart |
| Delivery | at-most-once | at-least-once (acked) |

**ClickHouse 25.8 (this cluster) does not have the JetStream settings**, so it
runs in core mode. The stream and consumer are still created by `setup`: the
stream keeps 7 days of history (replayable with `nats stream view EVENTS` or a
`nats consumer`), and after a ClickHouse upgrade a plain `./nats.sh configure`
switches to jetstream mode. Note the consumer starts at the beginning of the
stream (`DELIVER=all`), so on that switch it will re-deliver messages core mode
already ingested — delete and recreate the consumer with `DELIVER=new` first if
you don't want that:

```bash
kubectl -n clickhouse exec deploy/my-nats-box -- nats consumer rm EVENTS clickhouse -f
DELIVER=new ./nats.sh setup && ./nats.sh configure jetstream
```

## Monitor

`./nats.sh monitor` (or `./nats.sh status` for a single snapshot) shows:

- **NATS server** — version, uptime, connections, msgs in/out and rate, slow consumers, memory
  (from the `:8222/varz` monitoring endpoint)
- **Client connections** — each client labeled with its pod name, subscribed subjects, msg counts, pending bytes
- **JetStream** — stream size/sequence range; consumer pending / ack-pending / redelivered
- **ClickHouse ingest** — per replica: consumer mode, row count, rows/s, latest `ts`
- **Errors** — NATS-related errors from the ClickHouse logs in the last two intervals

What to watch for: `slow consumers > 0`, `PENDING` bytes growing on a ClickHouse
connection, rows/s at 0 while msgs in/s is not, the two replicas' row counts
drifting apart, or anything in the errors section.

## Settings

All overridable from the environment, e.g. `NS=demo1 CHI=demo ./nats.sh configure`.

| Variable | Default | |
|---|---|---|
| `NS` | `clickhouse` | namespace for NATS and ClickHouse |
| `NATS_RELEASE` / `NATS_CHART_VERSION` | `my-nats` / `2.15.3` | Helm release / chart version |
| `JETSTREAM` | `true` | enable JetStream in the NATS server |
| `STORAGE_CLASS` / `JS_SIZE` | `local-path` / `5Gi` | JetStream volume (blank class = cluster default) |
| `STREAM` / `CONSUMER` / `MAX_AGE` / `DELIVER` | `EVENTS` / `clickhouse` / `7d` / `all` | JetStream objects |
| `CHI` / `CLUSTER` | `ch1-clickhouse-installation` / `main` | ClickHouse installation / cluster |
| `CH_USER` / `CH_PASSWORD` | `default` / `password` | ClickHouse login |
| `DB` / `SUBJECTS` / `QUEUE_GROUP` | `nats_demo` / `events.>` / `clickhouse` | ingestion target |
| `MODE` | `auto` | `auto`, `core` or `jetstream` |
| `INTERVAL` | `5` | monitor refresh, seconds |

`YES=1` (or `./nats.sh -y <cmd>`) skips confirmation prompts.

## Notes

- **Turning JetStream on for an existing release** needs the NATS StatefulSet
  recreated (volumeClaimTemplates are immutable). `setup` detects this and
  asks before deleting it; NATS is down for a few seconds.
- **Changing the message schema**: edit the column lists in `sql/` and
  `ALTER TABLE nats_demo.events ... ON CLUSTER main`, then re-run `configure`
  (it drops and recreates only `events_queue` / `events_mv`).
- **Teardown**: `./nats.sh teardown` drops the consumer tables (ingestion stops,
  data kept). `./nats.sh teardown --all` also drops the `nats_demo` database,
  uninstalls the Helm release and deletes the JetStream volume.
