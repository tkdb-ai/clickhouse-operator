# Setting up NATS with ClickHouse on Kubernetes

## TL;DR

### Do this

Run these from any shell with `kubectl` and `helm` pointed at the cluster.
Namespace `clickhouse`, ClickHouse cluster `main`.

**1. Install NATS with JetStream** (fresh install; for an existing release see [Step 2](#step-2-enable-jetstream-optional-recommended)):

```bash
helm repo add nats https://nats-io.github.io/k8s/helm/charts/ && helm repo update
helm install my-nats nats/nats --version 2.15.3 -n clickhouse \
  --set config.jetstream.enabled=true \
  --set config.jetstream.fileStore.pvc.size=5Gi \
  --set config.jetstream.fileStore.pvc.storageClassName=local-path
kubectl -n clickhouse rollout status sts/my-nats
```

**2. Create a stream and consumer** (keeps 7 days of messages):

```bash
kubectl -n clickhouse exec deploy/my-nats-box -- nats stream add EVENTS --subjects 'events.>' \
  --storage file --retention limits --max-age 7d --discard old --replicas 1 --defaults
kubectl -n clickhouse exec deploy/my-nats-box -- nats consumer add EVENTS clickhouse \
  --pull --deliver all --ack explicit --defaults
```

**3. Create the ClickHouse tables** (open a client with
`kubectl -n clickhouse exec -it chi-ch1-clickhouse-installation-main-0-0-0 -c clickhouse -- clickhouse-client --password password`):

```sql
CREATE DATABASE IF NOT EXISTS nats_demo ON CLUSTER main;

-- where the data lives (replicated)
CREATE TABLE nats_demo.events ON CLUSTER main
(ts DateTime64(3), event_type LowCardinality(String), user_id UInt64, payload String)
ENGINE = ReplicatedMergeTree PARTITION BY toYYYYMM(ts) ORDER BY (event_type, ts);

-- the subscription (queue group => each message goes to ONE replica, no duplicates)
CREATE TABLE nats_demo.events_queue ON CLUSTER main
(ts DateTime64(3), event_type String, user_id UInt64, payload String)
ENGINE = NATS
SETTINGS nats_url = 'my-nats.clickhouse.svc:4222', nats_subjects = 'events.>',
         nats_queue_group = 'clickhouse', nats_format = 'JSONEachRow',
         nats_skip_broken_messages = 100;

-- the pipe: starts consumption
CREATE MATERIALIZED VIEW nats_demo.events_mv ON CLUSTER main TO nats_demo.events AS
SELECT ts, event_type, user_id, payload FROM nats_demo.events_queue;
```

**4. Send a message and read it back:**

```bash
kubectl -n clickhouse exec deploy/my-nats-box -- nats pub events.click \
  '{"ts":"2026-11-19 20:00:00.000","event_type":"click","user_id":42,"payload":"hi"}'
kubectl -n clickhouse exec chi-ch1-clickhouse-installation-main-0-1-0 -c clickhouse -- \
  clickhouse-client --password password -q "SELECT * FROM nats_demo.events ORDER BY ts DESC LIMIT 5"
```

The flow is:

```
publisher ─► NATS (events.*) ─► events_queue (ENGINE=NATS) ─► events_mv ─► events (ReplicatedMergeTree)
```

### Things that will catch you out

1. **Use a queue group** (`nats_queue_group`) when the cluster has more than one
   replica. Otherwise every replica inserts every message, and you get duplicates.
2. **Core NATS is at-most-once.** Messages published while ClickHouse is down
   never arrive. To keep them, ClickHouse must read through **JetStream**
   (`nats_stream` / `nats_consumer_name`), and **ClickHouse 25.8 doesn't have
   those settings.** The stream from step 2 still keeps the history.
3. **Turning JetStream on for an existing NATS release** means deleting and
   recreating its StatefulSet, because volumes can't be added to it in place.

### Or use the script

`nats.sh` in this directory does all of the above and more:

```bash
./nats.sh setup       # steps 1-2: install/upgrade NATS (JetStream on) + stream/consumer
./nats.sh configure   # step 3: create the ClickHouse tables on every replica
./nats.sh test 100    # step 4: publish 100 messages, check each replica gets exactly 100 rows
./nats.sh monitor     # live dashboard (status = one snapshot)
./nats.sh teardown    # drop the consumer tables (--all removes everything)
```

### NATS cheat sheet

Run from the nats-box pod: `kubectl -n clickhouse exec -it deploy/my-nats-box -- sh`
(or prefix each command with `kubectl -n clickhouse exec deploy/my-nats-box --`).

| Task | Command |
|---|---|
| **Publish / subscribe** | |
| Publish a message | `nats pub events.click '{"user_id":1}'` |
| Publish 100 numbered messages | `nats pub events.test 'msg {{Count}}' --count 100` |
| Subscribe (prints as they arrive) | `nats sub 'events.>'` |
| Subscribe in a queue group | `nats sub 'events.>' --queue mygroup` |
| Request/reply | `nats req svc.ping 'hi'` / `nats reply svc.ping 'pong'` |
| **Server** | |
| Ping the server / measure round trip | `nats rtt` |
| Server info | `nats server info` (needs system account) or `curl -s http://my-nats-headless:8222/varz \| jq` |
| Connected clients + their subscriptions | `curl -s 'http://my-nats-headless:8222/connz?subs=1' \| jq` |
| All subscriptions | `curl -s 'http://my-nats-headless:8222/subsz?subs=1' \| jq` |
| Health check | `curl -s http://my-nats-headless:8222/healthz` |
| **JetStream** | |
| Account usage / is JetStream on? | `nats account info` |
| List streams | `nats stream ls` |
| Stream details (msgs, bytes, seq range) | `nats stream info EVENTS` |
| Read messages stored in a stream | `nats stream view EVENTS` |
| Get one message by sequence | `nats stream get EVENTS 42` |
| Delete all messages in a stream | `nats stream purge EVENTS -f` |
| Delete a stream | `nats stream rm EVENTS -f` |
| List consumers | `nats consumer ls EVENTS` |
| Consumer details (pending, ack pending) | `nats consumer info EVENTS clickhouse` |
| Pull the next messages from a consumer | `nats consumer next EVENTS clickhouse --count 5` |
| Delete a consumer | `nats consumer rm EVENTS clickhouse -f` |
| **Benchmark** | |
| Core NATS pub/sub throughput | `nats bench pub bench.test --msgs 100000 --clients 2` |
| **Subjects** | |
| `events.click` | one exact subject |
| `events.*` | one token: matches `events.click`, not `events.a.b` |
| `events.>` | one or more tokens: matches `events.click` and `events.a.b` |

---

## Contents

- [TL;DR](#tldr)
- [Prerequisites](#prerequisites)
- [Step 1: Install NATS](#step-1-install-nats)
- [Step 2: Enable JetStream (optional, recommended)](#step-2-enable-jetstream-optional-recommended)
- [Step 3: Create the JetStream stream and consumer](#step-3-create-the-jetstream-stream-and-consumer)
- [Step 4: Check that ClickHouse can reach NATS](#step-4-check-that-clickhouse-can-reach-nats)
- [Step 5: Create the target table](#step-5-create-the-target-table)
- [Step 6: Create the NATS consumer table](#step-6-create-the-nats-consumer-table)
- [Step 7: Create the materialized view](#step-7-create-the-materialized-view)
- [Step 8: Test end to end](#step-8-test-end-to-end)
- [Step 9: Monitor](#step-9-monitor)
- [Changing the setup later](#changing-the-setup-later)
- [Troubleshooting](#troubleshooting)
- [Reference: values used in this cluster](#reference-values-used-in-this-cluster)

---

## Prerequisites

- `kubectl` and `helm` pointed at the cluster.
- A running ClickHouse installation managed by the operator. Here that's
  `chi/ch1-clickhouse-installation` in namespace `clickhouse`, with cluster
  `main` (1 shard, 2 replicas) and ClickHouse Keeper for replication.
- A StorageClass for the JetStream volume. This cluster has two marked as
  default, so name one explicitly (`local-path`).

Convenience variables used below:

```bash
NS=clickhouse
CH_POD=chi-ch1-clickhouse-installation-main-0-0-0
ch()   { kubectl -n $NS exec -i $CH_POD -c clickhouse -- clickhouse-client --user default --password password "$@"; }
nbox() { kubectl -n $NS exec -i deploy/my-nats-box -- "$@"; }
```

---

## Step 1: Install NATS

```bash
helm repo add nats https://nats-io.github.io/k8s/helm/charts/
helm repo update
helm install my-nats nats/nats --version 2.15.3 -n $NS
```

This creates:

| Object | Purpose |
|---|---|
| `sts/my-nats` | NATS server |
| `svc/my-nats` (4222) | client address: `my-nats.clickhouse.svc:4222` |
| `svc/my-nats-headless` (4222, 8222) | 8222 is the HTTP monitoring endpoint |
| `deploy/my-nats-box` | pod with the `nats` CLI, `curl` and `jq`, used for every NATS command below |

Check it:

```bash
kubectl -n $NS get pods -l app.kubernetes.io/instance=my-nats
nbox sh -c 'nats sub test.hello --count=1 & sleep 1; nats pub test.hello hi; wait'
```

## Step 2: Enable JetStream (optional, recommended)

JetStream stores messages on disk so they can be replayed. It needs a
persistent volume, and **a StatefulSet's volumes can't be changed in place**,
so delete the StatefulSet first. NATS is down for a few seconds. Messages in
plain NATS aren't stored anywhere, so nothing is lost.

```bash
kubectl -n $NS delete sts my-nats
helm upgrade my-nats nats/nats --version 2.15.3 -n $NS \
  --set config.jetstream.enabled=true \
  --set config.jetstream.fileStore.pvc.size=5Gi \
  --set config.jetstream.fileStore.pvc.storageClassName=local-path
kubectl -n $NS rollout status sts/my-nats
nbox nats account info        # look for "JetStream Account Information"
```

> `./nats.sh setup` does this step for you. It detects a StatefulSet with no
> JetStream volume and asks before deleting it.

## Step 3: Create the JetStream stream and consumer

The **stream** captures every message on `events.>`. The **durable pull
consumer** is what ClickHouse will read from once it supports JetStream. All
replicas share it, so each message is delivered to only one of them.

```bash
nbox nats stream add EVENTS --subjects 'events.>' --storage file \
  --retention limits --max-age 7d --discard old --replicas 1 --defaults
nbox nats consumer add EVENTS clickhouse --pull --deliver all --ack explicit --defaults
```

Skip this step if you skipped Step 2.

## Step 4: Check that ClickHouse can reach NATS

```bash
kubectl -n $NS exec $CH_POD -c clickhouse -- \
  bash -c 'exec 3<>/dev/tcp/my-nats.clickhouse.svc/4222 && head -c 80 <&3'
# expect: INFO {"server_id":...
```

Check whether this ClickHouse build has the JetStream settings:

```bash
kubectl -n $NS exec $CH_POD -c clickhouse -- grep -c -a nats_consumer_name /usr/bin/clickhouse
# 0 => core NATS only (true for 25.8);  >0 => JetStream mode available
```

## Step 5: Create the target table

This is where the data lives. `ON CLUSTER main` creates it on every replica,
and ReplicatedMergeTree keeps the replicas in sync.

```sql
CREATE DATABASE IF NOT EXISTS nats_demo ON CLUSTER main;

CREATE TABLE IF NOT EXISTS nats_demo.events ON CLUSTER main
(
    ts         DateTime64(3),
    event_type LowCardinality(String),
    user_id    UInt64,
    payload    String
)
ENGINE = ReplicatedMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (event_type, ts);
```

Run it with `ch -n < sql/storage.sql` (after filling in the `{{...}}`
placeholders), or paste it into `ch -n`.

## Step 6: Create the NATS consumer table

This table stores nothing. It's a subscription. Pick the variant that matches
Step 4.

**A. Core NATS (ClickHouse 25.8):** use a queue group so the replicas split the
messages between them.

```sql
CREATE TABLE nats_demo.events_queue ON CLUSTER main
(
    ts DateTime64(3), event_type String, user_id UInt64, payload String
)
ENGINE = NATS
SETTINGS nats_url                  = 'my-nats.clickhouse.svc:4222',
         nats_subjects             = 'events.>',
         nats_queue_group          = 'clickhouse',
         nats_format               = 'JSONEachRow',
         nats_skip_broken_messages = 100;
```

**B. JetStream (ClickHouse versions that have `nats_stream`):** read from the
durable consumer created in Step 3. Messages wait in the stream until they're
acknowledged.

```sql
CREATE TABLE nats_demo.events_queue ON CLUSTER main
(
    ts DateTime64(3), event_type String, user_id UInt64, payload String
)
ENGINE = NATS
SETTINGS nats_url                  = 'my-nats.clickhouse.svc:4222',
         nats_subjects             = 'events.>',
         nats_stream               = 'EVENTS',
         nats_consumer_name        = 'clickhouse',
         nats_format               = 'JSONEachRow',
         nats_skip_broken_messages = 100;
```

Settings explained:

| Setting | Meaning |
|---|---|
| `nats_url` | NATS server address, in-cluster DNS |
| `nats_subjects` | subjects to subscribe to; `>` matches anything below `events.` |
| `nats_queue_group` | core mode: replicas share the subscription, so each message reaches one replica |
| `nats_stream` / `nats_consumer_name` | JetStream mode: the existing stream and durable consumer to read |
| `nats_format` | message format; `JSONEachRow` means one JSON object per message |
| `nats_skip_broken_messages` | how many messages that fail to parse are skipped per batch before an error |

## Step 7: Create the materialized view

The MV is what starts consumption. Until it exists, the NATS table doesn't read
anything.

```sql
CREATE MATERIALIZED VIEW nats_demo.events_mv ON CLUSTER main
TO nats_demo.events AS
SELECT ts, event_type, user_id, payload FROM nats_demo.events_queue;
```

Check that both replicas have the consumer:

```bash
for p in chi-ch1-clickhouse-installation-main-0-{0,1}-0; do
  kubectl -n $NS exec $p -c clickhouse -- clickhouse-client --password password \
    -q "SELECT hostName(), engine FROM system.tables WHERE database='nats_demo' AND name='events_queue'"
done
```

> Steps 4–7 are `./nats.sh configure`. It picks core or JetStream automatically.

## Step 8: Test end to end

Publish a message:

```bash
nbox nats pub events.click \
  '{"ts":"2026-11-19 20:00:00.000","event_type":"click","user_id":42,"payload":"hi"}'
```

Read it back from **both** replicas. The counts must match, and must equal the
number of messages sent, not twice that:

```bash
for p in chi-ch1-clickhouse-installation-main-0-{0,1}-0; do
  kubectl -n $NS exec $p -c clickhouse -- clickhouse-client --password password \
    -q "SELECT hostName(), count() FROM nats_demo.events"
done
```

Or `./nats.sh test 100`, which publishes 100 messages and checks that each
replica gains exactly 100 rows. Result on this cluster: **+100 / +100, no
duplicates.**

## Step 9: Monitor

```bash
./nats.sh monitor          # refreshes every 5s (INTERVAL=2 ./nats.sh monitor to change)
./nats.sh status           # one snapshot
```

The dashboard shows the NATS server (msgs in/out per second, slow consumers),
each client connection labelled by pod name, the JetStream stream and consumer
backlog, per-replica ClickHouse row counts and rows/s, and recent NATS errors
from the ClickHouse logs.

To check things by hand:

```bash
nbox curl -s http://my-nats-headless:8222/varz | jq '{in_msgs, out_msgs, slow_consumers}'
nbox curl -s 'http://my-nats-headless:8222/connz?subs=1' | jq '.connections[] | {ip, subscriptions_list}'
nbox nats stream info EVENTS
nbox nats consumer info EVENTS clickhouse
```

Warning signs: `slow_consumers > 0`, ClickHouse rows/s at 0 while msgs in/s
isn't, the replicas' row counts drifting apart, or NATS errors in
`kubectl logs <ch-pod> -c clickhouse`.

---

## Changing the setup later

**Changing the message schema.** The NATS table and the MV are disposable; the
target table is not.

```sql
DROP VIEW  nats_demo.events_mv    ON CLUSTER main SYNC;
DROP TABLE nats_demo.events_queue ON CLUSTER main SYNC;
ALTER TABLE nats_demo.events ON CLUSTER main ADD COLUMN country LowCardinality(String);
-- recreate events_queue (Step 6) and events_mv (Step 7) with the new column
```

With the script: edit the column lists in `sql/` and `ALTER` the target table,
then run `./nats.sh configure`.

**Switching from core to JetStream after a ClickHouse upgrade.** Run
`./nats.sh configure` again. Note that the consumer was created with
`--deliver all`, so it will replay messages that core mode already ingested. To
start from new messages only:

```bash
nbox nats consumer rm EVENTS clickhouse -f
DELIVER=new ./nats.sh setup && ./nats.sh configure jetstream
```

**Removing it.** `./nats.sh teardown` stops ingestion and keeps the data.
`./nats.sh teardown --all` also drops `nats_demo`, uninstalls NATS and deletes
the JetStream volume.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Each replica has **2× the rows** you published | No queue group (core) or no shared consumer (JetStream). Recreate `events_queue` with `nats_queue_group`. |
| `Unknown setting 'nats_stream': for storage NATS` | This ClickHouse version has no JetStream support. Use the core variant (Step 6A). |
| `helm upgrade` fails: `updates to statefulset spec ... are forbidden` | Enabling JetStream on an existing release. Delete the StatefulSet first (Step 2). |
| JetStream PVC stays `Pending` | No default StorageClass, or more than one. Set `config.jetstream.fileStore.pvc.storageClassName`. |
| Rows stop arriving; NATS shows messages in | Check `kubectl logs <ch-pod> -c clickhouse \| grep -i nats`. Usually bad JSON beyond `nats_skip_broken_messages`, or a type mismatch. |
| Messages from a ClickHouse outage never arrived | Expected in core mode (at-most-once). They're still in the stream (`nats stream view EVENTS`), but only JetStream mode ingests them. |
| JetStream consumer `pending` keeps growing | Expected in core mode: nothing reads the consumer yet. The stream's `max-age 7d` keeps it bounded. |

## Reference: values used in this cluster

| Item | Value |
|---|---|
| Namespace | `clickhouse` |
| NATS release / chart | `my-nats` / `nats/nats` 2.15.3 (NATS server 2.15.3) |
| NATS client URL | `nats://my-nats.clickhouse.svc:4222` |
| NATS monitoring | `http://my-nats-headless.clickhouse.svc:8222` |
| JetStream | on; stream `EVENTS` (`events.>`, file storage, 7d); consumer `clickhouse` (pull, ack explicit) |
| JetStream volume | `my-nats-js-my-nats-0`, 5Gi, `local-path` |
| ClickHouse | `chi/ch1-clickhouse-installation`, cluster `main`, 1 shard × 2 replicas, version 25.8.33.6 |
| Tables | `nats_demo.events` (ReplicatedMergeTree), `nats_demo.events_queue` (NATS, core mode), `nats_demo.events_mv` |

Further reading: [ClickHouse NATS engine](https://clickhouse.com/docs/engines/table-engines/integrations/nats) ·
[ClickHouse NATS integration](https://clickhouse.com/docs/integrations/nats) ·
[NATS Helm chart](https://github.com/nats-io/k8s/tree/main/helm/charts/nats)
