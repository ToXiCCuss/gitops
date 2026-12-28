#!/usr/bin/env bash
# Who reaches PostgreSQL and RustFS: the NetworkPolicies of kubernetes/databases and kubernetes/storage in a local k3d cluster
# with three nodes. Small servers listen on the ports of the real pods, a pod in every namespace tries all of them.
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
readonly STORAGE="server.storage"
readonly DATABASE_PORTS=(5432 8000 9187)
readonly STORAGE_PORTS=(9000 9001)
readonly POLICY_SECONDS=30
readonly FIRST_CONNECTION_SECONDS=10

# The ports that a pod of the namespace reaches. forgejo-runner and testcontainers run the code of the builds
declare -A EXPECTED=(
  [postgresql]="$DATABASE:5432 $DATABASE:8000 $DATABASE:9187 $STORAGE:9000"
  [storage]="$STORAGE:9000 $STORAGE:9001"
  [keycloak]="$DATABASE:5432"
  [forgejo]="$DATABASE:5432 $STORAGE:9000"
  [netbird]="$DATABASE:5432"
  [dev]="$DATABASE:5432"
  [prod]="$DATABASE:5432"
  [developer-portal]="$DATABASE:5432"
  [cnpg-system]="$DATABASE:8000"
  [prometheus]="$DATABASE:9187"
  [vault]="$STORAGE:9000"
  [netbird-server]="$STORAGE:9000"
  [istio-internal]="$STORAGE:9001"
  [istio-system]="$STORAGE:9000"
  [forgejo-runner]=""
  [testcontainers]=""
)

create_namespaces() {
  local name
  for name in "${!EXPECTED[@]}"; do
    kubectl create namespace "$name" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  done
}

# start_server <namespace> <port>...: one pod that listens on all ports, behind the Service "server"
start_server() {
  local namespace="$1" port ports="" command="wait"
  shift
  for port in "$@"; do
    ports+="{name: port-$port, port: $port}, "
    command="python -m http.server $port & $command"
  done
  kubectl -n "$namespace" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: server, labels: {app: server}}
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
  selector: {app: server}
  ports: [${ports%, }]
YAML
}

start_client() {
  kubectl -n "$1" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  terminationGracePeriodSeconds: 1
  containers: [{name: client, image: $TOOLS_IMAGE, command: [sleep, infinity]}]
YAML
}

start_pods() {
  local name
  start_server postgresql "${DATABASE_PORTS[@]}"
  start_server storage "${STORAGE_PORTS[@]}"
  for name in "${!EXPECTED[@]}"; do start_client "$name"; done
  kubectl -n postgresql wait pod/server --for=condition=Ready --timeout=120s >/dev/null
  kubectl -n storage wait pod/server --for=condition=Ready --timeout=120s >/dev/null
  for name in "${!EXPECTED[@]}"; do kubectl -n "$name" wait pod/client --for=condition=Ready --timeout=60s >/dev/null; done
}

# reachable_ports <namespace>: every address that answers, sorted
reachable_ports() {
  local targets=() port
  for port in "${DATABASE_PORTS[@]}"; do targets+=("$DATABASE:$port"); done
  for port in "${STORAGE_PORTS[@]}"; do targets+=("$STORAGE:$port"); done
  # shellcheck disable=SC2016
  kubectl -n "$1" exec client -- sh -c 'for target in "$@"; do
      (nc -z -w 3 "${target%:*}" "${target#*:}" 2>/dev/null && echo "$target") &
    done; wait' sh "${targets[@]}" | sort | xargs
}

apply_policies() {
  kubectl apply -f "$(native_path "$REPOSITORY_ROOT/kubernetes/databases/kubectl/kube-postgresql-network-policy.yaml")" \
    -f "$(native_path "$REPOSITORY_ROOT/kubernetes/storage/kubectl/kube-network-policy.yaml")" >/dev/null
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
  apply_policies
  wait_for_policies
  test_every_namespace
  test_new_pod
  finish_tests
}

main "$@"
