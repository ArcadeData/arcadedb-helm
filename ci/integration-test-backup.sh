#!/usr/bin/env bash
# Backups to S3 and the restore Job (issue #82), end to end.
#
# Needs an ALREADY INSTALLED release on the jvm flavor with the backup CronJob
# pointed at the store of ci/backup-s3-store.yaml (applied and its bucket made),
# as .github/workflows/integration-reusable.yml installs it with backupTest:
#   kubectl create secret generic arcadedb-s3 \
#     --from-literal=AWS_ACCESS_KEY_ID=admin --from-literal=AWS_SECRET_ACCESS_KEY=ci-secret-key
#   helm install test-arcadedb charts/arcadedb ... \
#     --set backup.cronJob.enabled=true --set backup.s3.bucket=arcadedb-backups \
#     --set backup.s3.endpoint=http://versitygw.s3:7070 --set backup.s3.region=us-east-1 \
#     --set backup.s3.credentials.secret.name=arcadedb-s3 \
#     --set backup.uploader.intervalSeconds=5 --set backup.cronJob.uploadTimeoutSeconds=60 \
#     --set 'arcadedb.extraCommands={-Darcadedb.server.mode=production,-Darcadedb.server.restoreImportAllowLocalUrls=true}'
# (the server refuses to restore from a private address, such as an in-cluster
# store, without restoreImportAllowLocalUrls).
#
#   1. a database with records is backed up by a Job made from the CronJob, which
#      succeeds, and the archive is in the bucket; on HA, also through a follower,
#      which forwards the backup to the leader;
#   2. a Job that cannot read the bucket (wrong secret key) fails, and so does one
#      backing up a database that does not exist;
#   3. helm upgrade with restore.* restores the archive into a new database, every
#      pod reads the records back, and restore.enabled=false removes the Job.
# It upgrades the release, so it is not idempotent. No local ports are used.
set -euo pipefail

RELEASE=${RELEASE:-test-arcadedb}              # the StatefulSet (chart fullname)
HELM_RELEASE=${HELM_RELEASE:-$RELEASE}          # the helm release
NAMESPACE=${NAMESPACE:-default}
CHART=${CHART:-charts/arcadedb}
REPLICAS=${REPLICAS:-3}
BUCKET=${BUCKET:-arcadedb-backups}
# backup.s3.prefix, which defaults to the helm release name.
PREFIX=${PREFIX:-$HELM_RELEASE}
DB=backuptest
RESTORED=backuprestored
TIMEOUT=${TIMEOUT:-300}

k() { kubectl -n "$NAMESPACE" "$@"; }
die() {
  echo "ERROR: $*"
  k get pods,jobs -o wide || true
  for j in $(k get jobs -o name 2>/dev/null); do echo "--- $j"; k logs "$j" --tail=30 || true; done
  k logs "${RELEASE}-0" -c backup-uploader --tail=30 || true
  exit 1
}

# api <ordinal> <path> [body]: GET, or POST with a body, on the pod's own HTTP port.
api() {
  local pod="${RELEASE}-$1" path=$2 body=${3-}
  if (( $# > 2 )); then
    k exec "$pod" -c arcadedb -- sh -c 'wget -q -T 60 -O - --header "Authorization: Basic $(printf "root:%s" "$rootPassword" | base64 | tr -d "\n")" --header "Content-Type: application/json" --post-data "$2" "http://127.0.0.1:2480$1"' sh "$path" "$body"
  else
    k exec "$pod" -c arcadedb -- sh -c 'wget -q -T 60 -O - --header "Authorization: Basic $(printf "root:%s" "$rootPassword" | base64 | tr -d "\n")" "http://127.0.0.1:2480$1"' sh "$path"
  fi
}
sql() { api "$1" "/api/v1/command/$2" "$(jq -nc --arg c "$3" '{language:"sql",command:$c}')"; }
names() { sql "$1" "$2" 'select name from Item order by name' | jq -r '[.result[].name] | join(",")'; }

# job_from_cron <name> [jq filter on the Job]: a Job made from the CronJob.
job_from_cron() {
  k create job "$1" --from="cronjob/${RELEASE}-backup" --dry-run=client -o json |
    jq "${2:-.}" | k apply -f - >/dev/null
}
# wait_job <name> complete|failed
wait_job() {
  local deadline=$(( SECONDS + TIMEOUT )) s f
  while (( SECONDS < deadline )); do
    s=$(k get job "$1" -o jsonpath='{.status.succeeded}'); f=$(k get job "$1" -o jsonpath='{.status.failed}')
    if [[ "${s:-0}" -gt 0 ]]; then [[ "$2" == complete ]] && return 0 || die "Job $1 succeeded, expected it to fail"; fi
    if [[ "${f:-0}" -gt 0 ]]; then [[ "$2" == failed ]] && return 0 || die "Job $1 failed: $(k logs "job/$1" --tail=20)"; fi
    sleep 3
  done
  die "Job $1 did not finish in ${TIMEOUT}s"
}
# s3 <args...>: the aws CLI against the test store, from a throwaway pod. Not `kubectl run --rm -i`: when the
# image is already on the node the container can exit before the attach, and its output is lost. The pod runs
# to completion first, then its log is read, and the CLI's own exit status is returned.
s3() {
  local pod="s3-$RANDOM" phase deadline=$(( SECONDS + TIMEOUT ))
  k run "$pod" --restart=Never --image=amazon/aws-cli:2.44.3 \
    --env=AWS_ACCESS_KEY_ID=admin --env=AWS_SECRET_ACCESS_KEY=ci-secret-key \
    --env=AWS_REGION=us-east-1 --env=AWS_ENDPOINT_URL=http://versitygw.s3:7070 -- "$@" >/dev/null
  while :; do
    phase=$(k get pod "$pod" -o jsonpath='{.status.phase}')
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    (( SECONDS < deadline )) || { k delete pod "$pod" --wait=false >/dev/null; die "s3 $*: pod did not finish in ${TIMEOUT}s"; }
    sleep 1
  done
  k logs "$pod"
  k delete pod "$pod" --wait=false >/dev/null
  [[ "$phase" == Succeeded ]]
}

echo "==> 1. a backup Job ships the archive to the bucket"
api 0 /api/v1/server '{"command":"create database '"$DB"'"}' >/dev/null || die "cannot create $DB"
sql 0 "$DB" 'create document type Item' >/dev/null
for n in alpha beta gamma; do sql 0 "$DB" "insert into Item set name = '$n'" >/dev/null; done
[[ "$(names 0 "$DB")" == "alpha,beta,gamma" ]] || die "records not written: $(names 0 "$DB")"

job_from_cron backup-ok
wait_job backup-ok complete
k logs job/backup-ok
key=$(k logs job/backup-ok | sed -n "s#^backup: $DB: s3://$BUCKET/##p")
[[ "$key" == "$PREFIX/$DB/$DB-backup-"*.zip ]] || die "unexpected object key '$key'"
listing=$(s3 s3 ls "s3://$BUCKET/$PREFIX/$DB/") || die "cannot list s3://$BUCKET/$PREFIX/$DB/: $listing"
[[ "$listing" == *"${key##*/}"* ]] || die "$key is not in the bucket; listing: $listing"
echo "    s3://$BUCKET/$key"

if (( REPLICAS > 1 )); then
  # The server forwards trigger backup to the leader; make sure a follower does.
  leader=$(api 0 /api/v1/cluster | jq -r '.leaderId // empty' | sed -nE "s/^${RELEASE}-([0-9]+)\..*/\1/p")
  [[ -n "$leader" ]] || die "no leader"
  follower=$(( (leader + 1) % REPLICAS ))
  job_from_cron backup-via-follower "(.spec.template.spec.containers[0].args[2]) = \"http://${RELEASE}-${follower}.${RELEASE}:2480\""
  wait_job backup-via-follower complete
  k logs job/backup-via-follower | grep -q "^backup: $DB: s3://$BUCKET/$PREFIX/$DB/" || die "no archive through follower $follower"
  echo "    through follower pod $follower (leader is pod $leader): $(k logs job/backup-via-follower | sed -n "s#^backup: $DB: ##p")"
fi

echo "==> 2. a backup Job fails when it cannot see the upload, or the backup fails"
job_from_cron backup-bad-key '(.spec.template.spec.containers[0].env) |= map(
  if .name == "AWS_SECRET_ACCESS_KEY" then {name: .name, value: "wrong"} else . end)'
wait_job backup-bad-key failed
k logs job/backup-bad-key | grep -q 'was not uploaded within' || die "no upload failure in the log"
job_from_cron backup-no-db '(.spec.template.spec.containers[0].args) += ["nosuchdb"]'
wait_job backup-no-db failed
k logs job/backup-no-db | grep -q 'FAILED: trigger backup nosuchdb' || die "no trigger failure in the log"
echo "    both failed, as expected"

echo "==> 3. the restore Job restores the archive into a new database"
helm upgrade "$HELM_RELEASE" "$CHART" -n "$NAMESPACE" --reuse-values \
  --set restore.enabled=true --set restore.database="$RESTORED" --set-string restore.source="$key" --wait --timeout 5m >/dev/null
job=$(k get jobs -l app.kubernetes.io/component=restore -o jsonpath='{.items[0].metadata.name}')
[[ -n "$job" ]] || die "no restore Job"
wait_job "$job" complete
k logs "job/$job"
for (( i=0; i<REPLICAS; i++ )); do
  deadline=$(( SECONDS + TIMEOUT ))
  until [[ "$(names "$i" "$RESTORED" 2>/dev/null || true)" == "alpha,beta,gamma" ]]; do
    (( SECONDS < deadline )) || die "pod $i reads '$(names "$i" "$RESTORED" 2>&1 || true)' from $RESTORED"
    sleep 3
  done
  echo "    pod $i reads alpha,beta,gamma from $RESTORED"
done

helm upgrade "$HELM_RELEASE" "$CHART" -n "$NAMESPACE" --reuse-values --set restore.enabled=false --wait --timeout 5m >/dev/null
k get job "$job" >/dev/null 2>&1 && die "the restore Job is still there after restore.enabled=false"
echo "    restore Job removed"
echo "Backup and restore suite passed."
