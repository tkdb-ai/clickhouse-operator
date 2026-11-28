# Garage S3 + Caddy TLS proxy for pgBackRest

`setup-garage-s3.sh` stands up an S3-compatible object store (Garage) inside the
`crunchy-postgres` namespace, puts an HTTPS proxy (Caddy) in front of it, and
verifies the result. The goal is to give the `pg1` cluster an S3 backup
repository (`repo2`) alongside its existing PVC repository (`repo1`).

> **Status:** working end to end. `pg1` backs up to Garage as `repo2`. Verified
> on 2026-11-18:
> - full backups complete;
> - WAL archives to both repos;
> - `pgbackrest verify` re-reads backups from S3 with matching checksums;
> - `pgbackrest expire` deletes old backups and WAL from the bucket.
>
> Re-check any time with `./tests/test-postgres.sh backups backup_to_s3`
> (see `tests/README.md`).

To set up Garage and Caddy by hand, without the script and without any Postgres
steps, see [GARAGE-CADDY-SETUP.md](GARAGE-CADDY-SETUP.md).

## How backups flow

```text
  WAL archiving (continuous)

    Primary ── archive-push ──┬──▶ Repo host pg1-repo-host-0 ──▶ repo1  PVC 1Gi
                              │
                              └──▶ Caddy :443 ──▶ Garage :3900 ──▶ repo2  bucket my-bucket
                                   HTTPS,         HTTP
                                   verify off

  Backups (on schedule)

    CronJob ── start ──▶ Repo host ◀── data files ── Primary
                             │
                             ├──▶ repo1                       pg1-repo1-full: daily full
                             │
                             └──▶ Caddy ──▶ Garage ──▶ repo2  pg1-repo2-full: weekly full
                                                              pg1-repo2-diff: daily differential

  S3 keys:  Secret pg1-pgbackrest-s3 (repo2-s3-key, repo2-s3-key-secret),
            added to the pgBackRest config on the primary and the repo host.
  Replica:  streams WAL from the primary; it does not archive.
```

- **WAL goes to both repos.** Every WAL segment is archived to repo1 and to repo2.
- **Backups follow the schedules in `values.yaml`.** repo1 gets a daily full
  backup. repo2 gets a weekly full backup and a differential on the other days.
- **A restore can use either repo.**

## Why two components

- **Garage** serves the S3 API over plain HTTP only. It has no TLS support and
  expects a reverse proxy for HTTPS.
- **pgBackRest only speaks HTTPS to S3.** It cannot be pointed at an `http://`
  endpoint, so something has to terminate TLS in front of Garage.
- **Caddy** does that. The chart generates a self-signed certificate, so
  pgBackRest runs with `repoN-storage-verify-tls: "n"`: traffic is encrypted but
  the certificate is not validated.

If you move to EDB/CloudNativePG, none of this proxy is needed: Barman Cloud
accepts a plain `http://` endpoint, so it can talk to Garage directly.

## Prerequisites

- `kubectl` and `helm` (v4 was used) pointed at the target cluster.
- `python3` (used to build one JSON snippet for the test pods).
- Cluster can pull from `ghcr.io` (charts and images) and Docker Hub
  (`amazon/aws-cli` for the test pods).
- The `crunchy-postgres` namespace exists (override with `NS=...`).

## Usage

Run from the repo root.

```bash
./scripts/setup-garage-s3.sh up        # install/upgrade Garage + Caddy, verify, print the pg1 snippet
./scripts/setup-garage-s3.sh test      # verify only
./scripts/setup-garage-s3.sh secret    # create the pgBackRest S3 secret for pg1
./scripts/setup-garage-s3.sh snippet   # print the pg1 values.yaml block
./scripts/setup-garage-s3.sh down      # uninstall both AND delete Garage's PVC (asks first)

./scripts/setup-garage-s3.sh mirror       # second Garage holding a copy of every bucket (see "Mirror")
./scripts/setup-garage-s3.sh mirror-test  # compare source and mirror
```

Everything is overridable with environment variables, for example
`NS=other BUCKET=backups GARAGE_SIZE=100G ./scripts/setup-garage-s3.sh up`.
Defaults are at the top of the script (namespace, bucket, release names, chart
versions, `PG_CLUSTER`, and `REPO`, the pgBackRest repo number).

## What each step does

### `up`

1. **Garage install.**
   `helm install objstore oci://ghcr.io/quenchworks/charts/garage` with
   `config.defaultBucket=my-bucket` and `persistence.size=50G`. On first boot the
   chart bootstraps a single-node layout, creates an admin key and the bucket,
   grants the key on the bucket, and stores the key in the Secret
   `objstore-garage` (`access-key`, `secret-key`, plus RPC and admin tokens).
   Before installing, the script **refuses to continue if the PVC
   `data-objstore-garage-0` already exists** (see
   [Stale PVC](#stale-pvc-secret-and-garage-disagree)).
   If the release already exists it is left alone.
   It then sets the **layout capacity** to `GARAGE_CAPACITY` (default 45G). The
   chart bootstraps the layout with 1G whatever the PVC size, so without this
   Garage fills up after about 1 GB. The step only applies a new layout when the
   value changes, and can be run on its own with `capacity`.
2. **Caddy install.**
   `helm upgrade --install my-caddy oci://ghcr.io/quenchworks/charts/caddy` with
   generated values:
   - a Caddyfile on `:8080` that proxies to `objstore-garage:3900`, except that
     requests from kubelet (`User-Agent: kube-probe*`) get a direct `200 ok`
     (see [Health probes](#health-probes-and-the-403));
   - `tls.enabled: true`, which makes the chart add an `:8443` site using a
     Helm-generated CA and certificate that proxies to the `:8080` site;
   - `tls.selfSigned.validityDays` (`CADDY_CERT_DAYS`, default 3650 = 10 years), so
     the chart's self-signed certificate does not expire after the chart's default
     of one year;
   - `service.httpsPort: 443`, so the Service exposes HTTPS on 443 and clients do
     not need a port number.
3. **Verify** (same as `test`).
4. **Print** the `pgBackRestConfig` snippet for `pg1`.

### `test` (verify)

Nothing here modifies configuration; it writes and deletes a small test object.

1. The access key ID in the `objstore-garage` Secret appears in
   `garage key list` inside the pod.
2. The secret key in the Secret matches the one Garage is running with. It
   compares SHA-256 hashes, so the value is never printed.
3. The bucket exists.
4. A throwaway `amazon/aws-cli` pod does list / put / get / delete directly
   against `http://objstore-garage:3900`.
5. The same pod does list / put / get over `https://my-caddy-caddy.crunchy-postgres.svc`
   with `--no-verify-ssl`, and removes the test object directly against Garage
   (see [DELETE through Caddy](#delete-through-caddy)).

The test pods read credentials via `secretKeyRef`, so keys never appear in the
pod spec, on the command line or in shell history.

### `secret`

Creates Secret `pg1-pgbackrest-s3` containing an `s3.conf` file:

```ini
[global]
repo2-s3-key=<access key>
repo2-s3-key-secret=<secret key>
```

The key prefix must match the repo number (`REPO`, default `repo2`). It uses
`kubectl apply`, so re-running it updates the secret in place. It must be re-run
whenever Garage's key changes.

### `snippet`

Prints a `pgBackRestConfig` block for the `postgres` chart's `values.yaml`:

- `configuration` references the `pg1-pgbackrest-s3` Secret.
- `global` sets `repo2-s3-uri-style: path` (Garage needs path-style URLs),
  `repo2-storage-verify-tls: "n"` (self-signed cert), a repo path, and retention:
  keep 2 full backups on repo1 (a 1Gi PVC) and 4 on repo2.
- `manual` makes repo2 the target of an annotation-triggered backup.
- `repos` restates `repo1` (the existing PVC repo), with a daily full backup at
  01:00. It adds `repo2` pointing at bucket `my-bucket`, endpoint
  `my-caddy-caddy.crunchy-postgres.svc`, region `garage`. repo2 gets a weekly
  full backup (Sunday 02:00) and a differential backup on the other days. Without
  `schedules`, the operator takes no recurring backups at all.

`helm/postgres/values.yaml` already contains this block for `pg1`.

`pgBackRestConfig` **replaces** the chart's default backup block, which is why
`repo1` has to be written out again. Paste the block into
`helm/postgres/values.yaml`, then apply it yourself:

```bash
helm upgrade pg1 ./helm/postgres -n crunchy-postgres
kubectl -n crunchy-postgres exec pg1-repo-host-0 -c pgbackrest -- pgbackrest info
```

This reconfigures `pg1`'s backups, which is why the script never does it for you.
Expect `repo2` to appear with a stanza status of `ok`.

### `down`

Asks you to type the namespace, then uninstalls both releases and deletes the PVC
`data-objstore-garage-0`. **All objects stored in Garage are lost.**

## Problems this setup works around

### Stale PVC: secret and Garage disagree

Symptom: S3 calls return `403 Forbidden: No such key: GK...`, and the Garage log
says `already bootstrapped, skipping layout/key setup`.

A StatefulSet's PVC survives `helm uninstall`. If you reinstall over it, Garage
finds the old layout and key and skips bootstrap, but the chart has generated a
new random key in the Secret. The Secret now holds a key Garage does not know.

Fix: delete the PVC along with the release (`down`), then `up`. The script checks
for the PVC before installing and verifies the key afterwards, so it fails loudly
instead of leaving you with a mismatch. The same applies if you ever rotate the
Garage release: update `pg1-pgbackrest-s3` (`secret`) afterwards.

### Health probes and the 403

The Caddy chart's probes do `GET /` on port 8080. Once 8080 proxies to Garage,
an unsigned request to the S3 root returns `403`, the probes fail, and the pod
restarts forever. The Caddyfile answers requests from `kube-probe*` directly and
proxies everything else.

### DELETE through Caddy

A single-object `DELETE` through Caddy fails with
`signed header content-length is not present`. The AWS CLI signs a
`Content-Length: 0` header; Caddy (Go) does not forward it for a body-less
DELETE, so Garage rejects the signature. Uploads, downloads and listings are
unaffected. The script's HTTPS test therefore cleans up directly against Garage.
This explanation is my reading of the symptoms and has not been confirmed against
Caddy's code.

**pgBackRest is not affected.** `pgbackrest expire --repo2-retention-full=1` was run
through Caddy. It removed an expired backup and its WAL from the bucket: the object
count dropped from 2600 to 1299, and no files were left under the removed label.
Only the AWS CLI's single-object delete hits the problem.

### Port 3900 on your workstation

Forward this Garage to `localhost:3900`:
`kubectl -n crunchy-postgres port-forward svc/objstore-garage 3900:3900`.
Check that the forward points at `crunchy-postgres/objstore-garage` (in k9s,
`:pf` shows each forward's target). Other Garages run in the `clickhouse` and
`demo1` namespaces, and a forward to one of them produces `No such key` errors
that look like bad credentials.

## AWS CLI from your workstation

The Service is cluster-internal, so forward it first, then tell the CLI the
endpoint. Garage uses region `garage` and path-style addressing:

```ini
# ~/.aws/config  (use a named profile if you also use real AWS)
[default]
output = table
region = garage
endpoint_url = http://localhost:3900
s3 =
    addressing_style = path
```

`~/.aws/credentials` takes the `access-key` / `secret-key` values from the
`objstore-garage` Secret.

## Mirror: a second copy of every backup

`objstore` holds both the Postgres backups (`my-bucket`) and the ClickHouse
backups (`clickhouse-backups`). A second Garage, `objstore-mirror` in the
`clickhouse` namespace, holds a copy of both buckets, refreshed every 15 minutes.

```text
  crunchy-postgres                              clickhouse
  objstore-garage-0  (node minikube-m03)        objstore-mirror-garage-0  (node minikube-m02)
  ├─ my-bucket           Postgres  ──┐          ├─ my-bucket
  └─ clickhouse-backups  ClickHouse ─┤          └─ clickhouse-backups
                                     │                 ▲
                                     └── CronJob objstore-mirror-sync (*/15, rclone sync)
                                         reads with a read-only key, writes with a mirror-only key
```

Clients keep writing to `objstore` only. The mirror is a copy to restore
**from** if `objstore`, its PVC or its node is lost.

**Set up and check** (idempotent):

```bash
./setup-garage-s3.sh mirror        # install, keys, NetworkPolicy, CronJob, sync once, compare
./setup-garage-s3.sh mirror-sync   # sync now and wait
./setup-garage-s3.sh mirror-test   # object count + size per bucket, source vs mirror
./setup-garage-s3.sh mirror-down   # remove the mirror and its PVC (asks; the source isn't touched)
```

**What `mirror` creates:**

| Object | Where | Notes |
|---|---|---|
| Helm release `objstore-mirror` (same Garage chart 0.0.19) | `clickhouse` | 50G PVC on `local-path`, layout capacity 45G; node affinity keeps it **off the node that holds objstore's PVC** |
| Buckets `my-bucket`, `clickhouse-backups` | mirror | same names as the source |
| Key `objstore-mirror-sync-reader` | objstore | **read-only** on the two buckets, so the sync job can't damage the source |
| Key `objstore-mirror-sync-writer` | mirror | read/write on the two buckets |
| Secret `objstore-mirror-sync` | `clickhouse` | both keys (`SRC_*`, `DST_*`) |
| NetworkPolicy `objstore-garage-allow-objstore-mirror-sync` | `crunchy-postgres` | lets only the sync pods reach objstore on 3900 |
| CronJob `objstore-mirror-sync` | `clickhouse` | `rclone sync` per bucket, every 15 min, never two at once |

Settings: `MIRROR_NS`, `MIRROR_RELEASE`, `MIRROR_BUCKETS`, `MIRROR_SCHEDULE`,
`MIRROR_STORAGE_CLASS`, `RCLONE_IMAGE` at the top of the script.

**Verified on 2026-11-20:**

- mirror on `minikube-m02`, source on `minikube-m03`;
- after the first sync, `my-bucket` 5257 objects / 25.2 MB and
  `clickhouse-backups` 19 objects / 190.2 MB on both;
- `rclone check`: 0 differences in either bucket (4 large ClickHouse files were
  compared by size only, because multipart uploads have no plain MD5);
- a ClickHouse restore **from the mirror** of `demo1.trips` (3,000,317 rows) and
  `demo1.taxi_zones` (263 rows) matched the live tables' row counts and row
  checksums.

**Restore from the mirror** by pointing the client at
`http://objstore-mirror-garage.clickhouse.svc:3900` with the writer key from
Secret `objstore-mirror-sync` (`DST_ACCESS_KEY` / `DST_SECRET_KEY`):

- **ClickHouse:** run `clickhouse-backup` in the sidecar with `S3_ENDPOINT` and
  the keys overridden (the ClickHouse pods are in the same namespace, so the
  mirror's own NetworkPolicy already admits them).
- **Postgres:** pgBackRest needs HTTPS, so it can't use the mirror directly.
  Either copy the bucket back into a rebuilt `objstore` (`rclone sync dst:my-bucket
  src:my-bucket` with the keys swapped), or put a Caddy in front of the mirror
  as in GARAGE-CADDY-SETUP step 4.

**Things to know:**

- **`sync` also deletes.** Expired backups are removed from the mirror too, which
  keeps it from growing forever, but an accidental delete on objstore reaches the
  mirror at the next run. You have up to 15 minutes to notice and suspend the job:
  `kubectl -n clickhouse patch cronjob objstore-mirror-sync -p '{"spec":{"suspend":true}}'`.
- **It can catch a backup half-written.** The next run completes it. pgBackRest
  ignores a backup with no manifest, and clickhouse-backup writes `metadata.json`
  last.
- **Same physical machine.** The minikube nodes are containers on one host and
  one disk. The mirror protects against losing a node, a PVC or the objstore
  release, not the host. For that, run the mirror's Garage outside this machine
  and point `RCLONE_CONFIG_DST_ENDPOINT` at it (see
  GARAGE-CADDY-SETUP, "Advanced: replicating across clusters").
- **Check it regularly:** `./setup-garage-s3.sh mirror-test`, and
  `kubectl -n clickhouse get jobs -l app.kubernetes.io/name=objstore-mirror-sync`
  for failed runs.

## Other databases: ClickHouse and MariaDB

The same Garage can hold backups for other databases. Both clients below accept
plain HTTP, so they talk to Garage directly on port 3900 and **Caddy is not
needed**.

| Setting | Value |
|---|---|
| Endpoint | `http://objstore-garage.crunchy-postgres.svc:3900` (full DNS name, because the clients run in other namespaces) |
| Region | `garage` |
| Addressing | path-style |
| Bucket and key | one per application (below) |

### Give each application its own bucket and key

Don't reuse the `objstore-garage` admin key. A separate key limited to one bucket
means a compromised or misconfigured client can't touch the Postgres backups.

For **ClickHouse** the script does this (next section). For **MariaDB**, in the
Garage pod (`kubectl -n crunchy-postgres exec -it objstore-garage-0 -- sh`):

```bash
garage bucket create mariadb-backups
garage key create mariadb-backups-key        # prints the Key ID and Secret key
garage bucket allow --read --write mariadb-backups --key mariadb-backups-key
```

Secrets can't be read across namespaces, so store the key **in the namespace of
the database that uses it** (leading space keeps it out of shell history):

```bash
 kubectl -n <mariadb-namespace> create secret generic garage-s3 \
   --from-literal=access-key-id=GK... --from-literal=secret-access-key=...
```

Garage's NetworkPolicy only admits pods from `crunchy-postgres`, so another
namespace also needs an allow rule; see `setup_clickhouse` in the script for one.

### Altinity ClickHouse (clickhouse-backup sidecar)

`ch1` (namespace `clickhouse`) backs up to this Garage with Altinity's
[clickhouse-backup](https://github.com/Altinity/clickhouse-backup), which the
ClickHouse chart (`deploy/helm/clickhouse-helm-chart`) runs as a sidecar in
every ClickHouse pod, plus a nightly CronJob that triggers it.

```text
CronJob ch1-clickhouse-installation-backup (02:00 daily)
  └─ for each ClickHouse pod: clickhouse-backup create_remote
        ──HTTP──▶ objstore-garage.crunchy-postgres.svc:3900
                  bucket clickhouse-backups
                  └─ clickhouse-backup/<shard>/<replica>/<timestamp>/
```

**Set up** (both steps are idempotent):

```bash
./setup-garage-s3.sh clickhouse      # bucket, key, NetworkPolicy, Secret, then a put/get/delete test
helm upgrade ch1 ../deploy/helm/clickhouse-helm-chart -n clickhouse \
  -f clickhouse-backup-values.yaml   # point the sidecar at this Garage; pods restart one at a time
```

`./setup-garage-s3.sh clickhouse` creates:

| Object | Where | Notes |
|---|---|---|
| Bucket `clickhouse-backups` | Garage | separate from the Postgres `my-bucket` |
| Key `clickhouse-backup` | Garage | read/write on `clickhouse-backups` only (the test checks it can't read `my-bucket`) |
| NetworkPolicy `objstore-garage-allow-clickhouse` | `crunchy-postgres` | lets pods labelled `clickhouse.altinity.com/chi=ch1-clickhouse-installation` in `clickhouse` reach port 3900; other pods stay blocked |
| Secret `ch1-clickhouse-installation-backup-s3` | `clickhouse` | `S3_ACCESS_KEY` / `S3_SECRET_KEY`, read by the sidecar via `backup.s3.existingSecret` |

`./setup-garage-s3.sh clickhouse-test` re-runs the checks: put/get/delete as a
ClickHouse pod, no access to the Postgres bucket, and an unlabelled pod blocked.

**Design choices** (chart values in `clickhouse-backup-values.yaml`):

- **Direct HTTP, no Caddy.** clickhouse-backup doesn't need TLS, and DELETE through
  Caddy fails (see [DELETE through Caddy](#delete-through-caddy)), which would
  break retention.
- **Every replica backs up to its own prefix** (`S3_PATH=clickhouse-backup/{shard}/{replica}/`).
  `ch1`'s `demo1.*` tables are plain MergeTree and exist only on replica 0-0, so
  backing up one replica per shard would miss data on other layouts. Separate
  prefixes also give each replica its own `keepRemote: 7`; with a shared prefix
  the replicas deleted each other's backups.
- **`keepLocal: -1`**: the local copy is deleted after upload. Before this,
  replica 0-0 had 260 local backups on its data disk.
- **`allowEmpty: true`**: a replica with no tables of its own no longer fails.
- **CronJob `backoffLimit: 0`**: a retry re-ran the backup on every replica, so one
  failing replica produced up to 7 extra backups a night.

**Run, list and restore:**

```bash
kubectl -n clickhouse create job --from=cronjob/ch1-clickhouse-installation-backup backup-now   # run now
P="kubectl -n clickhouse exec chi-ch1-clickhouse-installation-main-0-0-0 -c clickhouse-backup --"
$P clickhouse-backup list remote
# restore one table into a scratch database to check a backup without touching the original
$P clickhouse-backup restore_remote --tables='demo1.taxi_zones' \
   --restore-database-mapping=demo1:restore_check <backup-name>
# repeat per table: with a database mapping, 2.7.2 fails on a comma-separated --tables list
# full restore of a replica (drops and recreates its tables)
$P clickhouse-backup restore_remote --rm <backup-name>
```

Each replica lists only its own backups. Run `restore_remote` on the replica
whose prefix holds the backup.

**Two restore pitfalls (found while verifying, both handled now):**

- **`Permission denied` on attach.** clickhouse-backup gives restored files the
  owner of `/var/lib/clickhouse`. The volume root is created as `root`
  (`fsGroup` only sets the group), so restored parts were `root:clickhouse` and
  ClickHouse (uid 101) couldn't open them. Every restore through this sidecar
  had this problem. The sidecar now runs `chown 101:101 /var/lib/clickhouse`
  before starting; on `ch1` it was also applied by hand to both replicas.
- **`... is not created. Restore schema first`** although the tables exist: this
  happens with `--restore-database-mapping` plus more than one table in
  `--tables`. Restore one table per command.

**Tables on an S3 disk.** `ch1` has an `s3_main` policy on its own Garage. No
table uses it today. If one does, clickhouse-backup also has to copy those objects
and needs `S3_OBJECT_DISK_PATH` set; check its `object_disks` notes first.

### MariaDB (mariadb-operator)

[mariadb-operator](https://github.com/mariadb-operator/mariadb-operator) has S3
storage built in. A `Backup` resource runs `mariadb-dump` on a schedule and
uploads the result:

```yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: Backup
metadata:
  name: mariadb-backup
  namespace: <mariadb-namespace>
spec:
  mariaDbRef:
    name: mariadb                     # your MariaDB resource
  schedule:
    cron: "0 3 * * *"
  maxRetention: 168h                  # keep 7 days
  compression: gzip
  storage:
    s3:
      bucket: mariadb-backups
      prefix: mariadb
      endpoint: objstore-garage.crunchy-postgres.svc:3900   # host:port, no http://
      region: garage
      tls:
        enabled: false                # plain HTTP to Garage
      accessKeyIdSecretKeyRef:
        name: garage-s3
        key: access-key-id
      secretAccessKeySecretKeyRef:
        name: garage-s3
        key: secret-access-key
```

- **The endpoint has no scheme.** `tls.enabled` decides between HTTP and HTTPS.
- **Path-style is automatic.** The operator's S3 client uses path-style for any
  endpoint that isn't AWS, so there is no setting for it.
- **Check it:** `kubectl -n <mariadb-namespace> get backups`, the logs of the Job
  it creates, and `s3cmd ls -r s3://mariadb-backups/mariadb/`.

**Restore** with a `Restore` resource that has the same `s3` block, or create a
new MariaDB from a backup with `spec.bootstrapFrom.s3`. Both accept
`targetRecoveryTime` to pick the backup closest to a point in time.

### Status of these instructions

- **ClickHouse: backup and restore verified; nightly job not switched yet.**
  Verified on 2026-11-20:
  - `./setup-garage-s3.sh test` and `clickhouse-test` pass (HTTP, HTTPS via Caddy,
    ClickHouse key limited to its bucket, unlabelled pods blocked).
  - A backup from each replica uploaded to `clickhouse-backups` under
    `clickhouse-backup/0/<replica>/`: 181 MiB from 0-0, 14 KiB from 0-1.
  - `demo1.trips` (3,000,317 rows) and `demo1.taxi_zones` (263 rows) restored from
    it into a scratch database with identical row counts and row checksums.

  That run used the new settings passed to the existing sidecar by hand. The
  nightly CronJob still uses the old settings (ch1's own Garage) because the
  operator (`chop`, 0.27.4) only watches its own namespace and hasn't applied
  `ch1` revisions 6–7. Fix:
  `helm upgrade chop altinity/altinity-clickhouse-operator --version 0.27.4 -n clickhouse-operator --reuse-values --set 'watchNamespaces={clickhouse,demo1,demo2}'`.
- **MariaDB:** mariadb-operator is not installed in this cluster. The `Backup`
  resource follows the operator's documented S3 options; check them against the
  operator version you install.

`./garage-report.py` lists the new buckets and their largest prefixes. It only
parses pgBackRest repos, so it won't count ClickHouse or MariaDB backups.

## Known issues

- **Match pgBackRest versions.** Do not pin `imagePgBackRest` (or the other
  images) in `helm/postgres/values.yaml` unless it matches the operator's
  Postgres image. A 2.51 pin against the 2.59 in Postgres broke WAL archiving
  and stanza creation, for repo1 as well as repo2.
- **Not off-site.** Garage runs in the same cluster, on `local-path` storage on
  one node. It proves the S3 path, but it is not disaster recovery.
- **The proxy is a single point of failure.** If Caddy is down, archiving fails
  and Postgres keeps WAL on disk until it can archive again. Fine for dev; give
  it replicas for anything serious.
- **Self-signed certificate, verification off.** Acceptable inside the cluster.
  The chart generates it (CN `my-caddy-caddy`, issued by `my-caddy-caddy-ca`,
  stored in Secret `my-caddy-caddy-tls`).
  - On a **fresh install** the cert lasts `CADDY_CERT_DAYS`.
  - On an **upgrade** the chart keeps the existing Secret, so an install made
    before this setting existed keeps its one-year cert until the Secret is
    deleted.
  - With verification off, pgBackRest ignores expiry, so expiry only matters if
    verification is turned on.

  For real use, supply a cert via the chart's `tls.existingSecret` or
  `tls.certManager`, and turn `storage-verify-tls` back on.
- **`up` from scratch has not been run end to end** on a clean namespace; the
  `test` mode and the individual steps were run against the live setup.
- **Chart versions are pinned** (Garage 0.0.19, Caddy 0.0.26). Newer versions may
  change value names.
