#!/usr/bin/env bash
# NATS <-> ClickHouse helper: install NATS, wire it into ClickHouse, watch it.
#
#   ./nats.sh setup       install/upgrade NATS (Helm) + JetStream stream/consumer
#   ./nats.sh configure   create the ClickHouse tables that consume from NATS
#   ./nats.sh monitor     live dashboard (NATS server, JetStream, ClickHouse ingest)
#   ./nats.sh status      one-shot snapshot of the same
#   ./nats.sh test [N]    publish N test messages and check they land exactly once
#   ./nats.sh teardown    drop the ClickHouse consumer tables (--all: everything)
#
# Every NATS command runs inside the nats-box pod, every SQL statement inside a
# ClickHouse pod -- nothing needs to be installed locally except kubectl + helm.
# All settings below can be overridden from the environment, e.g.
#   NS=demo1 CHI=demo ./nats.sh configure
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Kubernetes / Helm -------------------------------------------------------
NS="${NS:-clickhouse}"
NATS_RELEASE="${NATS_RELEASE:-my-nats}"
NATS_CHART_VERSION="${NATS_CHART_VERSION:-2.15.3}"
JETSTREAM="${JETSTREAM:-true}"           # true|false
STORAGE_CLASS="${STORAGE_CLASS:-local-path}"   # blank = cluster default
JS_SIZE="${JS_SIZE:-5Gi}"

# --- JetStream -------------------------------------------------------------
STREAM="${STREAM:-EVENTS}"
CONSUMER="${CONSUMER:-clickhouse}"       # durable pull consumer shared by all replicas
MAX_AGE="${MAX_AGE:-7d}"                 # how long the stream keeps messages
DELIVER="${DELIVER:-all}"                # all|new -- where a new consumer starts

# --- ClickHouse ----------------------------------------------------------------
CHI="${CHI:-ch1-clickhouse-installation}"
CLUSTER="${CLUSTER:-main}"
CH_USER="${CH_USER:-default}"
CH_PASSWORD="${CH_PASSWORD:-password}"
DB="${DB:-nats_demo}"
SUBJECTS="${SUBJECTS:-events.>}"
QUEUE_GROUP="${QUEUE_GROUP:-clickhouse}"
MODE="${MODE:-auto}"                     # auto|core|jetstream (see configure)

NATS_URL="${NATS_URL:-$NATS_RELEASE.$NS.svc:4222}"
NATS_MON="${NATS_MON:-http://$NATS_RELEASE-headless.$NS.svc:8222}"
INTERVAL="${INTERVAL:-5}"

# --- helpers -------------------------------------------------------------------
bold() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[0;32m  ✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[0;33m  ! %s\033[0m\n' "$*"; }
die()  { printf '\033[0;31m  ✘ %s\033[0m\n' "$*" >&2; exit 1; }
k()    { kubectl -n "$NS" "$@"; }

confirm() {
  [[ "${YES:-}" == 1 ]] && return 0
  read -r -p "  $1 [y/N] " a; [[ "$a" == [yY]* ]]
}

# nats CLI inside nats-box (pointed at this release's server)
nats_box() { k exec -i "deploy/$NATS_RELEASE-box" -- nats -s "nats://$NATS_URL" "$@"; }
box_sh()   { k exec -i "deploy/$NATS_RELEASE-box" -- sh -c "$1"; }

ch_pods() {
  k get pods -l "clickhouse.altinity.com/chi=$CHI" --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort
}
first_ch_pod() { ch_pods | head -1; }

# clickhouse-client in a given pod; extra args passed through
ch_in() {
  local pod="$1"; shift
  k exec -i "$pod" -c clickhouse -- clickhouse-client --user "$CH_USER" --password "$CH_PASSWORD" "$@"
}
ch() { ch_in "$(first_ch_pod)" "$@"; }

# fill {{PLACEHOLDERS}} in a SQL template
render() {
  sed -e "s|{{DB}}|$DB|g" -e "s|{{CLUSTER}}|$CLUSTER|g" -e "s|{{NATS_URL}}|$NATS_URL|g" \
      -e "s|{{SUBJECTS}}|$SUBJECTS|g" -e "s|{{QUEUE_GROUP}}|$QUEUE_GROUP|g" \
      -e "s|{{STREAM}}|$STREAM|g" -e "s|{{CONSUMER}}|$CONSUMER|g" "$1"
}

# Does this ClickHouse build know the JetStream settings? (checks the binary,
# no side effects; 25.8 does not have them)
ch_has_jetstream() {
  k exec "$(first_ch_pod)" -c clickhouse -- grep -qa nats_consumer_name /usr/bin/clickhouse 2>/dev/null
}
stream_exists()   { nats_box stream info "$STREAM" >/dev/null 2>&1; }
consumer_exists() { nats_box consumer info "$STREAM" "$CONSUMER" >/dev/null 2>&1; }

need_nats() {
  k get deploy "$NATS_RELEASE-box" >/dev/null 2>&1 || die "NATS release '$NATS_RELEASE' not found in $NS -- run ./nats.sh setup"
}
need_ch() { [[ -n "$(first_ch_pod)" ]] || die "no running ClickHouse pods for chi/$CHI in $NS"; }

# --- setup ---------------------------------------------------------------------
cmd_setup() {
  bold "Helm repo"
  helm repo list 2>/dev/null | grep -q '^nats\b' || helm repo add nats https://nats-io.github.io/k8s/helm/charts/
  helm repo update nats >/dev/null && ok "nats repo up to date"

  # A StatefulSet's volumeClaimTemplates are immutable: turning JetStream on for
  # a release that was installed without it means recreating the StatefulSet.
  if [[ "$JETSTREAM" == true ]] && k get sts "$NATS_RELEASE" >/dev/null 2>&1 \
     && [[ -z "$(k get sts "$NATS_RELEASE" -o jsonpath='{.spec.volumeClaimTemplates[*].metadata.name}')" ]]; then
    warn "sts/$NATS_RELEASE has no JetStream volume; it must be deleted and recreated (NATS is down for a few seconds)."
    confirm "Delete sts/$NATS_RELEASE now?" || die "aborted"
    k delete sts "$NATS_RELEASE" --wait=true
  fi

  bold "Installing/upgrading $NATS_RELEASE (chart $NATS_CHART_VERSION, jetstream=$JETSTREAM)"
  local args=(-f "$HERE/values.yaml" --set "config.jetstream.enabled=$JETSTREAM"
              --set "config.jetstream.fileStore.pvc.size=$JS_SIZE")
  [[ -n "$STORAGE_CLASS" ]] && args+=(--set "config.jetstream.fileStore.pvc.storageClassName=$STORAGE_CLASS")
  helm upgrade --install "$NATS_RELEASE" nats/nats --version "$NATS_CHART_VERSION" -n "$NS" "${args[@]}" --wait --timeout 5m \
    | grep -E '^(STATUS|REVISION):'
  k rollout status "sts/$NATS_RELEASE" --timeout=180s
  k rollout status "deploy/$NATS_RELEASE-box" --timeout=180s

  if [[ "$JETSTREAM" == true ]]; then
    bold "JetStream stream '$STREAM' (subjects: $SUBJECTS)"
    if stream_exists; then ok "stream exists"
    else
      nats_box stream add "$STREAM" --subjects "$SUBJECTS" --storage file --retention limits \
        --max-age "$MAX_AGE" --discard old --replicas 1 --defaults >/dev/null
      ok "stream created (keeps messages for $MAX_AGE)"
    fi
    bold "Durable pull consumer '$CONSUMER'"
    if consumer_exists; then ok "consumer exists"
    else
      nats_box consumer add "$STREAM" "$CONSUMER" --pull --deliver "$DELIVER" --ack explicit --defaults >/dev/null
      ok "consumer created (deliver=$DELIVER)"
    fi
  fi

  bold "Done"
  echo "  NATS URL (in-cluster): nats://$NATS_URL"
  echo "  Monitoring endpoint:   $NATS_MON"
  echo "  Next: ./nats.sh configure"
}

# --- configure -----------------------------------------------------------------
cmd_configure() {
  need_nats; need_ch
  [[ "${1:-}" =~ ^(auto|core|jetstream)$ ]] && MODE="$1"

  bold "Connectivity: ClickHouse -> NATS"
  local host="${NATS_URL%:*}" port="${NATS_URL##*:}"
  k exec "$(first_ch_pod)" -c clickhouse -- bash -c "exec 3<>/dev/tcp/$host/$port && head -c 4 <&3" 2>/dev/null \
    | grep -q INFO && ok "$(first_ch_pod) reached $NATS_URL" || die "ClickHouse cannot reach $NATS_URL"

  bold "Choosing consumer mode (requested: $MODE)"
  local js_ch=no js_nats=no
  ch_has_jetstream && js_ch=yes
  stream_exists && consumer_exists && js_nats=yes
  echo "  ClickHouse $(ch -q 'SELECT version()') supports JetStream: $js_ch"
  echo "  Stream '$STREAM' + consumer '$CONSUMER' present:   $js_nats"
  case "$MODE" in
    auto)      [[ $js_ch == yes && $js_nats == yes ]] && MODE=jetstream || MODE=core ;;
    jetstream) [[ $js_ch == yes ]]   || die "this ClickHouse version has no nats_stream setting; upgrade ClickHouse or use MODE=core"
               [[ $js_nats == yes ]] || die "stream/consumer missing; run ./nats.sh setup first" ;;
  esac
  ok "using $MODE"
  if [[ $MODE == core && $js_nats == yes ]]; then
    warn "core mode is at-most-once: messages sent while ClickHouse is down stay in the stream but are NOT ingested later."
  fi

  bold "Target table $DB.events (kept if it already exists)"
  render "$HERE/sql/storage.sql" | ch -n >/dev/null && ok "$DB.events ready on cluster $CLUSTER"

  bold "Consumer tables ($DB.events_queue + $DB.events_mv)"
  # Drop the MV first so nothing is mid-insert, then the NATS table.
  ch -n >/dev/null <<SQL
DROP VIEW  IF EXISTS $DB.events_mv    ON CLUSTER $CLUSTER SYNC;
DROP TABLE IF EXISTS $DB.events_queue ON CLUSTER $CLUSTER SYNC;
SQL
  render "$HERE/sql/consumer-$MODE.sql" | ch -n >/dev/null
  ok "created on every replica"
  for p in $(ch_pods); do
    printf '  %-45s %s\n' "$p" "$(ch_in "$p" -q "SELECT engine FROM system.tables WHERE database='$DB' AND name='events_queue'")"
  done

  bold "Done -- publish JSON to any '$SUBJECTS' subject, e.g."
  echo "  kubectl -n $NS exec deploy/$NATS_RELEASE-box -- nats pub events.click \\"
  echo "    '{\"ts\":\"$(date -u '+%F %T').000\",\"event_type\":\"click\",\"user_id\":42,\"payload\":\"hi\"}'"
  echo "  Then: ./nats.sh test   or   ./nats.sh monitor"
}

# --- test ----------------------------------------------------------------------
ch_counts() { for p in $(ch_pods); do echo "$p $(ch_in "$p" -q "SELECT count() FROM $DB.events")"; done; }

cmd_test() {
  need_nats; need_ch
  local n="${1:-100}" subj="${SUBJECTS%.>}.test"
  declare -A before
  while read -r p c; do before[$p]=$c; done < <(ch_counts)

  bold "Publishing $n messages to $subj"
  box_sh "for i in \$(seq 1 $n); do nats -s nats://$NATS_URL pub -q $subj \
    \"{\\\"ts\\\":\\\"\$(date -u '+%Y-%m-%d %H:%M:%S').000\\\",\\\"event_type\\\":\\\"test\\\",\\\"user_id\\\":\$i,\\\"payload\\\":\\\"test \$i\\\"}\"; done"
  ok "published"

  bold "Waiting for every replica to show +$n rows (timeout 60s)"
  local start=$SECONDS done
  while :; do
    done=1
    while read -r p c; do
      local d=$(( c - ${before[$p]:-0} ))
      printf '  %-45s +%s\n' "$p" "$d"
      if (( d < n )); then done=0; fi
      if (( d > n )); then warn "$p got $d rows for $n messages -- duplicates (is the consumer shared by all replicas?)"; done=2; fi
    done < <(ch_counts)
    [[ $done != 0 ]] && break
    (( SECONDS - start > 60 )) && { warn "timed out -- check ./nats.sh status and ClickHouse logs"; return 1; }
    sleep 3; printf '\033[%dA' "$(ch_pods | wc -l)"
  done
  [[ $done == 1 ]] || return 1
  ok "all $n messages ingested exactly once on every replica"
}

# --- monitor / status ----------------------------------------------------------
declare -A PREV
# rate KEY VALUE -> sets $RATE to the per-second delta since the last call with
# KEY. Sets a variable instead of printing: $(rate ...) would run in a subshell
# and lose PREV between refreshes.
rate() {
  local key="$1" v="$2" now; now=$(date +%s)
  local pv="${PREV[$key]:-}" pt="${PREV[$key.t]:-}"
  PREV[$key]=$v; PREV[$key.t]=$now
  if [[ -z "$pv" || "$now" == "$pt" ]]; then RATE="-"; else RATE=$(( (v - pv) / (now - pt) )); fi
}

snapshot() {
  local mon="$NATS_MON"
  # One exec into nats-box fetches everything from the NATS monitoring endpoint.
  local raw
  raw=$(box_sh "
    curl -sf '$mon/varz' | jq -r '[\"V\", .version, .uptime, .connections, .subscriptions, .in_msgs, .out_msgs, .in_bytes, .out_bytes, .slow_consumers, (.mem/1048576|floor)] | @tsv'
    curl -sf '$mon/connz?subs=1' | jq -r '.connections[] | [\"N\", .ip, (.name // \"-\"), ((.subscriptions_list // []) | map(select(startswith(\"_INBOX\")|not)) | join(\",\")), .in_msgs, .out_msgs, .pending_bytes] | @tsv'
    curl -sf '$mon/jsz?streams=true&consumers=true' | jq -r '
      .account_details[]?.stream_detail[]? |
      ([\"S\", .name, .state.messages, .state.bytes, .state.first_seq, .state.last_seq] | @tsv),
      (.consumer_detail[]? | [\"C\", .name, .num_pending, .num_ack_pending, .num_redelivered, .num_waiting, .delivered.stream_seq] | @tsv)'
  " 2>/dev/null) || { warn "cannot reach $mon"; return; }

  # pod IP -> name, to label NATS connections
  declare -A ipname
  while read -r n ip; do [[ -n "$ip" ]] && ipname[$ip]=$n; done < <(
    k get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{"\n"}{end}')

  printf '\033[1m%s\033[0m   ns=%s  every %ss  (Ctrl-C to quit)\n' "NATS / ClickHouse monitor  $(date '+%F %T')" "$NS" "$INTERVAL"

  bold "NATS server"
  while IFS=$'\t' read -r tag ver up conns subs inm outm inb outb slow mem; do
    [[ $tag == V ]] || continue
    printf '  version %-8s uptime %-10s connections %-4s subscriptions %-5s mem %sMB\n' "$ver" "$up" "$conns" "$subs" "$mem"
    local rin rout; rate in "$inm"; rin=$RATE; rate out "$outm"; rout=$RATE
    printf '  msgs in  %-10s (%s/s)   msgs out %-10s (%s/s)   slow consumers %s\n' \
      "$inm" "$rin" "$outm" "$rout" "$slow"
    if (( slow > 0 )); then warn "slow consumers > 0: a subscriber is not keeping up"; fi
  done <<<"$raw"

  bold "Client connections"
  printf '  %-45s %-28s %10s %10s %8s\n' CLIENT SUBJECTS IN_MSGS OUT_MSGS PENDING
  while IFS=$'\t' read -r tag ip name subs inm outm pend; do
    [[ $tag == N ]] || continue
    local who="${ipname[$ip]:-$ip}"; [[ "$name" != "-" ]] && who="$who ($name)"
    printf '  %-45s %-28s %10s %10s %8s\n' "${who:0:45}" "${subs:0:28}" "$inm" "$outm" "$pend"
  done <<<"$raw"

  # Is ClickHouse actually reading the JetStream consumer, or using core NATS?
  local ch_mode
  ch_mode=$(ch -q "SELECT if(engine_full LIKE '%nats_stream%', 'jetstream', 'core') FROM system.tables
                   WHERE database='$DB' AND name='events_queue'" 2>/dev/null || true)

  bold "JetStream"
  if grep -q '^S' <<<"$raw"; then
    while IFS=$'\t' read -r tag a b c d e f; do
      case $tag in
        S) printf '  stream   %-14s msgs %-8s bytes %-10s seq %s..%s\n' "$a" "$b" "$c" "$d" "$e" ;;
        C) printf '  consumer %-14s pending %-6s ack_pending %-5s redelivered %-5s waiting_pulls %-3s at seq %s\n' "$a" "$b" "$c" "$d" "$e" "$f"
           if [[ "$ch_mode" != jetstream ]]; then
             echo "           (not read: ClickHouse is in '${ch_mode:-no}' mode, so 'pending' just grows; the stream still keeps $MAX_AGE of history)"
           elif (( b > 1000 )); then warn "consumer $a is $b messages behind"; fi ;;
      esac
    done <<<"$raw"
  else
    echo "  (no streams -- JetStream disabled or not set up)"
  fi

  bold "ClickHouse ingest ($DB.events)"
  printf '  %-45s %-10s %10s %8s  %s\n' POD CONSUMER ROWS ROWS/S LATEST_TS
  local p line
  for p in $(ch_pods); do
    line=$(ch_in "$p" -q "
      SELECT
        (SELECT if(engine_full LIKE '%nats_stream%', 'jetstream', 'core') FROM system.tables WHERE database='$DB' AND name='events_queue'),
        count(), max(ts)
      FROM $DB.events FORMAT TSV" 2>/dev/null) || line=$'missing\t0\t-'
    IFS=$'\t' read -r mode rows latest <<<"$line"
    rate "ch.$p" "$rows"
    printf '  %-45s %-10s %10s %8s  %s\n' "$p" "${mode:-none}" "$rows" "$RATE" "$latest"
  done

  bold "Recent NATS errors in ClickHouse logs (last $((INTERVAL * 2))s)"
  local errs=""
  for p in $(ch_pods); do
    errs+=$(k logs "$p" -c clickhouse --since="$((INTERVAL * 2))s" 2>/dev/null \
      | grep -i nats | grep -iE 'error|exception|fail|cannot' | tail -2 | sed "s|^|  $p: |" || true)
  done
  if [[ -n "$errs" ]]; then printf '\033[0;31m%s\033[0m\n' "$errs"; else echo "  none"; fi
}

cmd_status()  { need_nats; snapshot; }
cmd_monitor() {
  need_nats
  # snapshot runs in this shell (not a $(...) subshell) so rate() keeps its
  # previous values between refreshes; buffer to a file to avoid flicker.
  local buf; buf=$(mktemp); trap 'rm -f "$buf"; printf "\n"; exit 0' INT TERM
  while :; do
    snapshot >"$buf" 2>&1 || true
    printf '\033[H\033[2J'; cat "$buf"
    sleep "$INTERVAL"
  done
}

# --- teardown ------------------------------------------------------------------
cmd_teardown() {
  local all=0; [[ "${1:-}" == --all ]] && all=1
  need_ch
  if (( all )); then
    warn "This drops database $DB (all ingested data), stream $STREAM, the $NATS_RELEASE Helm release and its JetStream volume."
  else
    warn "This drops $DB.events_mv and $DB.events_queue (ingestion stops; $DB.events data is kept)."
  fi
  confirm "Continue?" || die "aborted"
  ch -n <<SQL
DROP VIEW  IF EXISTS $DB.events_mv    ON CLUSTER $CLUSTER SYNC;
DROP TABLE IF EXISTS $DB.events_queue ON CLUSTER $CLUSTER SYNC;
SQL
  ok "consumer tables dropped"
  (( all )) || return 0
  ch -q "DROP DATABASE IF EXISTS $DB ON CLUSTER $CLUSTER SYNC" >/dev/null && ok "database $DB dropped"
  helm uninstall "$NATS_RELEASE" -n "$NS" --wait && ok "release $NATS_RELEASE removed"
  k delete pvc -l "app.kubernetes.io/instance=$NATS_RELEASE" --ignore-not-found && ok "JetStream volume removed"
}

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  setup)     shift; cmd_setup "$@" ;;
  configure) shift; cmd_configure "$@" ;;
  monitor)   shift; cmd_monitor "$@" ;;
  status)    shift; cmd_status "$@" ;;
  test)      shift; cmd_test "$@" ;;
  teardown)  shift; cmd_teardown "$@" ;;
  -y|--yes)  shift; YES=1 "$0" "$@" ;;
  *)         usage; exit 1 ;;
esac
