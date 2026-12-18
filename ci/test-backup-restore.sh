#!/usr/bin/env bash
# Runs charts/arcadedb/files/backup-restore.sh (issue #82) with stub curl (the
# ArcadeDB server), aws (S3) and sleep commands, and checks its three modes:
#   upload  - ships each complete *.zip once, skips .partial files, retries failures;
#   backup  - triggers a backup per database and waits for the object, exiting
#             non-zero on any failure;
#   restore - presigns the source and runs `restore database`.
# Secrets must never be process arguments.
#
# Runs the script with every POSIX shell found among sh, dash and busybox sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/charts/arcadedb/files/backup-restore.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT does not exist"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/creds-token" "$WORK/creds-password" "$WORK/tmp"
printf 'the-cluster-token\n' > "$WORK/creds-token/clusterToken"
printf 'root-pass' > "$WORK/creds-token/rootPassword"
printf 'p:w "d' > "$WORK/creds-password/rootPassword"

# curl: logs its arguments (one per line), stdin and the header file it was given.
cat > "$WORK/bin/curl" <<'STUB'
#!/bin/sh
n=$(cat "$STUB_DIR/curl.n" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$STUB_DIR/curl.n"
printf '%s\n' "$@" > "$STUB_DIR/curl.$n.args"
prev=""; for a in "$@"; do
  case "$prev" in -H) case "$a" in @*) cat "${a#@}" > "$STUB_DIR/curl.$n.headers" ;; esac ;; esac
  case "$a" in @-) cat > "$STUB_DIR/curl.$n.in" ;; esac
  prev="$a"
done
for a in "$@"; do url="$a"; done
case "$url" in
  */api/v1/ready) [ -z "${READY_FAIL:-}" ] || exit 22 ;;
  */api/v1/databases) answer="${DATABASES_ANSWER:-}"
    [ -n "$answer" ] || answer='{"user":"root","result":["Universe","Orders"],"version":"26.12.1"}'
    printf '%s' "$answer" ;;
  */api/v1/server)
    body=$(cat "$STUB_DIR/curl.$n.in")
    case "$body" in
      *'trigger backup Broken'*) echo '{"error":"backup failed"}'; exit 22 ;;
      *'trigger backup '*) db=${body#*trigger backup }; db=${db%%\"*}
        printf '{"result":"ok","backupFile":"%s-backup-20261218-020000123.zip"}' "$db" ;;
      *'restore database'*) [ -z "${RESTORE_FAIL:-}" ] || { echo '{"error":"Database already exists"}'; exit 22; }
        echo '{"result":"ok"}' ;;
    esac ;;
esac
STUB
# aws: logs every call; head-object answers from $STUB_DIR/s3, cp copies there.
cat > "$WORK/bin/aws" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_DIR/aws.log"
case "$1 $2" in
  "s3 cp")
    [ -z "${UPLOAD_FAIL:-}" ] || { echo "upload failed: AccessDenied" >&2; exit 1; }
    for a in "$@"; do src="$dst"; dst="$a"; done
    key=${dst#s3://}; mkdir -p "$STUB_DIR/s3/${key%/*}"; cp "$src" "$STUB_DIR/s3/$key" ;;
  "s3api head-object")
    [ -f "$STUB_DIR/s3/$4/$6" ] || { echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2; exit 254; } ;;
  "s3 presign") echo "https://s3.example/${3#s3://}?X-Amz-Signature=abc&X-Amz-Expires=$5" ;;
esac
STUB
chmod +x "$WORK"/bin/*
export STUB_DIR="$WORK"
# sleep is a function: busybox sh prefers its own applet over PATH. In upload mode the
# second sleep ends the loop the way Kubernetes does, with SIGTERM.
STUBS='sleep() { n=$(cat "$STUB_DIR/sleep.n" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$STUB_DIR/sleep.n"
  if [ -n "${SLEEP_UPLOADS:-}" ] && [ "$n" -eq 1 ]; then mkdir -p "$SLEEP_UPLOADS/late"; : > "$SLEEP_UPLOADS/late/late.zip"; fi
  [ "$n" -lt "${MAX_SLEEPS:-1000}" ] || kill -TERM $$; }'

FAILURES=0
fail() { echo "FAIL [$SH] $CASE: $*"; FAILURES=$((FAILURES + 1)); }

reset() {
  CASE="$1"
  rm -rf "$WORK"/curl.* "$WORK/aws.log" "$WORK/sleep.n" "$WORK/s3" "$WORK/out.log" "$WORK/state"
  mkdir -p "$WORK/s3"
}
run() {   # run <expected exit: 0|nonzero> <args...>
  expected="$1"; shift
  set +e
  PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" $SH -c "$STUBS
$(cat "$SCRIPT")" backup-restore "$@" > "$WORK/out.log" 2>&1
  rc=$?
  set -e
  if [ "$expected" = 0 ] && [ "$rc" -ne 0 ]; then fail "exited $rc: $(cat "$WORK/out.log")"; fi
  if [ "$expected" != 0 ] && [ "$rc" -eq 0 ]; then fail "exited 0, expected a failure: $(cat "$WORK/out.log")"; fi
  return 0
}
no_secret_in_args() {
  ! grep -q -e 'the-cluster-token' -e 'root-pass' -e 'p:w' -e "$(printf 'root:p:w "d' | base64)" "$WORK"/curl.*.args 2>/dev/null ||
    fail "a secret is on the curl command line"
  ! grep -q -e 'the-cluster-token' -e 'root-pass' "$WORK/aws.log" 2>/dev/null || fail "a secret is on the aws command line"
  [ -z "$(ls "$WORK/tmp")" ] || fail "the header file was left behind: $(ls "$WORK/tmp")"
}

SHELLS=()
for s in sh dash; do
  command -v "$s" >/dev/null 2>&1 && SHELLS+=("$s")
done
command -v busybox >/dev/null 2>&1 && SHELLS+=("busybox sh")

for SH in "${SHELLS[@]}"; do
  # --- upload ---------------------------------------------------------------
  reset "upload ships complete archives once and skips partial ones"
  B="$WORK/backups"; rm -rf "$B"; mkdir -p "$B/Universe" "$B/Orders"
  : > "$B/Universe/Universe-backup-1.zip"; : > "$B/Orders/Orders-backup-1.zip"
  : > "$B/Universe/Universe-backup-2.zip.partial"; : > "$B/stray.zip"
  MAX_SLEEPS=3 SLEEP_UPLOADS="$B" run 0 upload "$B" s3://bkt/rel 30 "$WORK/state"
  [ -f "$WORK/s3/bkt/rel/Universe/Universe-backup-1.zip" ] || fail "Universe archive not uploaded: $(cat "$WORK/out.log")"
  [ -f "$WORK/s3/bkt/rel/Orders/Orders-backup-1.zip" ] || fail "Orders archive not uploaded"
  [ -f "$WORK/s3/bkt/rel/late/late.zip" ] || fail "an archive written after the first scan was not uploaded"
  [ ! -e "$WORK/s3/bkt/rel/Universe/Universe-backup-2.zip.partial" ] || fail "a .partial archive was uploaded"
  [ ! -e "$WORK/s3/bkt/rel/stray.zip" ] || fail "a file outside a database folder was uploaded"
  [ "$(grep -c '^s3 cp' "$WORK/aws.log")" -eq 3 ] || fail "expected 3 uploads over 3 scans: $(cat "$WORK/aws.log")"

  reset "upload keeps going and retries after a failed upload"
  rm -rf "$B"; mkdir -p "$B/Universe"; : > "$B/Universe/Universe-backup-1.zip"
  UPLOAD_FAIL=1 MAX_SLEEPS=2 run 0 upload "$B" s3://bkt/rel 30 "$WORK/state"
  [ "$(grep -c '^s3 cp' "$WORK/aws.log")" -eq 2 ] || fail "a failed upload was not retried on the next scan"
  grep -q 'could not upload' "$WORK/out.log" || fail "a failed upload was not logged"

  # --- backup ---------------------------------------------------------------
  reset "backup of every database, with the root password even when a cluster token is mounted"
  mkdir -p "$WORK/s3/bkt/rel/Universe" "$WORK/s3/bkt/rel/Orders"
  : > "$WORK/s3/bkt/rel/Universe/Universe-backup-20261218-020000123.zip"
  : > "$WORK/s3/bkt/rel/Orders/Orders-backup-20261218-020000123.zip"
  run 0 backup http://svc:2480 "$WORK/creds-token" bkt rel 60
  grep -qx 'http://svc:2480/api/v1/databases' "$WORK/curl.2.args" || fail "did not list the databases"
  # A follower forwarding the command to the leader refuses the cluster token.
  grep -qx "Authorization: Basic $(printf 'root:root-pass' | base64)" "$WORK/curl.2.headers" || fail "basic auth not sent"
  ! grep -q 'Cluster-Token' "$WORK/curl.2.headers" || fail "the cluster token was sent"
  grep -qx '{"command":"trigger backup Universe"}' "$WORK/curl.3.in" || fail "Universe not triggered: $(cat "$WORK/curl.3.in")"
  grep -qx '{"command":"trigger backup Orders"}' "$WORK/curl.4.in" || fail "Orders not triggered"
  grep -q -- '--fail-with-body' "$WORK/curl.3.args" || fail "HTTP errors would not fail curl"
  grep -q 'head-object --bucket bkt --key rel/Orders/Orders-backup-20261218-020000123.zip' "$WORK/aws.log" ||
    fail "did not check the uploaded object: $(cat "$WORK/aws.log")"
  no_secret_in_args

  reset "backup of the listed databases, with the root password"
  mkdir -p "$WORK/s3/bkt/Orders"; : > "$WORK/s3/bkt/Orders/Orders-backup-20261218-020000123.zip"
  run 0 backup http://svc:2480 "$WORK/creds-password" bkt "" 60 Orders
  grep -qx "Authorization: Basic $(printf 'root:p:w "d' | base64)" "$WORK/curl.2.headers" || fail "basic auth not sent"
  [ ! -e "$WORK/curl.3.args" ] || fail "ran more than one backup"
  grep -q -- '--key Orders/Orders-backup' "$WORK/aws.log" || fail "an empty prefix must not start the key with /"
  no_secret_in_args

  reset "backup fails when the archive never reaches the bucket"
  run nonzero backup http://svc:2480 "$WORK/creds-token" bkt rel 10 Universe
  grep -q 'was not uploaded within 10 s' "$WORK/out.log" || fail "no upload timeout reported: $(cat "$WORK/out.log")"
  no_secret_in_args

  reset "backup fails when one database fails, after trying the others"
  mkdir -p "$WORK/s3/bkt/rel/Orders"; : > "$WORK/s3/bkt/rel/Orders/Orders-backup-20261218-020000123.zip"
  run nonzero backup http://svc:2480 "$WORK/creds-token" bkt rel 10 Broken Orders
  grep -q 'FAILED: trigger backup Broken' "$WORK/out.log" || fail "the failed database is not reported"
  grep -q 'Orders: s3://bkt/rel/Orders' "$WORK/out.log" || fail "the databases after a failure were not backed up"

  reset "backup fails when the server is not reachable"
  READY_FAIL=1 run nonzero backup http://svc:2480 "$WORK/creds-token" bkt rel 10 Universe
  [ "$(cat "$WORK/curl.n")" -gt 1 ] || fail "readiness was not retried"
  ! grep -q 'trigger backup' "$WORK"/curl.*.in 2>/dev/null || fail "triggered a backup on a server that is not ready"

  reset "backup with no database at all succeeds"
  DATABASES_ANSWER='{"result":[]}' run 0 backup http://svc:2480 "$WORK/creds-token" bkt rel 10
  grep -q 'no database to back up' "$WORK/out.log" || fail "no message for an empty server"

  reset "backup fails without credentials"
  run nonzero backup http://svc:2480 "$WORK/nowhere" bkt rel 10 Universe

  # --- restore --------------------------------------------------------------
  reset "restore presigns a bucket key and restores it into a new database"
  run 0 restore http://svc:2480 "$WORK/creds-token" bkt Restored rel/Universe/u.zip 600 3600
  grep -qx 's3 presign s3://bkt/rel/Universe/u.zip --expires-in 600' "$WORK/aws.log" || fail "wrong presign: $(cat "$WORK/aws.log")"
  grep -qx '{"command":"restore database Restored https://s3.example/bkt/rel/Universe/u.zip?X-Amz-Signature=abc&X-Amz-Expires=600"}' \
    "$WORK/curl.2.in" || fail "wrong restore command: $(cat "$WORK/curl.2.in")"
  grep -qx '3600' "$WORK/curl.2.args" || fail "restore timeout not passed to curl"
  ! grep -q 'X-Amz-Signature' "$WORK/curl.2.args" || fail "the presigned URL is on the command line"
  no_secret_in_args

  reset "restore presigns an s3:// URL in another bucket"
  run 0 restore http://svc:2480 "$WORK/creds-token" "" Restored s3://other/k.zip 600 3600
  grep -qx 's3 presign s3://other/k.zip --expires-in 600' "$WORK/aws.log" || fail "wrong presign: $(cat "$WORK/aws.log")"

  reset "restore passes an https URL through"
  run 0 restore http://svc:2480 "$WORK/creds-token" "" Restored https://h.example/u.zip 600 3600
  [ ! -e "$WORK/aws.log" ] || fail "presigned an https URL"
  grep -qx '{"command":"restore database Restored https://h.example/u.zip"}' "$WORK/curl.2.in" || fail "wrong restore command"

  reset "restore fails when the server refuses it"
  RESTORE_FAIL=1 run nonzero restore http://svc:2480 "$WORK/creds-token" bkt Restored rel/u.zip 600 3600
  grep -q 'Database already exists' "$WORK/out.log" || fail "the server's answer is not shown"
done

echo "Shells tested: ${SHELLS[*]}"
if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES failure(s)"
  exit 1
fi
echo "backup-restore.sh: all cases pass"
