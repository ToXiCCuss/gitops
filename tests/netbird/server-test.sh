#!/usr/bin/env bash
# The NetBird server in a local k3d cluster behind the Istio gateway of this repository, with two real clients: routes, the
# first owner, direct and relayed connections, a silent connection and an outage of the server.
# Needs what tests/postgresql/lib/cluster.sh names, istioctl and openssl.
# Usage: server-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster, SILENCE_SECONDS shortens the wait of six minutes)
set -euo pipefail

readonly TEST_CLUSTER_NAME="gitops-netbird"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly INFRA="$REPOSITORY_ROOT/kubernetes/infra/kubectl"
readonly SERVER_NAMESPACE="netbird-server"
readonly SERVER_HOST="vpn.rjst.de"
readonly CLUSTER_NETWORK="k3d-$CLUSTER_NAME"
readonly NETBIRD_VERSION="0.85.2"
readonly CLIENT_IMAGE_NAME="netbirdio/netbird:$NETBIRD_VERSION"
readonly CURL_IMAGE="curlimages/curl:8.18.0"
readonly CURL="gitops-test-netbird-curl"
readonly CLIENTS=(gitops-test-netbird-a gitops-test-netbird-b)
readonly CA_IN_CONTAINER="/ca.crt"
readonly WAIT_SECONDS=120
readonly FORWARD_PORT=18080
# Longer than the five minutes after which Envoy ends a silent stream by default
readonly SILENCE_SECONDS="${SILENCE_SECONDS:-360}"

GATEWAY_ADDRESS=""
ACCESS_TOKEN=""
SETUP_KEY=""

server() { kubectl -n "$SERVER_NAMESPACE" "$@"; }

wait_until() {
  local description=$1 end=$((SECONDS + WAIT_SECONDS))
  shift
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || {
      log "timeout: $description"
      return 1
    }
    sleep 2
  done
}

clean_up_netbird_test() {
  docker rm -f -v "$CURL" "${CLIENTS[@]}" >/dev/null 2>&1 || true
  clean_up_cluster_test
}

install_gateway() {
  load_images istio/pilot:1.32.2 istio/proxyv2:1.32.2
  istioctl install -y -f "$(native_path "$REPOSITORY_ROOT/istio/istio-operator.yaml")" --set hub=docker.io/istio >/dev/null
}

create_certificate() {
  local directory="$KUBECONFIG_DIRECTORY/tls"
  mkdir -p "$directory"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$SERVER_HOST" -addext "subjectAltName=DNS:$SERVER_HOST" \
    -keyout "$(native_path "$directory/tls.key")" -out "$(native_path "$directory/tls.crt")" 2>/dev/null
  kubectl -n istio-system create secret tls public-tls --cert "$(native_path "$directory/tls.crt")" \
    --key "$(native_path "$directory/tls.key")" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# without_certificate <file>: cert-manager does not run here
without_certificate() {
  python -I -c 'import sys, yaml
documents = yaml.safe_load_all(open(sys.argv[1], encoding="utf-8"))
print(yaml.safe_dump_all(d for d in documents if d["kind"] != "Certificate"))' "$(native_path "$1")"
}

# without_restore <file>: there is no RustFS here, backup-test.sh covers the init container
without_restore() {
  python -I -c 'import sys, yaml
documents = list(yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")))
for d in documents:
    if d["kind"] == "Deployment": d["spec"]["template"]["spec"].pop("initContainers", None)
print(yaml.safe_dump_all(documents))' "$(native_path "$1")"
}

deploy_server() {
  # A kept cluster still has the owner of the run before
  kubectl delete namespace "$SERVER_NAMESPACE" --ignore-not-found >/dev/null
  kubectl create namespace "$SERVER_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  server create secret generic netbird-server --dry-run=client -o yaml \
    --from-literal=NB_AUTH_SECRET="$(openssl rand -hex 32)" \
    --from-literal=NB_STORE_ENCRYPTION_KEY="$(openssl rand -base64 32)" \
    --from-literal=NB_IDP_SESSION_COOKIE_ENCRYPTION_KEY="$(openssl rand -hex 16)" | kubectl apply -f - >/dev/null
  load_images "netbirdio/netbird-server:$NETBIRD_VERSION" netbirdio/dashboard:v2.103.1
  # Only here: the setup also returns an access token, so the test needs no login in a browser
  without_restore "$INFRA/kube-netbird-server.yaml" | sed -e 's/@sha256:[0-9a-f]*//' \
    -e "s/hostname: nodecw02/hostname: ${CLUSTER_NODES[0]}/" | kubectl apply -f - >/dev/null
  server set env deployment/netbird-server NB_SETUP_PAT_ENABLED=true >/dev/null
  without_certificate "$INFRA/kube-istio-public.yaml" | kubectl apply -f - >/dev/null
  kubectl apply -f "$(native_path "$INFRA/kube-istio-security.yaml")" -f "$(native_path "$INFRA/kube-istio-access-log.yaml")" >/dev/null
  server rollout status deployment/netbird-server --timeout=120s >/dev/null
  server rollout status deployment/netbird-dashboard --timeout=120s >/dev/null
}

start_containers() {
  local client
  GATEWAY_ADDRESS=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$CLUSTER_NETWORK\").IPAddress}}" "${CLUSTER_NODES[0]}")
  docker rm -f -v "$CURL" "${CLIENTS[@]}" >/dev/null 2>&1 || true
  docker run -d --name "$CURL" --network "$CLUSTER_NETWORK" --add-host "$SERVER_HOST:$GATEWAY_ADDRESS" \
    --entrypoint sleep "$CURL_IMAGE" infinity >/dev/null
  for client in "${CLIENTS[@]}"; do
    docker create --name "$client" --hostname "${client##*-}" --network "$CLUSTER_NETWORK" --add-host "$SERVER_HOST:$GATEWAY_ADDRESS" \
      --cap-add NET_ADMIN --device /dev/net/tun -e SSL_CERT_FILE="$CA_IN_CONTAINER" --entrypoint sh "$CLIENT_IMAGE_NAME" \
      -c 'netbird service run' >/dev/null
    docker cp -q "$(native_path "$KUBECONFIG_DIRECTORY/tls/tls.crt")" "$client:$CA_IN_CONTAINER"
    docker start "$client" >/dev/null
  done
}

# request <path> [curl option]...: prints the body and the status in the last line
request() {
  local path=$1
  shift
  docker exec "$CURL" curl -sk --path-as-is -m 10 -w '\n%{http_code}' "$@" "https://$SERVER_HOST$path"
}

request_status() { request "$@" | tail -1; }

test_routes() {
  wait_until "the gateway answers" request / -f
  assert_equals "the dashboard is served" 200 "$(request_status /)"
  assert_contains "the login names the public issuer" "\"issuer\":\"https://$SERVER_HOST/oauth2\"" \
    "$(request /oauth2/.well-known/openid-configuration | tr -d ' ')"
  assert_equals "the API asks for a login" 401 "$(request_status /api/peers)"
  assert_not_contains "no metrics in public" "go_goroutines" "$(request /metrics)"
  assert_equals "another host is refused" 403 "$(request_status / -H 'Host: other.rjst.de')"
}

test_setup_is_blocked() {
  local body='{"email":"stranger@example.com","name":"stranger","password":"Stranger-123"}' path
  for path in /api/setup //api/setup /api//setup /api/setup/ /api/./setup /api/%73etup; do
    assert_equals "a stranger cannot create the owner with $path" 403 "$(request_status "$path" -X POST -d "$body")"
  done
  assert_equals "nor with the port in the host" 403 \
    "$(request_status /api/setup -X POST -d "$body" -H "Host: $SERVER_HOST:443")"
  assert_contains "the server still waits for its owner" '"setup_required":true' "$(request /api/instance)"
}

# The way of the operator: past the gateway
create_owner() {
  local answer forward
  server port-forward service/netbird-server "$FORWARD_PORT:80" >/dev/null &
  forward=$!
  wait_until "the port-forward answers" curl -fsS "http://127.0.0.1:$FORWARD_PORT/api/instance"
  answer=$(curl -sS -m 20 "http://127.0.0.1:$FORWARD_PORT/api/setup" -X POST \
    -d '{"email":"owner@example.com","name":"owner","password":"Owner-12345","create_pat":true}')
  kill "$forward"
  ACCESS_TOKEN=$(sed -n 's/.*"personal_access_token":"\([^"]*\)".*/\1/p' <<<"$answer")
  assert_contains "the owner is created through a port-forward" "owner@example.com" "$answer"
}

create_setup_key() {
  local answer
  answer=$(request /api/setup-keys -X POST -H "Authorization: Token $ACCESS_TOKEN" -H 'Content-Type: application/json' \
    -d '{"name":"test","type":"reusable","expires_in":86400,"auto_groups":[],"usage_limit":0}')
  SETUP_KEY=$(sed -n 's/.*"key":"\([^"]*\)".*/\1/p' <<<"$answer")
  [[ -n $SETUP_KEY ]] || log "no setup key: $answer"
}

join() {
  docker exec "$1" netbird up --setup-key "$SETUP_KEY" --management-url "https://$SERVER_HOST" >/dev/null
}

client_status() { docker exec "$1" netbird status -d 2>&1; }
netbird_address() { client_status "$1" | sed -n 's/^NetBird IP: \([0-9.]*\).*/\1/p'; }
reach() { docker exec "$1" ping -c 1 -W 2 "$2"; }

test_clients() {
  local client status
  for client in "${CLIENTS[@]}"; do join "$client"; done
  wait_until "the clients reach each other" reach "${CLIENTS[0]}" "$(netbird_address "${CLIENTS[1]}")"
  pass_or_fail "the clients reach each other" "$?"
  for client in "${CLIENTS[@]}"; do
    # A client lists STUN only after its first measurement
    wait_until "$client has measured STUN" grep_status "$client" "[stun:$SERVER_HOST:3478] is Available" || true
    status=$(client_status "$client")
    assert_contains "$client: management" "Management: Connected" "$status"
    assert_contains "$client: signal" "Signal: Connected" "$status"
    assert_contains "$client: STUN" "[stun:$SERVER_HOST:3478] is Available" "$status"
    assert_contains "$client: relay" "[rels://$SERVER_HOST:443] is Available" "$status"
  done
  assert_contains "the connection is direct" "Connection type: P2P" "$(client_status "${CLIENTS[0]}")"
}

test_silence() {
  local since client
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  sleep "$SILENCE_SECONDS"
  for client in "${CLIENTS[@]}"; do
    assert_equals "$client: no connection was cut in $SILENCE_SECONDS s" "" \
      "$(docker logs --since "$since" "$client" 2>&1 | grep -iE 'disconnected|reconnect|stream.*(closed|reset)|EOF' || true)"
  done
}

container_address() { docker inspect -f "{{(index .NetworkSettings.Networks \"$CLUSTER_NETWORK\").IPAddress}}" "$1"; }

test_relay() {
  local other
  other=$(container_address "${CLIENTS[1]}")
  docker exec "${CLIENTS[0]}" sh -c "iptables -I OUTPUT -p udp -d $other -j DROP; iptables -I INPUT -p udp -s $other -j DROP"
  wait_until "the connection goes through the relay" grep_status "${CLIENTS[0]}" "Connection type: Relayed"
  assert_contains "without a direct way the relay is used" "Connection type: Relayed" "$(client_status "${CLIENTS[0]}")"
  wait_until "the relay carries traffic" reach "${CLIENTS[0]}" "$(netbird_address "${CLIENTS[1]}")"
  pass_or_fail "the clients reach each other through the relay" "$?"
  docker exec "${CLIENTS[0]}" sh -c "iptables -D OUTPUT -p udp -d $other -j DROP; iptables -D INPUT -p udp -s $other -j DROP"
  wait_until "the connection is direct again" grep_status "${CLIENTS[0]}" "Connection type: P2P"
}

grep_status() { client_status "$1" | grep -F "$2"; }

test_outage() {
  local address status=0
  address=$(netbird_address "${CLIENTS[1]}")
  server scale deployment/netbird-server --replicas=0 >/dev/null
  server wait pod -l app=netbird-server --for=delete --timeout=60s >/dev/null
  sleep 15
  reach "${CLIENTS[0]}" "$address" >/dev/null || status=1
  pass_or_fail "a direct connection stays while the server is down" "$status"
  docker restart "${CLIENTS[1]}" >/dev/null
  sleep 20
  if reach "${CLIENTS[0]}" "$address" >/dev/null 2>&1; then
    log "note: a client restarted during the outage is reachable"
  else
    log "note: a client restarted during the outage is NOT reachable"
  fi
  server scale deployment/netbird-server --replicas=1 >/dev/null
  wait_until "the clients reach each other after the outage" reach "${CLIENTS[0]}" "$address"
  pass_or_fail "the clients connect again after the outage by themselves" "$?"
}

main() {
  create_test_cluster
  trap clean_up_netbird_test EXIT
  install_gateway
  create_certificate
  deploy_server
  start_containers
  test_routes
  test_setup_is_blocked
  create_owner
  create_setup_key
  test_clients
  test_silence
  test_relay
  test_outage
  finish_tests
}

main "$@"
