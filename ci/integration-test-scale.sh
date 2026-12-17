#!/usr/bin/env bash
# Scales a running HA release up and down under write load (issue #81).
#
# Needs an ALREADY INSTALLED 3-replica release on the jvm flavor with persistence
# on (the defaults), as installed by .github/workflows/integration-reusable.yml.
# It upgrades, scales and restarts that release, so it is not idempotent.
# Everything runs through kubectl exec: no local ports are used.
set -euo pipefail

RELEASE=${RELEASE:-test-arcadedb}
NAMESPACE=${NAMESPACE:-default}
CHART=${CHART:-charts/arcadedb}
DB=scaletest
TIMEOUT=${TIMEOUT:-420}
WORK="$(mktemp -d)"
WRITER_PID=""
cleanup() { [[ -z "$WRITER_PID" ]] || kill "$WRITER_PID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

k() { kubectl -n "$NAMESPACE" "$@"; }
die() {
  echo "ERROR: $*"
  k get pods -o wide || true
  k logs "${RELEASE}-0" --tail=40 || true
  exit 1
}

# api <ordinal> <path> [body]: GET, or POST with a body, on the pod's own HTTP port.
api() {
  local pod="${RELEASE}-$1" path=$2 body=${3-}
  if (( $# > 2 )); then
    k exec "$pod" -c arcadedb -- sh -c 'wget -q -T 30 -O - --header "Authorization: Basic $(printf "root:%s" "$rootPassword" | base64 | tr -d "\n")" --header "Content-Type: application/json" --post-data "$2" "http://127.0.0.1:2480$1"' sh "$path" "$body"
  else
    k exec "$pod" -c arcadedb -- sh -c 'wget -q -T 30 -O - --header "Authorization: Basic $(printf "root:%s" "$rootPassword" | base64 | tr -d "\n")" "http://127.0.0.1:2480$1"' sh "$path"
  fi
}
sql() { api "$1" "/api/v1/command/$DB" "$(jq -nc --arg c "$2" '{language:"sql",command:$c}')"; }
count() { sql "$1" 'select count(*) as c from Item' | jq -r '.result[0].c'; }
leader() { api 0 /api/v1/cluster | jq -r '.leaderId // empty' | sed -nE "s/^${RELEASE}-([0-9]+)\..*/\1/p"; }
# voters <ordinal>: the ordinals in the Raft configuration, as that pod sees it.
voters() {
  api "$1" /api/v1/cluster | jq -r '[.peers[] | select(.role != "NOT_IN_CONFIGURATION") | .id
    | capture("-(?<n>[0-9]+)\\.").n | tonumber] | sort | map(tostring) | join(" ")'
}
uids() { local i; for i in "$@"; do k get pod "${RELEASE}-$i" -o jsonpath='{.metadata.uid}{" "}'; done; }

# settle: all pods are ready, plus time for a late disruption to show in the writer.
settle() { k rollout status "statefulset/$RELEASE" --timeout="${TIMEOUT}s" >/dev/null || die "rollout did not finish"; sleep 10; }

# wait_cluster <n>: pods 0..n-1 are ready, see exactly each other as voters, and
# hold the same number of records. Stop the writer first: counts are read pod by pod.
wait_cluster() {
  local n=$1 want deadline=$(( SECONDS + TIMEOUT )) i ok v c first
  want=$(seq -s ' ' 0 $(( n - 1 )) | sed 's/ *$//')
  k rollout status "statefulset/$RELEASE" --timeout="${TIMEOUT}s" >/dev/null || die "rollout did not finish"
  while true; do
    ok=1; first=""
    for (( i=0; i<n; i++ )); do
      v=$(voters "$i" 2>/dev/null || true); c=$(count "$i" 2>/dev/null || true)
      [[ -n "$first" ]] || first=$c
      [[ "$v" == "$want" && -n "$c" && "$c" == "$first" ]] || { ok=0; break; }
    done
    (( ok )) && [[ -n "$(leader || true)" ]] && { echo "    voters: $want; $first records on every pod"; return 0; }
    (( SECONDS < deadline )) || die "pod-$i sees voters '${v}' (expected '${want}') and ${c:-no} records (pod-0: ${first:-none})"
    sleep 3
  done
}

ACKED=0
writer_start() {
  : > "$WORK/writes"
  k exec "${RELEASE}-0" -c arcadedb -- sh -c '
    auth="Authorization: Basic $(printf "root:%s" "$rootPassword" | base64 | tr -d "\n")"
    while true; do
      if wget -q -T 5 -O /dev/null --header "$auth" --header "Content-Type: application/json" \
        --post-data "{\"language\":\"sql\",\"command\":\"insert into Item set src = 1\"}" \
        "http://$1-http:2480/api/v1/command/$2"; then echo "ok $(date +%s)"; else echo "fail $(date +%s)"; fi
      sleep 0.3
    done' sh "$RELEASE" "$DB" > "$WORK/writes" 2>/dev/null &
  WRITER_PID=$!
  sleep 3
}
# writer_stop <max gap in seconds>
writer_stop() {
  local ok failed gap
  k exec "${RELEASE}-0" -c arcadedb -- pkill -f 'insert into Item set src = 1' || true
  wait "$WRITER_PID" 2>/dev/null || true; WRITER_PID=""
  ok=$(grep -c '^ok' "$WORK/writes" || true); failed=$(grep -c '^fail' "$WORK/writes" || true)
  gap=$(awk '$1=="ok"{if(l&&$2-l>g)g=$2-l;l=$2} END{print g+0}' "$WORK/writes")
  ACKED=$(( ACKED + ok ))
  echo "    writes: $ok acknowledged, $failed failed, longest gap ${gap}s"
  (( ok > 0 )) || die "no write succeeded"
  (( gap <= $1 )) || die "writes stopped for ${gap}s (limit $1s)"
}
assert_no_loss() {
  local c; c=$(count 0)
  (( c >= ACKED )) || die "$ACKED writes were acknowledged but only $c records exist"
}
upgrade() { helm upgrade "$RELEASE" "$CHART" -n "$NAMESPACE" --reuse-values "$@" --timeout "${TIMEOUT}s" --wait >/dev/null; }

echo "==> [1/7] Three voters, test database"
deadline=$(( SECONDS + 120 ))
until [[ -n "$(leader || true)" ]]; do (( SECONDS < deadline )) || die "no leader"; sleep 2; done
api 0 /api/v1/server "{\"command\":\"create database $DB\"}" >/dev/null
until sql 0 'create document type Item' >/dev/null 2>&1; do (( SECONDS < deadline )) || die "cannot create the type"; sleep 2; done
wait_cluster 3

echo "==> [2/7] helm upgrade 3 -> 5 with ha.initialReplicas=3: no existing pod restarts"
BEFORE=$(uids 0 1 2)
writer_start
upgrade --set replicaCount=5 --set arcadedb.ha.initialReplicas=3
settle
writer_stop 15
wait_cluster 5
[[ "$(uids 0 1 2)" == "$BEFORE" ]] || die "an existing pod was replaced by the scale-up"
assert_no_loss

echo "==> [3/7] Deleting a pod and a rolling restart keep every voter"
: > "$WORK/samples"
# Only views of a pod that knows the leader count: one that has just started reports
# the configured server list for a moment, before it has read the Raft configuration.
( while true; do
    for p in 0 1; do
      if [[ -n "$(api "$p" /api/v1/cluster 2>/dev/null | jq -r '.leaderId // empty')" ]]; then
        voters "$p" 2>/dev/null && break
      fi
    done
    sleep 1
  done ) >> "$WORK/samples" &
SAMPLER=$!
k delete pod "${RELEASE}-4" >/dev/null
wait_cluster 5
k rollout restart "statefulset/$RELEASE" >/dev/null
wait_cluster 5
kill "$SAMPLER" 2>/dev/null || true; wait "$SAMPLER" 2>/dev/null || true
grep -q '^0 1 2 3 4$' "$WORK/samples" || die "the voter list was never sampled"
! grep -vx '0 1 2 3 4' "$WORK/samples" | grep -q . || die "a restarted pod left the Raft group: $(sort "$WORK/samples" | uniq -c)"
assert_no_loss

echo "==> [4/7] helm upgrade 5 -> 3 with pod-4 as the leader: the removed pods stop voting"
PEER=$(api 0 /api/v1/cluster | jq -r --arg p "${RELEASE}-4." '.peers[].id | select(startswith($p))')
# Setup, not the behaviour under test: on 26.12.1 a transfer right after a rolling
# restart can time out and leave the cluster without a leader for up to a minute.
deadline=$(( SECONDS + 240 ))
until [[ "$(leader 2>/dev/null || true)" == 4 ]]; do
  (( SECONDS < deadline )) || die "pod-4 did not become the leader"
  L=$(leader 2>/dev/null || true)
  if [[ -n "$L" ]] && ! api "$L" /api/v1/cluster/leader "{\"peerId\":\"$PEER\"}" >/dev/null 2>&1; then
    echo "    leadership transfer from pod-$L to pod-4 failed, retrying"
  fi
  sleep 3
done
wait_cluster 5
BEFORE=$(uids 0 1 2)
writer_start
upgrade --set replicaCount=3
k wait --for=delete "pod/${RELEASE}-3" "pod/${RELEASE}-4" --timeout=200s >/dev/null || die "the removed pods did not stop"
settle
writer_stop 30
wait_cluster 3
[[ "$(uids 0 1 2)" == "$BEFORE" ]] || die "a remaining pod was replaced by the scale-down"
assert_no_loss

echo "==> [5/7] The shrunk cluster still accepts writes with one pod down"
L=$(leader); for F in 1 2; do [[ "$F" == "$L" ]] || break; done
writer_start
k delete pod "${RELEASE}-$F" >/dev/null
settle
writer_stop 15
wait_cluster 3
assert_no_loss

echo "==> [6/7] kubectl scale 3 -> 1 -> 3: one voter, then three, with the old volumes"
k scale "statefulset/$RELEASE" --replicas=1 >/dev/null
k wait --for=delete "pod/${RELEASE}-1" "pod/${RELEASE}-2" --timeout=200s >/dev/null || die "the removed pods did not stop"
wait_cluster 1
sql 0 'insert into Item set src = 2' >/dev/null || die "the single remaining voter refuses writes"
k scale "statefulset/$RELEASE" --replicas=3 >/dev/null
wait_cluster 3

echo "==> [7/7] Scaling to zero is a stop, not a leave"
k scale "statefulset/$RELEASE" --replicas=0 >/dev/null
k wait --for=delete "pod/${RELEASE}-0" "pod/${RELEASE}-1" "pod/${RELEASE}-2" --timeout=200s >/dev/null || die "the pods did not stop"
k scale "statefulset/$RELEASE" --replicas=3 >/dev/null
wait_cluster 3
assert_no_loss

echo "==> All scaling checks passed."
