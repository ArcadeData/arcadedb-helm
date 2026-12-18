# Backups to S3 and restores from it (issue #82). One script, three modes:
#
#   upload  <backup dir> <s3://bucket/prefix> <interval s> <state dir>
#     The backup-uploader container of every ArcadeDB pod. The server writes each
#     archive to <backup dir>/<database>/<name>.zip on the pod that took it (the
#     leader), under a .partial name renamed once complete, so a *.zip is always
#     whole. Every interval, each *.zip not uploaded yet goes to
#     <prefix>/<database>/<name>.zip. Never exits on a failed upload: the next
#     scan retries it, and the backup Job reports it.
#
#   backup  <server URL> <credentials dir> <bucket> <prefix> <timeout s> [database...]
#     The CronJob. Runs `trigger backup <database>` (the server forwards it to
#     the leader) for each database given, or every database, then waits up to
#     <timeout s> for the uploader to put the archive in the bucket.
#
#   restore <server URL> <credentials dir> <bucket> <database> <source> <URL expiry s> <timeout s>
#     The restore Job. Runs `restore database <database> <URL>`, the URL being
#     <source> itself (http, https) or a presigned GET URL for it (s3://bucket/key,
#     or a key in <bucket>). The leader downloads it and replicates the database.
#
# backup and restore exit non-zero on any failure, so the Job fails with them.
# S3 credentials and endpoint come from the AWS_* environment. The root password
# is read from a file and handed to curl in a header file, so no secret is ever
# a process argument.

log() { echo "$mode: $*"; }

# Header file for the ArcadeDB API, with the root password. Not the HA cluster
# token: a follower forwarding the command to the leader refuses it.
auth_headers() {
  umask 077
  headers="${TMPDIR:-/tmp}/arcadedb-headers.$$"
  trap 'rm -f "$headers"' EXIT
  password="$(cat "$credentials/rootPassword")" &&
    printf 'Authorization: Basic %s\n' "$(printf 'root:%s' "$password" | base64 | tr -d '\n')" > "$headers" ||
    { log "FAILED: cannot read the root password in $credentials"; exit 1; }
}

# wait_ready <timeout s>: the HTTP service answers /api/v1/ready on some pod.
wait_ready() {
  waited=0
  until curl -sf -o /dev/null --max-time 10 "$server/api/v1/ready"; do
    if [ "$waited" -ge "$1" ]; then
      log "FAILED: $server/api/v1/ready did not answer within $1 s"
      exit 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# server_command <command> <max time s>: POST /api/v1/server, prints the answer.
server_command() {
  printf '{"command":"%s"}' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')" |
    curl -sS --fail-with-body --max-time "$2" -H @"$headers" -H 'Content-Type: application/json' \
      --data-binary @- "$server/api/v1/server"
}

upload() {
  dir="$1"; dest="$2"; interval="$3"; state="$4"
  trap 'exit 0' TERM INT
  mkdir -p "$state" || exit 1
  log "shipping $dir/<database>/*.zip to $dest every $interval s"
  while :; do
    for file in "$dir"/*/*.zip; do
      [ -f "$file" ] || continue
      rel="${file#"$dir"/}"
      [ -e "$state/$rel" ] && continue
      if aws s3 cp --only-show-errors "$file" "$dest/$rel"; then
        mkdir -p "$state/${rel%/*}" && : > "$state/$rel"
        log "uploaded $dest/$rel"
      else
        log "could not upload $file, retrying in $interval s"
      fi
    done
    sleep "$interval" &
    wait $!
  done
}

backup() {
  bucket="$1"; prefix="$2"; timeout_s="$3"; shift 3
  auth_headers
  wait_ready 300
  if [ $# -eq 0 ]; then
    answer="$(curl -sS --fail-with-body --max-time 60 -H @"$headers" "$server/api/v1/databases")" ||
      { log "FAILED: cannot list the databases: $answer"; exit 1; }
    # {"result":["a","b"],...}: database names cannot hold quotes or commas
    set -- $(printf '%s' "$answer" | sed -n 's/.*"result" *: *\[\([^]]*\)\].*/\1/p' | tr -d '"' | tr ',' ' ')
    [ $# -gt 0 ] || { log "no database to back up"; exit 0; }
  fi

  failed=0
  for db in "$@"; do
    log "backing up $db"
    answer="$(server_command "trigger backup $db" 86400)" ||
      { log "FAILED: trigger backup $db: $answer"; failed=$((failed + 1)); continue; }
    file="$(printf '%s' "$answer" | sed -n 's/.*"backupFile" *: *"\([^"]*\)".*/\1/p')"
    file="${file##*/}"
    [ -n "$file" ] || { log "FAILED: trigger backup $db answered no backupFile: $answer"; failed=$((failed + 1)); continue; }

    key="${prefix:+$prefix/}$db/$file"
    waited=0
    until error="$(aws s3api head-object --bucket "$bucket" --key "$key" 2>&1 >/dev/null)"; do
      if [ "$waited" -ge "$timeout_s" ]; then
        log "FAILED: s3://$bucket/$key was not uploaded within $timeout_s s: $error"
        failed=$((failed + 1))
        continue 2
      fi
      sleep 5
      waited=$((waited + 5))
    done
    log "$db: s3://$bucket/$key"
  done

  if [ "$failed" -gt 0 ]; then
    log "FAILED: $failed of $# backups"
    exit 1
  fi
  log "done: $# backups"
}

restore() {
  bucket="$1"; database="$2"; source="$3"; expiry="$4"; timeout_s="$5"
  case "$source" in
    http://*|https://*) url="$source" ;;
    *)
      case "$source" in
        s3://*) object="$source" ;;
        *) object="s3://$bucket/${source#/}" ;;
      esac
      url="$(aws s3 presign "$object" --expires-in "$expiry")" ||
        { log "FAILED: cannot presign $object"; exit 1; }
      ;;
  esac
  auth_headers
  wait_ready 600
  log "restoring $source into the new database $database"
  answer="$(server_command "restore database $database $url" "$timeout_s")" ||
    { log "FAILED: $answer"; exit 1; }
  log "$answer"
}

mode="$1"; shift
case "$mode" in
  upload) upload "$@" ;;
  backup) server="$1"; credentials="$2"; shift 2; backup "$@" ;;
  restore) server="$1"; credentials="$2"; shift 2; restore "$@" ;;
  *) echo "usage: upload|backup|restore ..." >&2; exit 2 ;;
esac
