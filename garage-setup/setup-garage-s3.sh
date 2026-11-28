#!/usr/bin/env bash
# Sets up Garage (S3-compatible object store) plus a Caddy TLS proxy in front of
# it, so pgBackRest (HTTPS-only) can use it as an S3 repo. Safe to re-run.
#
#   ./scripts/setup-garage-s3.sh up        install/upgrade Garage + Caddy, then verify
#   ./scripts/setup-garage-s3.sh test      verify only (keys, bucket, S3 over HTTP + HTTPS)
#   ./scripts/setup-garage-s3.sh ls [pfx]  list every object in the bucket (optionally under a prefix)
#   ./scripts/setup-garage-s3.sh capacity  set Garage's layout capacity (GARAGE_CAPACITY)
#   ./scripts/setup-garage-s3.sh secret    create the pgBackRest S3 secret for pg1
#   ./scripts/setup-garage-s3.sh snippet   print the pg1 values.yaml snippet
#   ./scripts/setup-garage-s3.sh down      uninstall both AND delete Garage's PVC (asks first)
#
#   ClickHouse backups (clickhouse-backup sidecar from the clickhouse-installation chart):
#   ./scripts/setup-garage-s3.sh clickhouse          bucket + key + NetworkPolicy + Secret in $CH_NS, then verify
#   ./scripts/setup-garage-s3.sh clickhouse-test     verify only (S3 put/get/delete from a ClickHouse pod)
#   ./scripts/setup-garage-s3.sh clickhouse-snippet  print the helm upgrade values for the ClickHouse chart
#
#   Mirror: a second Garage in $MIRROR_NS on another node, holding a copy of every
#   bucket in $MIRROR_BUCKETS, kept in sync by an rclone CronJob:
#   ./scripts/setup-garage-s3.sh mirror        install the mirror Garage, keys, NetworkPolicy, CronJob, then sync once and compare
#   ./scripts/setup-garage-s3.sh mirror-sync   run the sync job now and wait for it
#   ./scripts/setup-garage-s3.sh mirror-test   compare object counts and sizes, source vs mirror (changes nothing)
#   ./scripts/setup-garage-s3.sh mirror-down   remove the mirror and its PVC (asks first; the source is not touched)
#
# Override any of these with environment variables.
set -euo pipefail

NS="${NS:-crunchy-postgres}"
BUCKET="${BUCKET:-my-bucket}"
GARAGE_RELEASE="${GARAGE_RELEASE:-objstore}"
GARAGE_CHART="${GARAGE_CHART:-oci://ghcr.io/quenchworks/charts/garage}"
GARAGE_VERSION="${GARAGE_VERSION:-0.0.19}"
GARAGE_SIZE="${GARAGE_SIZE:-50G}"
GARAGE_CAPACITY="${GARAGE_CAPACITY:-45G}"    # layout capacity; keep it below GARAGE_SIZE
CADDY_RELEASE="${CADDY_RELEASE:-my-caddy}"
CADDY_CHART="${CADDY_CHART:-oci://ghcr.io/quenchworks/charts/caddy}"
CADDY_VERSION="${CADDY_VERSION:-0.0.26}"
CADDY_CERT_DAYS="${CADDY_CERT_DAYS:-3650}"   # validity of the chart's self-signed cert
PG_CLUSTER="${PG_CLUSTER:-pg1}"
PGB_SECRET="${PGB_SECRET:-${PG_CLUSTER}-pgbackrest-s3}"
REPO="${REPO:-repo2}"            # which pgBackRest repo number the S3 store is

# ClickHouse backups. ClickHouse talks to Garage directly over HTTP (no Caddy):
# clickhouse-backup doesn't need HTTPS, and DELETE through Caddy fails (see
# verify), which would break backup retention.
CH_NS="${CH_NS:-clickhouse}"
CH_CHI="${CH_CHI:-ch1-clickhouse-installation}"     # CHI name = label clickhouse.altinity.com/chi
CH_RELEASE="${CH_RELEASE:-ch1}"
CH_BUCKET="${CH_BUCKET:-clickhouse-backups}"
CH_KEY="${CH_KEY:-clickhouse-backup}"               # Garage key name, only used for this bucket
CH_SECRET="${CH_SECRET:-${CH_CHI}-backup-s3}"       # Secret in $CH_NS: S3_ACCESS_KEY / S3_SECRET_KEY

# Mirror of this Garage, in another namespace and on another node. One-way:
# source -> mirror. The mirror is a copy to restore FROM; clients keep writing
# to the source.
MIRROR_NS="${MIRROR_NS:-clickhouse}"
MIRROR_RELEASE="${MIRROR_RELEASE:-objstore-mirror}"
MIRROR_BUCKETS="${MIRROR_BUCKETS:-${BUCKET} ${CH_BUCKET}}"     # Postgres + ClickHouse backups
MIRROR_SCHEDULE="${MIRROR_SCHEDULE:-*/15 * * * *}"            # = at most 15 minutes behind
MIRROR_STORAGE_CLASS="${MIRROR_STORAGE_CLASS:-local-path}"
RCLONE_IMAGE="${RCLONE_IMAGE:-rclone/rclone:1.68.2}"

# Names derived from the charts' conventions (Helm release name + chart name).
GARAGE_SVC="${GARAGE_RELEASE}-garage"
GARAGE_POD="${GARAGE_RELEASE}-garage-0"
GARAGE_PVC="data-${GARAGE_RELEASE}-garage-0"
GARAGE_SECRET="${GARAGE_RELEASE}-garage"
CADDY_SVC="${CADDY_RELEASE}-caddy"
TLS_HOST="${CADDY_SVC}.${NS}.svc"
MIRROR_SVC="${MIRROR_RELEASE}-garage"
MIRROR_POD="${MIRROR_RELEASE}-garage-0"
MIRROR_PVC="data-${MIRROR_RELEASE}-garage-0"
MIRROR_JOB="${MIRROR_RELEASE}-sync"                            # CronJob, Secret, NetworkPolicy, pod label

log() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
k()   { kubectl -n "$NS" "$@"; }

need() { command -v "$1" >/dev/null || die "missing required tool: $1"; }
need kubectl; need helm

# ------------------------------------------------------------------ garage ---
install_garage() {
  log "Garage"
  if ! helm status "$GARAGE_RELEASE" -n "$NS" >/dev/null 2>&1; then
    # A StatefulSet PVC survives `helm uninstall`. Reinstalling over it makes
    # Garage skip bootstrap ("already bootstrapped") while the chart generates
    # a NEW random key in the secret, so the secret and Garage disagree (403
    # "No such key"). Refuse to continue rather than create that mismatch.
    if k get pvc "$GARAGE_PVC" >/dev/null 2>&1; then
      die "PVC $GARAGE_PVC exists from an earlier install. Run '$0 down' first (this deletes its data), or delete the PVC yourself."
    fi
    helm install "$GARAGE_RELEASE" "$GARAGE_CHART" --version "$GARAGE_VERSION" -n "$NS" \
      --set config.defaultBucket="$BUCKET" \
      --set persistence.size="$GARAGE_SIZE"
  else
    echo "release $GARAGE_RELEASE already installed; leaving it alone"
  fi
  k rollout status "sts/${GARAGE_SVC}" --timeout=180s
  set_capacity
}

# The chart bootstraps the layout with capacity=1G whatever the PVC size, so
# Garage refuses writes after ~1 GB. Assigning the same value again stages
# nothing, so this is only applied when it actually changes.
set_capacity() {
  local id ver
  id=$(k exec "$GARAGE_POD" -- garage node id -q | cut -c1-16)
  k exec "$GARAGE_POD" -- garage layout assign -z dc1 -c "$GARAGE_CAPACITY" "$id" >/dev/null
  # Capture, then grep: `kubectl exec | grep -q` can fail under pipefail (SIGPIPE).
  local show; show=$(k exec "$GARAGE_POD" -- garage layout show)
  if grep -q 'STAGED ROLE CHANGES' <<<"$show"; then
    ver=$(sed -n 's/^Current cluster layout version: //p' <<<"$show")
    k exec "$GARAGE_POD" -- garage layout apply --version "$((ver + 1))" >/dev/null
    echo "layout capacity set to $GARAGE_CAPACITY"
  else
    echo "layout capacity already $GARAGE_CAPACITY"
  fi
}

# ------------------------------------------------------------------- caddy ---
# The chart's probes do GET / on :8080. Proxying that to Garage returns 403 and
# the pod crash-loops, so kubelet probes get a direct 200 and all else is proxied.
install_caddy() {
  log "Caddy TLS proxy"
  local vals; vals="$(mktemp)"; trap 'rm -f "$vals"' RETURN
  cat >"$vals" <<EOF
config:
  caddyfile: |
    {
    	admin :2019
    }
    :8080 {
    	@kubeprobe header User-Agent kube-probe*
    	handle @kubeprobe {
    		respond "ok" 200
    	}
    	handle {
    		reverse_proxy ${GARAGE_SVC}:3900
    	}
    }
tls:
  enabled: true
  selfSigned:
    validityDays: ${CADDY_CERT_DAYS}
service:
  httpsPort: 443
EOF
  helm upgrade --install "$CADDY_RELEASE" "$CADDY_CHART" --version "$CADDY_VERSION" \
    -n "$NS" -f "$vals"
  k rollout status "deploy/${CADDY_SVC}" --timeout=180s
}

# ------------------------------------------------------------------ verify ---
secret_val() { k get secret "$GARAGE_SECRET" -o "jsonpath={.data.$1}" | base64 -d; }

# Runs a throwaway aws-cli pod. Credentials come from the Garage secret via
# secretKeyRef, so they never appear on the command line or in the pod spec.
aws_pod() { # $1 = shell snippet to run
  local name="awscli-$RANDOM" json
  json=$(cat <<EOF
{"spec":{"containers":[{"name":"awscli","image":"amazon/aws-cli","command":["sh","-c",$(printf '%s' "$1" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')],"env":[
{"name":"AWS_ACCESS_KEY_ID","valueFrom":{"secretKeyRef":{"name":"${GARAGE_SECRET}","key":"access-key"}}},
{"name":"AWS_SECRET_ACCESS_KEY","valueFrom":{"secretKeyRef":{"name":"${GARAGE_SECRET}","key":"secret-key"}}}]}]}}
EOF
)
  k run "$name" --rm -i --restart=Never --image=amazon/aws-cli --overrides="$json" 2>&1 \
    | grep -v -E 'If you don.t see a command prompt|^pod ".*" deleted|InsecureRequestWarning'
}

verify() {
  log "Secret vs Garage"
  local ak; ak="$(secret_val access-key)"
  k exec "$GARAGE_POD" -- garage key list | grep -q "$ak" \
    || die "key $ak from secret $GARAGE_SECRET is NOT in Garage (stale PVC?). Run '$0 down' then '$0 up'."
  echo "ok: access key from the secret exists in Garage"
  local h1 h2
  h1="$(secret_val secret-key | sha256sum | cut -c1-12)"
  h2="$(k exec "$GARAGE_POD" -- sh -c 'printf %s "$GARAGE_S3_SECRET_KEY" | sha256sum' | cut -c1-12)"
  [ "$h1" = "$h2" ] || die "secret-key in the Secret differs from the one Garage is running with"
  echo "ok: secret key matches the pod's"
  k exec "$GARAGE_POD" -- garage bucket list | grep -q "$BUCKET" || die "bucket $BUCKET not found"
  echo "ok: bucket $BUCKET exists"

  log "S3 over plain HTTP (direct to Garage)"
  aws_pod "E='--endpoint-url http://${GARAGE_SVC}:3900 --region garage'
    aws \$E s3 ls | grep -q ${BUCKET} && echo 'ok: list'
    echo direct > /tmp/t && aws \$E s3 cp /tmp/t s3://${BUCKET}/_setup_test >/dev/null && echo 'ok: put'
    aws \$E s3 cp s3://${BUCKET}/_setup_test - | grep -q direct && echo 'ok: get'
    aws \$E s3 rm s3://${BUCKET}/_setup_test >/dev/null && echo 'ok: delete'"

  log "S3 over HTTPS (through Caddy, cert not verified)"
  # NOTE: DELETE through Caddy is known to fail with Garage ("signed header
  # content-length is not present"; Go's proxy drops Content-Length: 0), so the
  # test object is removed directly against Garage instead.
  aws_pod "T='--endpoint-url https://${TLS_HOST} --region garage --no-verify-ssl'
    D='--endpoint-url http://${GARAGE_SVC}:3900 --region garage'
    aws \$T s3 ls | grep -q ${BUCKET} && echo 'ok: list'
    echo tls > /tmp/t && aws \$T s3 cp /tmp/t s3://${BUCKET}/_setup_test_tls >/dev/null && echo 'ok: put'
    aws \$T s3 cp s3://${BUCKET}/_setup_test_tls - | grep -q tls && echo 'ok: get'
    aws \$D s3 rm s3://${BUCKET}/_setup_test_tls >/dev/null && echo 'ok: cleanup (direct)'"
}

# Lists objects with sizes and a total. Goes direct to Garage over HTTP, so it
# works without Caddy.
list_objects() { # $1 = optional key prefix, e.g. pgbackrest/crunchy-postgres/pg1/repo2/backup
  local prefix="${1:-}"
  case "$prefix" in *\'*) die "prefix must not contain a single quote" ;; esac
  log "Objects in s3://${BUCKET}/${prefix}"
  aws_pod "aws --endpoint-url http://${GARAGE_SVC}:3900 --region garage \
    s3 ls 's3://${BUCKET}/${prefix}' --recursive --human-readable --summarize"
}

# --------------------------------------------------------------- pgbackrest ---
make_secret() {
  log "pgBackRest S3 secret ${PGB_SECRET}"
  local ak sk
  ak="$(secret_val access-key)"; sk="$(secret_val secret-key)"
  # pgBackRest reads keys from s3.conf in a Secret; the key prefix must match $REPO.
  k create secret generic "$PGB_SECRET" \
    --from-literal=s3.conf="[global]
${REPO}-s3-key=${ak}
${REPO}-s3-key-secret=${sk}" \
    --dry-run=client -o yaml | k apply -f -
}

snippet() {
  cat <<EOF

# Add to the ${PG_CLUSTER} chart's values.yaml (this REPLACES the chart's default backup block,
# so repo1 is restated). Then: helm upgrade ${PG_CLUSTER} <chart> -n ${NS}
pgBackRestConfig:
  configuration:
    - secret:
        name: ${PGB_SECRET}
  global:
    repo1-retention-full: "2"
    ${REPO}-path: /pgbackrest/${NS}/${PG_CLUSTER}/${REPO}
    ${REPO}-s3-uri-style: path
    ${REPO}-storage-verify-tls: "n"
    ${REPO}-retention-full: "4"
  # Lets a backup be triggered with the pgbackrest-backup annotation.
  manual:
    repoName: ${REPO}
    options:
      - --type=full
  repos:
    - name: repo1
      schedules:
        full: "0 1 * * *"
      volume:
        volumeClaimSpec:
          accessModes: ["ReadWriteOnce"]
          resources: { requests: { storage: 1Gi } }
    - name: ${REPO}
      schedules:
        full: "0 2 * * 0"
        differential: "0 2 * * 1-6"
      s3:
        bucket: ${BUCKET}
        endpoint: ${TLS_HOST}
        region: garage

# Check afterwards:
#   kubectl -n ${NS} exec ${PG_CLUSTER}-repo-host-0 -c pgbackrest -- pgbackrest info
#   ./tests/test-postgres.sh backups backup_to_s3
EOF
}

# -------------------------------------------------------------- clickhouse ---
garage() { k exec "$GARAGE_POD" -- garage "$@"; }

setup_clickhouse() {
  log "Garage bucket ${CH_BUCKET} + key ${CH_KEY} for ClickHouse"
  garage bucket info "$CH_BUCKET" >/dev/null 2>&1 || garage bucket create "$CH_BUCKET" >/dev/null
  echo "ok: bucket ${CH_BUCKET}"
  garage key info "$CH_KEY" >/dev/null 2>&1 || garage key create "$CH_KEY" >/dev/null
  echo "ok: key ${CH_KEY}"
  # Own key, own bucket: ClickHouse can't touch the Postgres bucket and vice versa.
  # --owner is not granted; clickhouse-backup only needs read/write/delete objects.
  garage bucket allow --read --write "$CH_BUCKET" --key "$CH_KEY" >/dev/null
  echo "ok: ${CH_KEY} can read/write ${CH_BUCKET}"

  log "NetworkPolicy: allow ClickHouse pods in ${CH_NS} to reach Garage S3 (:3900)"
  # The Garage chart's own policy only admits pods from ${NS}. Policies are
  # additive, so this one widens it for the ClickHouse pods only.
  k apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${GARAGE_RELEASE}-garage-allow-clickhouse
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: ${GARAGE_RELEASE}
      app.kubernetes.io/name: garage
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ${CH_NS}
          podSelector:
            matchLabels:
              clickhouse.altinity.com/chi: ${CH_CHI}
      ports:
        - port: 3900
          protocol: TCP
EOF

  log "Secret ${CH_NS}/${CH_SECRET}"
  local ak sk
  ak=$(garage key info "$CH_KEY" | sed -n 's/^Key ID: *//p')
  sk=$(garage key info "$CH_KEY" --show-secret | sed -n 's/^Secret key: *//p')
  [ -n "$ak" ] && [ -n "$sk" ] || die "could not read key ${CH_KEY} from Garage"
  kubectl -n "$CH_NS" create secret generic "$CH_SECRET" \
    --from-literal=S3_ACCESS_KEY="$ak" --from-literal=S3_SECRET_KEY="$sk" \
    --dry-run=client -o yaml | kubectl -n "$CH_NS" apply -f -
  verify_clickhouse
  clickhouse_snippet
}

# Runs a throwaway aws-cli pod in ${CH_NS} carrying the ClickHouse pod label, so
# the NetworkPolicy treats it exactly like ClickHouse. Credentials come from the
# ${CH_SECRET} Secret via secretKeyRef (never on the command line).
aws_pod_ch() { # $1 = shell snippet to run
  local name="awscli-ch-$RANDOM" json
  json=$(cat <<EOF
{"metadata":{"labels":{"clickhouse.altinity.com/chi":"${CH_CHI}"}},
 "spec":{"containers":[{"name":"awscli","image":"amazon/aws-cli","command":["sh","-c",$(printf '%s' "$1" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')],"env":[
{"name":"AWS_ACCESS_KEY_ID","valueFrom":{"secretKeyRef":{"name":"${CH_SECRET}","key":"S3_ACCESS_KEY"}}},
{"name":"AWS_SECRET_ACCESS_KEY","valueFrom":{"secretKeyRef":{"name":"${CH_SECRET}","key":"S3_SECRET_KEY"}}}]}]}}
EOF
)
  kubectl -n "$CH_NS" run "$name" --rm -i --restart=Never --image=amazon/aws-cli --overrides="$json" 2>&1 \
    | grep -v -E 'If you don.t see a command prompt|^pod ".*" deleted'
}

verify_clickhouse() {
  local url="http://${GARAGE_SVC}.${NS}.svc:3900"
  log "S3 from ${CH_NS} (as a ClickHouse pod) -> ${url}/${CH_BUCKET}"
  aws_pod_ch "E='--endpoint-url ${url} --region garage'
    echo ch > /tmp/t && aws \$E s3 cp /tmp/t s3://${CH_BUCKET}/_setup_test >/dev/null && echo 'ok: put'
    aws \$E s3 cp s3://${CH_BUCKET}/_setup_test - | grep -q ch && echo 'ok: get'
    aws \$E s3 rm s3://${CH_BUCKET}/_setup_test >/dev/null && echo 'ok: delete'
    aws \$E s3 ls s3://${BUCKET}/ >/dev/null 2>&1 && echo 'WARN: key can read ${BUCKET}' || echo 'ok: no access to ${BUCKET}'"
  log "Same request from a pod WITHOUT the ClickHouse label (should be blocked)"
  # A brand-new policy takes a few seconds to be programmed by the CNI, so retry.
  # Capture first, then grep: with pipefail, `kubectl ... | grep -q` fails when
  # grep exits early and kubectl gets SIGPIPE on its "pod deleted" line.
  local try out
  for try in 1 2 3; do
    out=$(kubectl -n "$CH_NS" run "np-probe-$RANDOM" --rm -i --restart=Never --image=busybox:1.36 --command -- \
         sh -c "nc -z -w 5 ${GARAGE_SVC}.${NS}.svc 3900 && echo open || echo blocked" 2>/dev/null || true)
    if grep -q blocked <<<"$out"; then
      echo "ok: other pods in ${CH_NS} are blocked"; return 0
    fi
    sleep 5
  done
  echo "WARN: other pods in ${CH_NS} can reach Garage (NetworkPolicy not enforced by this CNI?)"
}

clickhouse_snippet() {
  cat <<EOF

# ClickHouse chart (deploy/helm/clickhouse-helm-chart): send backups to this Garage.
helm upgrade ${CH_RELEASE} <chart> -n ${CH_NS} --reuse-values \\
  --set backup.s3.endpoint=http://${GARAGE_SVC}.${NS}.svc:3900 \\
  --set backup.s3.bucket=${CH_BUCKET} \\
  --set backup.s3.existingSecret=${CH_SECRET}

# Check afterwards:
#   kubectl -n ${CH_NS} create job --from=cronjob/${CH_CHI}-backup backup-now
#   kubectl -n ${CH_NS} exec <clickhouse-pod> -c clickhouse-backup -- clickhouse-backup list remote
#   ./setup-garage-s3.sh ls   (BUCKET=${CH_BUCKET})
EOF
}

# ------------------------------------------------------------------ mirror ---
mk()  { kubectl -n "$MIRROR_NS" "$@"; }
mgarage() { mk exec "$MIRROR_POD" -- garage "$@"; }

# Node holding the source's data (its PVC is node-local), so the mirror can avoid it.
source_node() {
  local pv; pv=$(k get pvc "$GARAGE_PVC" -o jsonpath='{.spec.volumeName}')
  kubectl get pv "$pv" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}'
}

install_mirror() {
  log "Mirror Garage ${MIRROR_NS}/${MIRROR_RELEASE}"
  local src_node; src_node=$(source_node)
  [ -n "$src_node" ] || die "can't tell which node holds ${GARAGE_PVC}"
  if ! helm status "$MIRROR_RELEASE" -n "$MIRROR_NS" >/dev/null 2>&1; then
    # Same stale-PVC trap as install_garage.
    mk get pvc "$MIRROR_PVC" >/dev/null 2>&1 && \
      die "PVC ${MIRROR_PVC} exists from an earlier install. Run '$0 mirror-down' first."
    local vals; vals="$(mktemp)"; trap 'rm -f "$vals"' RETURN
    # Keep the mirror off the source's node, or one node failure loses both copies.
    cat >"$vals" <<EOF
config:
  defaultBucket: ${BUCKET}
persistence:
  size: ${GARAGE_SIZE}
  storageClass: ${MIRROR_STORAGE_CLASS}
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - { key: kubernetes.io/hostname, operator: NotIn, values: ["${src_node}"] }
EOF
    helm install "$MIRROR_RELEASE" "$GARAGE_CHART" --version "$GARAGE_VERSION" -n "$MIRROR_NS" -f "$vals"
  else
    echo "release ${MIRROR_RELEASE} already installed; leaving it alone"
  fi
  mk rollout status "sts/${MIRROR_SVC}" --timeout=300s
  local node; node=$(mk get pod "$MIRROR_POD" -o jsonpath='{.spec.nodeName}')
  [ "$node" != "$src_node" ] || die "mirror landed on ${node}, the same node as the source"
  echo "ok: mirror on ${node}, source on ${src_node}"
  GARAGE_POD="$MIRROR_POD" NS="$MIRROR_NS" set_capacity
}

# One read-only key on the source, one write key on the mirror, both limited to
# the mirrored buckets; stored together in one Secret in ${MIRROR_NS}.
mirror_keys() {
  log "Buckets and keys"
  local b
  for b in $MIRROR_BUCKETS; do
    garage bucket info "$b" >/dev/null 2>&1 || die "source bucket $b doesn't exist"
    mgarage bucket info "$b" >/dev/null 2>&1 || mgarage bucket create "$b" >/dev/null
  done
  garage key info "${MIRROR_JOB}-reader" >/dev/null 2>&1 || garage key create "${MIRROR_JOB}-reader" >/dev/null
  mgarage key info "${MIRROR_JOB}-writer" >/dev/null 2>&1 || mgarage key create "${MIRROR_JOB}-writer" >/dev/null
  for b in $MIRROR_BUCKETS; do
    # read-only on the source: a broken or compromised sync job can't damage it
    garage bucket allow --read "$b" --key "${MIRROR_JOB}-reader" >/dev/null
    mgarage bucket allow --read --write "$b" --key "${MIRROR_JOB}-writer" >/dev/null
  done
  echo "ok: buckets ${MIRROR_BUCKETS} on both; reader key (source, read-only), writer key (mirror)"

  local sak ssk dak dsk
  sak=$(garage key info "${MIRROR_JOB}-reader" | sed -n 's/^Key ID: *//p')
  ssk=$(garage key info "${MIRROR_JOB}-reader" --show-secret | sed -n 's/^Secret key: *//p')
  dak=$(mgarage key info "${MIRROR_JOB}-writer" | sed -n 's/^Key ID: *//p')
  dsk=$(mgarage key info "${MIRROR_JOB}-writer" --show-secret | sed -n 's/^Secret key: *//p')
  [ -n "$sak" ] && [ -n "$ssk" ] && [ -n "$dak" ] && [ -n "$dsk" ] || die "could not read the mirror keys"
  mk create secret generic "$MIRROR_JOB" \
    --from-literal=SRC_ACCESS_KEY="$sak" --from-literal=SRC_SECRET_KEY="$ssk" \
    --from-literal=DST_ACCESS_KEY="$dak" --from-literal=DST_SECRET_KEY="$dsk" \
    --dry-run=client -o yaml | mk apply -f - >/dev/null
  echo "ok: Secret ${MIRROR_NS}/${MIRROR_JOB}"
}

mirror_netpol() {
  log "NetworkPolicy: allow the sync pods in ${MIRROR_NS} to read the source"
  k apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${GARAGE_RELEASE}-garage-allow-${MIRROR_JOB}
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: ${GARAGE_RELEASE}
      app.kubernetes.io/name: garage
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ${MIRROR_NS}
          podSelector:
            matchLabels:
              app.kubernetes.io/name: ${MIRROR_JOB}
      ports:
        - port: 3900
          protocol: TCP
EOF
}

# rclone reads its whole config from env vars (RCLONE_CONFIG_<REMOTE>_<OPTION>).
mirror_cronjob() {
  log "CronJob ${MIRROR_NS}/${MIRROR_JOB} (${MIRROR_SCHEDULE})"
  mk apply -f - <<EOF
apiVersion: batch/v1
kind: CronJob
metadata:
  name: ${MIRROR_JOB}
  labels: { app.kubernetes.io/name: ${MIRROR_JOB} }
spec:
  schedule: "${MIRROR_SCHEDULE}"
  concurrencyPolicy: Forbid          # never two syncs at once
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 3600
      template:
        metadata:
          labels: { app.kubernetes.io/name: ${MIRROR_JOB} }
        spec:
          restartPolicy: Never
          containers:
            - name: rclone
              image: ${RCLONE_IMAGE}
              command: ["sh", "-c"]
              # sync = make the mirror identical, INCLUDING deletes, so expired
              # backups don't pile up. An accidental delete on the source is
              # copied too, at the next run.
              args:
                - |
                  set -e
                  for b in ${MIRROR_BUCKETS}; do
                    echo "== \$b"
                    rclone sync "src:\$b" "dst:\$b" --checksum --fast-list --s3-no-check-bucket \
                      --stats-one-line --stats 0 -v || exit 1
                  done
                  echo "sync complete"
              env:
                - { name: RCLONE_CONFIG_SRC_TYPE, value: s3 }
                - { name: RCLONE_CONFIG_SRC_PROVIDER, value: Other }
                - { name: RCLONE_CONFIG_SRC_ENDPOINT, value: "http://${GARAGE_SVC}.${NS}.svc:3900" }
                - { name: RCLONE_CONFIG_SRC_REGION, value: garage }
                - { name: RCLONE_CONFIG_SRC_FORCE_PATH_STYLE, value: "true" }
                - name: RCLONE_CONFIG_SRC_ACCESS_KEY_ID
                  valueFrom: { secretKeyRef: { name: ${MIRROR_JOB}, key: SRC_ACCESS_KEY } }
                - name: RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY
                  valueFrom: { secretKeyRef: { name: ${MIRROR_JOB}, key: SRC_SECRET_KEY } }
                - { name: RCLONE_CONFIG_DST_TYPE, value: s3 }
                - { name: RCLONE_CONFIG_DST_PROVIDER, value: Other }
                - { name: RCLONE_CONFIG_DST_ENDPOINT, value: "http://${MIRROR_SVC}:3900" }
                - { name: RCLONE_CONFIG_DST_REGION, value: garage }
                - { name: RCLONE_CONFIG_DST_FORCE_PATH_STYLE, value: "true" }
                - name: RCLONE_CONFIG_DST_ACCESS_KEY_ID
                  valueFrom: { secretKeyRef: { name: ${MIRROR_JOB}, key: DST_ACCESS_KEY } }
                - name: RCLONE_CONFIG_DST_SECRET_ACCESS_KEY
                  valueFrom: { secretKeyRef: { name: ${MIRROR_JOB}, key: DST_SECRET_KEY } }
              resources:
                requests: { cpu: 50m, memory: 64Mi }
                limits:   { cpu: 500m, memory: 256Mi }
EOF
}

mirror_sync() {
  local job="${MIRROR_JOB}-manual-$(date +%s)"
  log "Running ${job}"
  mk create job --from="cronjob/${MIRROR_JOB}" "$job" >/dev/null
  if mk wait --for=condition=complete "job/$job" --timeout=900s >/dev/null 2>&1; then
    mk logs "job/$job" | tail -20; echo "ok: sync finished"
  else
    mk logs "job/$job" 2>&1 | tail -30; die "sync job $job did not complete"
  fi
}

# Object count and total size per bucket, from Garage's own accounting.
bucket_stats() { # $1 = garage function (garage|mgarage), $2 = bucket
  "$1" bucket info "$2" 2>/dev/null | awk '/^Objects:/{o=$2} /^Size:/{s=$2" "$3} END{print o" objects, "s}'
}

mirror_test() {
  log "Source ${NS}/${GARAGE_RELEASE}  vs  mirror ${MIRROR_NS}/${MIRROR_RELEASE}"
  local b s m bad=0
  printf '  %-22s %-32s %-32s\n' BUCKET SOURCE MIRROR
  for b in $MIRROR_BUCKETS; do
    s=$(bucket_stats garage "$b"); m=$(bucket_stats mgarage "$b")
    printf '  %-22s %-32s %-32s %s\n' "$b" "$s" "$m" "$([ "$s" = "$m" ] && echo ok || echo DIFFERENT)"
    [ "$s" = "$m" ] || bad=1
  done
  local last; last=$(mk get jobs -l app.kubernetes.io/name="${MIRROR_JOB}" \
    --sort-by=.status.startTime -o jsonpath='{range .items[*]}{.metadata.name} {.status.succeeded} {.status.completionTime}{"\n"}{end}' | tail -1)
  echo "  last sync job: ${last:-none}"
  [ $bad = 0 ] && echo "ok: mirror matches the source" || \
    echo "NOTE: counts differ; normal if a backup ran since the last sync, otherwise run '$0 mirror-sync'"
}

setup_mirror() {
  install_mirror; mirror_keys; mirror_netpol; mirror_cronjob; mirror_sync; mirror_test
}

mirror_down() {
  log "This uninstalls ${MIRROR_NS}/${MIRROR_RELEASE}, its CronJob/Secret/NetworkPolicy, and DELETES PVC ${MIRROR_PVC}."
  echo "The source Garage and its data are not touched."
  read -r -p "Type the mirror namespace (${MIRROR_NS}) to confirm: " ans
  [ "$ans" = "$MIRROR_NS" ] || die "not confirmed"
  mk delete cronjob "$MIRROR_JOB" --ignore-not-found
  mk delete jobs -l app.kubernetes.io/name="$MIRROR_JOB" --ignore-not-found
  mk delete secret "$MIRROR_JOB" --ignore-not-found
  k delete networkpolicy "${GARAGE_RELEASE}-garage-allow-${MIRROR_JOB}" --ignore-not-found
  garage key delete "${MIRROR_JOB}-reader" --yes 2>/dev/null || true
  helm uninstall "$MIRROR_RELEASE" -n "$MIRROR_NS" || true
  mk delete pvc "$MIRROR_PVC" --ignore-not-found
}

# -------------------------------------------------------------------- down ---
down() {
  log "This uninstalls Garage and Caddy and DELETES the PVC $GARAGE_PVC (all stored objects)."
  read -r -p "Type the namespace ($NS) to confirm: " ans
  [ "$ans" = "$NS" ] || die "not confirmed"
  helm uninstall "$CADDY_RELEASE" -n "$NS" || true
  helm uninstall "$GARAGE_RELEASE" -n "$NS" || true
  k delete pvc "$GARAGE_PVC" --ignore-not-found
}

case "${1:-}" in
  up)      install_garage; install_caddy; verify; snippet ;;
  capacity) set_capacity ;;
  test)    verify ;;
  ls)      list_objects "${2:-}" ;;
  secret)  make_secret ;;
  snippet) snippet ;;
  down)    down ;;
  clickhouse)         setup_clickhouse ;;
  clickhouse-test)    verify_clickhouse ;;
  clickhouse-snippet) clickhouse_snippet ;;
  mirror)      setup_mirror ;;
  mirror-sync) mirror_sync; mirror_test ;;
  mirror-test) mirror_test ;;
  mirror-down) mirror_down ;;
  *)       sed -n '2,26p' "$0"; exit 1 ;;
esac
