#!/usr/bin/env bash
# Who reaches PostgreSQL and RustFS, and what the builds and the game server reach: the NetworkPolicies of kubernetes/databases,
# storage, cicd and games in a local k3d cluster with three nodes. Small servers listen on the ports of the real pods, a pod in
# every namespace tries them.
# Needs what tests/postgresql/lib/cluster.sh names. Usage: policies-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster)
set -euo pipefail

# shellcheck disable=SC2034 # read by cluster.sh
readonly TEST_CLUSTER_NAME="gitops-network"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly TOOLS_IMAGE="python:3.14-alpine"
readonly DATABASE="server.postgresql"
readonly DEV_DATABASE="server.postgresql-dev"
readonly STORAGE="server.storage"
readonly DATABASE_PORTS=(5432 8000 9187)
readonly STORAGE_PORTS=(9000 9001)
readonly API="kubernetes.default:443"
readonly INTERNET="one.one.one.one:443"
readonly RUNNER_POLICIES="$REPOSITORY_ROOT/kubernetes/cicd/kubectl/forgejo-runner-network-policy.yaml"
readonly GAME_POLICIES="$REPOSITORY_ROOT/kubernetes/games/kubectl/kube-valheim-network-policy.yaml"
readonly GROUP_VARS="$REPOSITORY_ROOT/ansible/group_vars/all/main.yml"
readonly POLICY_SECONDS=30
readonly FIRST_CONNECTION_SECONDS=10

# The ports that a pod of the namespace reaches. forgejo-runner and testcontainers run the code of the builds
declare -A EXPECTED=(
  [postgresql]="$DATABASE:5432 $DATABASE:8000 $DATABASE:9187 $STORAGE:9000"
  [postgresql-dev]="$DEV_DATABASE:5432 $DEV_DATABASE:8000 $DEV_DATABASE:9187 $STORAGE:9000"
  [storage]="$STORAGE:9000 $STORAGE:9001"
  [keycloak]="$DATABASE:5432"
  [forgejo]="$DATABASE:5432 $STORAGE:9000"
  [netbird]="$DEV_DATABASE:5432 $DATABASE:5432"
  [dev]="$DEV_DATABASE:5432 $DATABASE:5432"
  [prod]="$DATABASE:5432"
  [developer-portal]="$DATABASE:5432"
  [cnpg-system]="$DEV_DATABASE:8000 $DATABASE:8000"
  [prometheus]="$DEV_DATABASE:9187 $DATABASE:9187"
  [vault]="$STORAGE:9000"
  [netbird-server]="$STORAGE:9000"
  [istio-internal]="$STORAGE:9001"
  [istio-system]="$STORAGE:9000"
  [forgejo-runner]=""
  [testcontainers]=""
  [valheim]=""
)

# Next to PostgreSQL and RustFS: what stands for the rest of the cluster in the test of the builds
declare -A OTHER_SERVERS=(
  [vault]="8200 8201"
  [istio-internal]="8443 8453 8455"
  [prometheus]="9090"
  [testcontainers]="5432"
  [dev]="8080 8081"
  [prod]="8080 8081"
  [istio-system]="8443 15021"
  [valheim]="2222"
)

# The policies pick these pods by their label, every other server is called "server"
declare -A APP_LABELS=(
  [dev]="rt-games-launcher-service"
  [prod]="rt-games-launcher-service"
  [istio-system]="istio-ingressgateway"
  [valheim]="valheim-sftp"
)
readonly NODE_PORTS=(6443 10250)

# What the builds reach: registry and Git behind the internal gateway, Vault, the API, their test containers, the
# Internet. Only the runner helm also reaches the launcher service and the public gateway
declare -A EXPECTED_OF_BUILDS=(
  [forgejo-runner]="$API $INTERNET server.istio-internal:8453 server.testcontainers:5432 server.vault:8200"
  [forgejo-runner/helm]="$API $INTERNET server.dev:8080 server.istio-internal:8453 server.istio-system:8443 server.prod:8080 server.testcontainers:5432 server.vault:8200"
  [testcontainers]="$INTERNET server.testcontainers:5432"
  [valheim]="$INTERNET"
  [valheim/valheim-sftp]=""
)

create_namespaces() {
  local name
  for name in "${!EXPECTED[@]}"; do
    kubectl create namespace "$name" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  done
}

# start_server <namespace> <port>...: one pod that listens on all ports, behind the Service "server"
start_server() {
  local namespace="$1" port ports="" command="wait" app="${APP_LABELS[$1]:-server}"
  shift
  for port in "$@"; do
    ports+="{name: port-$port, port: $port}, "
    command="python -m http.server $port & $command"
  done
  kubectl -n "$namespace" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: server, labels: {app: $app}}
spec:
  terminationGracePeriodSeconds: 1
  containers:
    - name: server
      image: $TOOLS_IMAGE
      workingDir: /mnt
      command: [sh, -c, "$command"]
      # The kubelet is no pod, so the probes must work with the policy as well
      readinessProbe: {httpGet: {path: /, port: $1}, periodSeconds: 1}
---
apiVersion: v1
kind: Service
metadata: {name: server}
spec:
  selector: {app: $app}
  ports: [${ports%, }]
YAML
}

# start_client <namespace> [name]: the label runner is what the runners of Forgejo Actions carry, app the backup of Valheim
start_client() {
  local name="${2:-client}"
  kubectl -n "$1" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $name, labels: {runner: $name, app: $name}}
spec:
  terminationGracePeriodSeconds: 1
  containers: [{name: $name, image: $TOOLS_IMAGE, command: [sleep, infinity]}]
YAML
}

start_pods() {
  local name ports
  start_server postgresql "${DATABASE_PORTS[@]}"
  start_server postgresql-dev "${DATABASE_PORTS[@]}"
  start_server storage "${STORAGE_PORTS[@]}"
  for name in "${!OTHER_SERVERS[@]}"; do
    read -ra ports <<<"${OTHER_SERVERS[$name]}"
    start_server "$name" "${ports[@]}"
  done
  for name in "${!EXPECTED[@]}"; do start_client "$name"; done
  start_client forgejo-runner helm
  start_client valheim valheim-backup
  start_client valheim valheim-sftp
  for name in postgresql postgresql-dev storage "${!OTHER_SERVERS[@]}"; do
    kubectl -n "$name" wait pod/server --for=condition=Ready --timeout=120s >/dev/null
  done
  for name in "${!EXPECTED[@]}"; do kubectl -n "$name" wait pod/client --for=condition=Ready --timeout=60s >/dev/null; done
  kubectl -n forgejo-runner wait pod/helm --for=condition=Ready --timeout=60s >/dev/null
  kubectl -n valheim wait pod/valheim-backup pod/valheim-sftp --for=condition=Ready --timeout=60s >/dev/null
}

# reachable <namespace>[/<pod>] <address>...: the addresses that answer, sorted
reachable() {
  local namespace="${1%%/*}" pod=client
  [[ $1 != */* ]] || pod="${1#*/}"
  shift
  # shellcheck disable=SC2016
  kubectl -n "$namespace" exec "$pod" -- sh -c 'for target in "$@"; do
      (nc -z -w 3 "${target%:*}" "${target##*:}" 2>/dev/null && echo "$target") &
    done; wait' sh "$@" | LC_ALL=C sort | xargs
}

# reachable_ports <namespace>: what the pod reaches of PostgreSQL and RustFS
reachable_ports() {
  local targets=() port
  for port in "${DATABASE_PORTS[@]}"; do targets+=("$DATABASE:$port" "$DEV_DATABASE:$port"); done
  for port in "${STORAGE_PORTS[@]}"; do targets+=("$STORAGE:$port"); done
  reachable "$1" "${targets[@]}"
}

node_addresses() {
  kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'
}

# reachable_by_builds <namespace>: what the pod reaches of the rest of the cluster, the nodes and the Internet
reachable_by_builds() {
  local targets=("$API" "$INTERNET") name port address addresses
  for name in "${!OTHER_SERVERS[@]}"; do
    for port in ${OTHER_SERVERS[$name]}; do targets+=("server.$name:$port"); done
  done
  addresses=$(node_addresses)
  # The node of the pod itself is one of them: that way does not leave the host
  for address in $addresses; do
    for port in "${NODE_PORTS[@]}"; do targets+=("$address:$port"); done
  done
  reachable "$1" "${targets[@]}"
}

# The API server of the test cluster has another address than the three real ones
runner_policies() {
  local api_address
  api_address=$(kubectl get endpointslices -n default kubernetes -o jsonpath='{.endpoints[0].addresses[0]}')
  sed -E "s#10\\.254\\.0\\.1[123]/32#$api_address/32#" "$RUNNER_POLICIES"
}

apply_policies() {
  kubectl apply -f "$(native_path "$REPOSITORY_ROOT/kubernetes/databases/kubectl/kube-postgresql-network-policy.yaml")" \
    -f "$(native_path "$REPOSITORY_ROOT/kubernetes/databases/kubectl/kube-postgresql-dev-network-policy.yaml")" \
    -f "$(native_path "$REPOSITORY_ROOT/kubernetes/storage/kubectl/kube-network-policy.yaml")" \
    -f "$(native_path "$GAME_POLICIES")" >/dev/null
  runner_policies | kubectl apply -f - >/dev/null
}

runner_is_locked_out() { [[ -z $(reachable_ports forgejo-runner) ]]; }

wait_for_policies() {
  local end=$((SECONDS + POLICY_SECONDS))
  until runner_is_locked_out || ((SECONDS >= end)); do sleep 1; done
}

test_every_namespace() {
  local name
  for name in $(printf '%s\n' "${!EXPECTED[@]}" | sort); do
    assert_equals "a pod in $name reaches what it needs and nothing else" "${EXPECTED[$name]}" "$(reachable_ports "$name")"
  done
  assert_equals "the backup of Valheim reaches RustFS" "$STORAGE:9000" "$(reachable_ports valheim/valheim-backup)"
}

test_builds() {
  local name expected api_address
  api_address=$(kubectl get endpointslices -n default kubernetes -o jsonpath='{.endpoints[0].addresses[0]}')
  for name in forgejo-runner forgejo-runner/helm testcontainers valheim valheim/valheim-sftp; do
    expected="${EXPECTED_OF_BUILDS[$name]}"
    # Behind the Service of the API is the port 6443 of the node
    [[ $name != forgejo-runner* ]] || expected="$api_address:6443 $expected"
    assert_equals "a pod in $name reaches nothing else of the cluster" \
      "$(tr ' ' '\n' <<<"$expected" | LC_ALL=C sort | xargs)" "$(reachable_by_builds "$name")"
  done
}

test_sftp_of_the_game_server() {
  local target
  # Not through the Service: the client with the label of the SFTP pod belongs to it as well
  target="$(kubectl -n valheim get pod server -o jsonpath='{.status.podIP}'):2222"
  assert_equals "NetBird reaches the SFTP access of Valheim" "$target" "$(reachable netbird "$target")"
  assert_equals "a Spring app does not" "" "$(reachable dev "$target")"
}

# The firewall of a node trusts the pods, also when they use its public address
test_public_addresses_of_nodes() {
  local address addresses
  mapfile -t addresses < <(sed -nE 's/^  nodecw.*public_address: ([0-9.]+),.*/\1/p' "$GROUP_VARS")
  assert_equals "the test finds the public addresses of the three nodes" 3 "${#addresses[@]}"
  for address in "${addresses[@]}"; do
    assert_equals "both policies exclude the public address $address" 2 "$(grep -c -- "- $address/32" "$RUNNER_POLICIES")"
    assert_equals "the policy of the game server too" 1 "$(grep -c -- "- $address/32" "$GAME_POLICIES")"
  done
}

# The controller learns the address of a new pod a moment after its start. The jobs connect several times
test_new_pod() {
  local output
  output=$(kubectl -n forgejo run newcomer --image="$TOOLS_IMAGE" --restart=Never --rm -i --quiet --command -- sh -c "
    for second in \$(seq $FIRST_CONNECTION_SECONDS); do
      nc -z -w 1 $DATABASE 5432 && nc -z -w 1 $STORAGE 9000 && echo connected && exit
      sleep 1
    done; echo refused" 2>/dev/null | tr -d '\r')
  assert_contains "a new pod connects within $FIRST_CONNECTION_SECONDS s" "connected" "$output"
}

main() {
  create_test_cluster
  load_images "$TOOLS_IMAGE"
  create_namespaces
  start_pods
  assert_contains "without the policies a build reaches the database" "$DATABASE:5432" "$(reachable_ports forgejo-runner)"
  assert_contains "without the policies a build reaches the kubelet" ":10250" "$(reachable_by_builds testcontainers)"
  apply_policies
  wait_for_policies
  test_every_namespace
  test_builds
  test_sftp_of_the_game_server
  test_public_addresses_of_nodes
  test_new_pod
  finish_tests
}

main "$@"
