#!/usr/bin/env bash
# Runs the preStop script (charts/arcadedb/files/scale-down-leave.sh, issue #81)
# with stub openssl (the Kubernetes API) and wget (the ArcadeDB server) commands,
# and checks when it leaves the Raft group: only when the StatefulSet has been
# scaled below the pod's ordinal. Staying is the safe answer to everything else,
# because a pod that comes back must still be a member.
#
# Runs the script with every POSIX shell found among sh, dash and busybox sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/charts/arcadedb/files/scale-down-leave.sh"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT does not exist"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/api" "$WORK/creds-token" "$WORK/creds-none"
printf 'api-token' > "$WORK/api/token"
printf 'ca' > "$WORK/api/ca.crt"
printf 'the-cluster-token\n' > "$WORK/creds-token/clusterToken"

cat > "$WORK/bin/openssl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" > "$STUB_DIR/openssl.args"
cat > "$STUB_DIR/openssl.in"
[ -z "${API_FAIL:-}" ] || exit 1
printf '%s' "$API_RESPONSE"
STUB
cat > "$WORK/bin/wget" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$STUB_DIR/wget.args"
[ -z "${LEAVE_FAIL:-}" ] || exit 1
echo '{"result":"leaving"}'
STUB
cat > "$WORK/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
chmod +x "$WORK"/bin/*
export STUB_DIR="$WORK"
# Functions, because busybox sh can prefer its own wget and timeout applets over PATH.
STUBS='wget() { "$STUB_DIR/bin/wget" "$@"; }; timeout() { "$STUB_DIR/bin/timeout" "$@"; }'

scale_response() {   # scale_response <spec json>
  printf 'HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\n  "kind": "Scale",\n  "metadata": {"name": "r", "managedFields": [{"f:spec": {"f:replicas": {}}}]},\n  "spec": %s,\n  "status": {"replicas": 5, "selector": "a=b"}\n}' "$1"
}

FAILURES=0
fail() { echo "FAIL [$SH] $CASE: $*"; FAILURES=$((FAILURES + 1)); }

run() {   # run <case> <hostname> <credentials dir>
  CASE="$1"
  rm -f "$WORK/wget.args" "$WORK/openssl.in" "$WORK/openssl.args"
  PATH="$WORK/bin:$PATH" HOSTNAME="$2" rootPassword='p:w d' \
    KUBERNETES_SERVICE_HOST=10.96.0.1 KUBERNETES_SERVICE_PORT=443 \
    $SH -c "$STUBS
$(cat "$SCRIPT")" scale-down-leave /apis/x/scale 2480 "$3" "$WORK/api" \
    > "$WORK/out.log" 2>&1 || fail "exited non-zero: $(cat "$WORK/out.log")"
}
left()   { [ -f "$WORK/wget.args" ] || fail "did not leave: $(cat "$WORK/out.log")"; }
stayed() { [ ! -f "$WORK/wget.args" ] || fail "left, but should have stayed"; }

SHELLS=()
for s in sh dash; do
  command -v "$s" >/dev/null 2>&1 && SHELLS+=("$s")
done
command -v busybox >/dev/null 2>&1 && SHELLS+=("busybox sh")

for SH in "${SHELLS[@]}"; do
  export API_RESPONSE; API_RESPONSE="$(scale_response '{"replicas": 3}')"

  run "ordinal above the new count leaves" r-arcadedb-4 "$WORK/creds-token"; left
  grep -qx 'http://127.0.0.1:2480/api/v1/cluster/leave?force=true' "$WORK/wget.args" || fail "wrong URL"
  grep -qx 'X-ArcadeDB-Cluster-Token: the-cluster-token' "$WORK/wget.args" || fail "cluster token not sent"
  grep -qx 'X-ArcadeDB-Forwarded-User: root' "$WORK/wget.args" || fail "forwarded user not sent"
  grep -q '^GET /apis/x/scale HTTP/1.0' "$WORK/openssl.in" || fail "wrong API request"
  grep -q '^Authorization: Bearer api-token' "$WORK/openssl.in" || fail "API token not sent"
  grep -q -- '-verify_return_error' "$WORK/openssl.args" || fail "API certificate is not verified"
  ! grep -q 'api-token' "$WORK/openssl.args" || fail "API token is on the command line"

  run "first removed ordinal leaves" r-arcadedb-3 "$WORK/creds-token"; left
  run "two-digit ordinal leaves" r-arcadedb-10 "$WORK/creds-token"; left
  run "last kept ordinal stays (rolling update, drain, pod deletion)" r-arcadedb-2 "$WORK/creds-token"; stayed

  run "without a cluster token it authenticates as root" r-arcadedb-4 "$WORK/creds-none"; left
  grep -qx "Authorization: Basic $(printf 'root:p:w d' | base64)" "$WORK/wget.args" || fail "basic auth not sent"

  API_RESPONSE="$(scale_response '{}')"
  run "scaled to zero (a full stop) stays" r-arcadedb-4 "$WORK/creds-token"; stayed
  API_RESPONSE="$(printf 'HTTP/1.0 404 Not Found\r\n\r\n{"kind":"Status","spec":{"replicas":1}}')"
  run "StatefulSet gone (helm uninstall) stays" r-arcadedb-4 "$WORK/creds-token"; stayed
  API_RESPONSE="$(printf 'HTTP/1.0 403 Forbidden\r\n\r\n{}')"
  run "no permission stays" r-arcadedb-4 "$WORK/creds-token"; stayed
  API_RESPONSE=""
  API_FAIL=1 run "API unreachable stays" r-arcadedb-4 "$WORK/creds-token"; stayed

  API_RESPONSE="$(scale_response '{"replicas": 3}')"
  LEAVE_FAIL=1 run "a refused leave is reported" r-arcadedb-4 "$WORK/creds-token"; left
  grep -q 'could not leave' "$WORK/out.log" || fail "failure not logged"
done

(( FAILURES == 0 )) || { echo "$FAILURES failure(s)"; exit 1; }
echo "scale-down-leave: all checks passed with: ${SHELLS[*]}"
