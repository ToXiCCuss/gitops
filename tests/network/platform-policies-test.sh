#!/usr/bin/env bash
# Who reaches Argo CD, Vault, Keycloak, NetBird, Forgejo, the monitoring and the Developer Portal, and what the Spring apps reach:
# their NetworkPolicies in a local k3d cluster with three nodes. Small servers listen on the ports of the real pods, a pod in every
# namespace tries them. PostgreSQL, RustFS and the builds have their own test (policies-test.sh).
# Needs what tests/postgresql/lib/cluster.sh names. Usage: platform-policies-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster)
set -euo pipefail

# shellcheck disable=SC2034 # read by cluster.sh
readonly TEST_CLUSTER_NAME="gitops-platform"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly TOOLS_IMAGE="python:3.14-alpine"
readonly INTERNET="one.one.one.one:443"
readonly API="kubernetes.default:443"
readonly SPRING_POLICIES="$REPOSITORY_ROOT/kubernetes/spring/kubectl/network-policies.yaml"
readonly GROUP_VARS="$REPOSITORY_ROOT/ansible/group_vars/all/main.yml"
readonly POLICY_FILES=(
  "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-network-policies.yaml"
  "$REPOSITORY_ROOT/kubernetes/monitoring/kubectl/network-policies.yaml"
  "$REPOSITORY_ROOT/kubernetes/cicd/kubectl/forgejo-network-policy.yaml"
  "$REPOSITORY_ROOT/kubernetes/management/kubectl/developer-portal-network-policy.yaml"
  "$SPRING_POLICIES"
)
readonly POLICY_SECONDS=30

# <Service>.<namespace> = <label of the pod>|<ports>
declare -A SERVERS=(
  ["server.argocd"]="app.kubernetes.io/name: argocd-repo-server|8080 8081 8082"
  ["server.vault"]="app.kubernetes.io/name: vault|8200 8201"
  ["injector.vault"]="app.kubernetes.io/name: vault-agent-injector|8080"
  ["server.keycloak"]="app.kubernetes.io/name: keycloakx|8080 9000"
  ["server.netbird-server"]="app: netbird-server|80 9090"
  ["server.prometheus"]="app.kubernetes.io/name: prometheus|3000 9090 9093"
  ["operator.prometheus"]="app.kubernetes.io/component: prometheus-operator|10250"
  ["server.loki"]="app.kubernetes.io/name: loki|3100"
  ["server.tempo"]="app.kubernetes.io/name: tempo|3200 4317 4318"
  ["server.alloy"]="app.kubernetes.io/name: alloy|4318 12345"
  ["server.forgejo"]="app: forgejo|2222 3000"
  ["server.developer-portal"]="app: portal|7007"
  ["server.dev"]="app: rt-games-launcher-service|80 8080 15090"
  ["server.prod"]="app: rt-games-launcher-service|80 8080 15090"
  ["server.postgresql"]="app: postgresql|5432 8000"
  ["server.postgresql-dev"]="app: postgresql|5432"
  ["server.storage"]="app: rustfs|9000"
  ["istiod.istio-system"]="app: istiod|15012 15014"
  ["server.istio-system"]="app: istio-ingressgateway|8443"
  ["server.istio-internal"]="app: internal-gateway|8443 8454"
)

readonly WEBHOOKS="injector.vault:8080 operator.prometheus:10250"
# Without a policy of their own in this test
readonly OPEN="istiod.istio-system:15012 istiod.istio-system:15014 server.istio-internal:8443 server.istio-internal:8454 server.istio-system:8443 server.postgresql-dev:5432 server.postgresql:5432 server.postgresql:8000 server.storage:9000 $INTERNET $API $WEBHOOKS"
readonly OF_AN_APP="istiod.istio-system:15012 server.istio-internal:8454 server.istio-system:8443 server.postgresql:5432 server.tempo:4317 server.tempo:4318 server.vault:8200 $INTERNET"

# <namespace>[/<label runner>] = what a pod there reaches
declare -A EXPECTED=(
  [dev]="$OF_AN_APP server.dev:80 server.dev:8080 server.dev:15090 server.postgresql-dev:5432"
  [prod]="$OF_AN_APP server.prod:80 server.prod:8080 server.prod:15090"
  ["istio-system"]="$OPEN server.netbird-server:80 server.dev:8080 server.prod:8080 server.tempo:4317 server.tempo:4318"
  ["istio-internal"]="$OPEN server.argocd:8080 server.vault:8200 server.keycloak:8080 server.prometheus:3000 server.prometheus:9090 server.forgejo:2222 server.forgejo:3000 server.developer-portal:7007 server.dev:8080 server.prod:8080 server.tempo:4317 server.tempo:4318"
  [prometheus]="$OPEN server.argocd:8082 server.vault:8200 server.keycloak:9000 server.netbird-server:9090 server.prometheus:3000 server.prometheus:9090 server.prometheus:9093 server.loki:3100 server.tempo:3200 server.alloy:12345 server.forgejo:3000 server.dev:80 server.dev:15090 server.prod:80 server.prod:15090"
  [alloy]="$OPEN server.alloy:4318 server.alloy:12345 server.loki:3100 server.prometheus:9090"
  [tempo]="$OPEN server.tempo:3200 server.tempo:4317 server.tempo:4318 server.prometheus:9090"
  [argocd]="$OPEN server.argocd:8080 server.argocd:8081 server.argocd:8082 server.vault:8200"
  [vault]="$OPEN server.vault:8200 server.vault:8201"
  ["vault-config-operator"]="$OPEN server.vault:8200"
  [postgresql]="$OPEN server.vault:8200"
  ["postgresql-dev"]="$OPEN server.vault:8200"
  [storage]="$OPEN server.vault:8200 server.alloy:4318"
  ["forgejo-runner"]="$OPEN server.vault:8200"
  ["forgejo-runner/helm"]="$OPEN server.vault:8200 server.dev:8080 server.prod:8080"
  [keycloak]="$OPEN server.keycloak:8080 server.keycloak:9000"
  [renovate]="$OPEN"
)

sorted() { tr ' ' '\n' <<<"$1" | LC_ALL=C sort -u | xargs; }

namespace_manifests() {
  local name
  for name in "${!SERVERS[@]}" "${!EXPECTED[@]}"; do
    name="${name#*.}"
    echo "${name%%/*}"
  done | sort -u | sed 's/.*/{apiVersion: v1, kind: Namespace, metadata: {name: &}}\n---/'
}

# server_manifest <Service> <namespace> <label> <port>...: one pod that listens on all ports
server_manifest() {
  local service="$1" namespace="$2" label="$3" port ports="" command="wait"
  shift 3
  for port in "$@"; do
    ports+="{name: port-$port, port: $port}, "
    command="python -m http.server $port & $command"
  done
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $service, namespace: $namespace, labels: {test: server, server: $service, $label}}
spec:
  nodeName: ${CLUSTER_NODES[1]}
  terminationGracePeriodSeconds: 1
  containers:
    - name: server
      image: $TOOLS_IMAGE
      workingDir: /mnt
      command: [sh, -c, "$command"]
      # The kubelet is no pod, so the probes must work with the policy as well
      readinessProbe: {httpGet: {path: /, port: $1}, periodSeconds: 2, timeoutSeconds: 5}
---
apiVersion: v1
kind: Service
metadata: {name: $service, namespace: $namespace}
spec:
  selector: {server: $service}
  ports: [${ports%, }]
---
YAML
}

server_manifests() {
  local name label ports
  for name in "${!SERVERS[@]}"; do
    label="${SERVERS[$name]%%|*}"
    read -ra ports <<<"${SERVERS[$name]#*|}"
    server_manifest "${name%%.*}" "${name#*.}" "$label" "${ports[@]}"
  done
}

# client_name <namespace>[/<runner>]
client_name() { if [[ $1 == */* ]]; then echo "client-${1#*/}"; else echo client; fi; }

# On another node than the servers: there a policy sees the address of the pod and no local traffic
client_manifests() {
  local name
  for name in "${!EXPECTED[@]}"; do
    cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $(client_name "$name"), namespace: ${name%%/*}, labels: {test: client, runner: ${name##*/}}}
spec:
  nodeName: ${CLUSTER_NODES[2]}
  terminationGracePeriodSeconds: 1
  containers: [{name: client, image: $TOOLS_IMAGE, command: [sleep, infinity]}]
---
YAML
  done
}

start_pods() {
  namespace_manifests | kubectl apply -f - >/dev/null
  # The ServiceAccount of a new namespace takes a moment
  local end=$((SECONDS + 30))
  until { server_manifests && client_manifests; } | kubectl apply -f - >/dev/null 2>&1; do
    ((SECONDS < end)) || {
      log "the pods cannot be created"
      exit 1
    }
    sleep 1
  done
  kubectl wait pod --selector test --all-namespaces --for=condition=Ready --timeout=120s >/dev/null
}

all_targets() {
  local name port address
  echo "$INTERNET $API"
  for name in "${!SERVERS[@]}"; do
    for port in ${SERVERS[$name]#*|}; do echo "$name:$port"; done
  done
  for address in $(node_addresses); do echo "$address:10250"; done
}

node_addresses() {
  kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'
}

# reachable <namespace>[/<runner>]: the addresses that answer, sorted
reachable() {
  # shellcheck disable=SC2016
  kubectl -n "${1%%/*}" exec "$(client_name "$1")" -- sh -c 'for target in "$@"; do
      (nc -z -w 4 "${target%:*}" "${target##*:}" 2>/dev/null && echo "$target") &
    done; wait' sh "${TARGETS[@]}" | LC_ALL=C sort | xargs
}

apply_policies() {
  local file files=()
  for file in "${POLICY_FILES[@]}"; do files+=(-f "$(native_path "$file")"); done
  kubectl apply "${files[@]}" >/dev/null
}

wait_for_policies() {
  local end=$((SECONDS + POLICY_SECONDS))
  until [[ $(reachable renovate) == "$(sorted "$OPEN $NODES")" ]] || ((SECONDS >= end)); do sleep 1; done
}

# The namespaces at the same time, each waits for the addresses that do not answer
test_every_namespace() {
  local name expected results
  results=$(mktemp -d)
  for name in "${!EXPECTED[@]}"; do reachable "$name" >"$results/${name//\//_}" & done
  wait
  for name in $(printf '%s\n' "${!EXPECTED[@]}" | sort); do
    expected="${EXPECTED[$name]}"
    # Only the Spring apps are kept away from the nodes
    [[ $name == dev || $name == prod ]] || expected+=" $NODES"
    assert_equals "a pod in $name reaches what it needs and nothing else" "$(sorted "$expected")" "$(<"$results/${name//\//_}")"
  done
  rm -rf "$results"
}

# node_reaches <Service>.<namespace>:<port>: from another node than the one of the pod
node_reaches() {
  local name="${1%:*}" address
  address=$(kubectl -n "${name#*.}" get pod "${name%%.*}" -o jsonpath='{.status.podIP}')
  docker exec "${CLUSTER_NODES[0]}" wget -q -T 4 -O /dev/null "http://$address:${1##*:}/" >/dev/null 2>&1
}

# The API server is a process of a node, so the webhooks see the address of a node
test_webhooks_from_a_node() {
  local target status
  for target in $WEBHOOKS; do
    status=0
    node_reaches "$target" || status=$?
    pass_or_fail "the API server reaches the webhook $target" "$status"
  done
  status=0
  ! node_reaches server.loki:3100 || status=1
  pass_or_fail "a node does not reach a port that is no webhook" "$status"
}

# Port 443 of the nodes is the public gateway, everything else on them is not for the apps
test_public_addresses_of_nodes() {
  local address addresses
  mapfile -t addresses < <(sed -nE 's/^  nodecw.*public_address: ([0-9.]+),.*/\1/p' "$GROUP_VARS")
  assert_equals "the test finds the public addresses of the three nodes" 3 "${#addresses[@]}"
  for address in "${addresses[@]}"; do
    assert_equals "dev and prod exclude $address from the Internet" 2 "$(grep -cE -- "^ +- $address/32" "$SPRING_POLICIES")"
    assert_equals "dev and prod reach the gateway on $address" 2 "$(grep -c "cidr: $address/32" "$SPRING_POLICIES")"
  done
}

# Policies add up: one of the chart that allows everything would undo ours
test_argocd_chart_has_no_policy() {
  local manifests
  manifests=$(helm template argocd argo-cd --repo https://argoproj.github.io/argo-helm --namespace argocd \
    --values "$(native_path "$REPOSITORY_ROOT/kubernetes/argocd-values.yaml")")
  assert_contains "the chart of Argo CD renders" "name: argocd-server" "$manifests"
  assert_not_contains "the chart of Argo CD brings no policy of its own" "kind: NetworkPolicy" "$manifests"
}

main() {
  create_test_cluster
  load_images "$TOOLS_IMAGE"
  start_pods
  mapfile -t TARGETS < <(all_targets | xargs -n 1)
  readonly TARGETS
  NODES=$(node_addresses | xargs -n 1 | sed 's/$/:10250/' | xargs)
  readonly NODES
  assert_equals "without the policies an app reaches everything" "$(sorted "${TARGETS[*]}")" "$(reachable prod)"
  apply_policies
  wait_for_policies
  test_every_namespace
  test_webhooks_from_a_node
  test_public_addresses_of_nodes
  test_argocd_chart_has_no_policy
  finish_tests
}

main "$@"
