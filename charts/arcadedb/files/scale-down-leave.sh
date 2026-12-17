# preStop hook (issue #81): leave the Raft group when the StatefulSet has been scaled
# below this pod's ordinal. Any other stop (rolling update, node drain, pod deletion,
# helm uninstall, scaling to zero) must keep the membership, because the pod comes
# back as the same peer. So does any doubt: a failed or unexpected API answer.
# args: <API path of the StatefulSet's scale> <HTTP port> <credentials dir> <API token dir>
scale_path="$1"; http_port="$2"; credentials="$3"; api="$4"
# kubectl logs shows what PID 1 writes; a hook's own output is dropped.
log() { echo "scale-down-leave: $*"; echo "scale-down-leave: $*" 2>/dev/null > /proc/1/fd/1 || true; } 2>/dev/null

ordinal="${HOSTNAME##*-}"
# openssl rather than wget: busybox wget cannot be given the cluster CA. HTTP/1.0 makes
# the API server close the connection and send no chunked body.
response="$(printf 'GET %s HTTP/1.0\r\nHost: kubernetes.default.svc\r\nAuthorization: Bearer %s\r\nAccept: application/json\r\n\r\n' \
    "$scale_path" "$(cat "$api/token")" |
  timeout 15 openssl s_client -quiet -verify_quiet -verify_return_error \
    -CAfile "$api/ca.crt" -verify_hostname kubernetes.default.svc \
    -connect "$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT" 2>/dev/null | tr -d ' \r\n\t')"

case "$response" in
  HTTP/1.?200*) ;;
  *) log "could not read the replica count, staying in the Raft group"; exit 0 ;;
esac
# The API omits a replica count of 0, which then matches nothing here.
replicas="$(printf '%s' "$response" | sed -n 's/.*"spec":{"replicas":\([0-9][0-9]*\)}.*/\1/p')"
if [ -z "$replicas" ] || [ "$replicas" -eq 0 ] || [ "$ordinal" -lt "$replicas" ]; then
  exit 0
fi

log "scaled to $replicas, pod $ordinal is being removed: leaving the Raft group"
# force: the pod goes away in any case, and a voter left behind is worse than a small
# cluster. Without it the server refuses to go from 2 voters to 1.
url="http://127.0.0.1:$http_port/api/v1/cluster/leave?force=true"
# The cluster token keeps working after the root password is changed on the server.
if [ -f "$credentials/clusterToken" ]; then
  wget -q -T 120 -O - --post-data '' --header "X-ArcadeDB-Cluster-Token: $(cat "$credentials/clusterToken")" \
    --header 'X-ArcadeDB-Forwarded-User: root' "$url"
else
  wget -q -T 120 -O - --post-data '' \
    --header "Authorization: Basic $(printf 'root:%s' "$rootPassword" | base64 | tr -d '\n')" "$url"
fi
if [ $? -eq 0 ]; then
  log "left the Raft group"
else
  log "could not leave the Raft group; remove this peer with DELETE /api/v1/cluster/peer/{id}"
fi
exit 0
