#!/usr/bin/env bash
# Keycloak with two instances: they form a cluster, share the sessions, a change replaces both at once and the login survives the
# loss of a node. Installs the chart with the values of kubernetes/infra/helm/keycloak.yaml in a local k3d cluster, only smaller
# and against a plain PostgreSQL.
# Needs what tests/postgresql/lib/cluster.sh names, takes about six minutes.
# Usage: cluster-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster)
set -euo pipefail

# shellcheck disable=SC2034 # read by cluster.sh
readonly TEST_CLUSTER_NAME="gitops-keycloak"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly APPLICATION="$REPOSITORY_ROOT/kubernetes/infra/helm/keycloak.yaml"
readonly DATABASE_IMAGE="postgres:18-alpine"
readonly CLIENT_TOOLS_IMAGE="python:3.14-alpine"
readonly ADMIN_PASSWORD="test-only"
readonly INSTANCES=2
readonly START_SECONDS=240
readonly MAX_LOGIN_GAP_SECONDS=90
readonly TOKEN_PATH="realms/master/protocol/openid-connect/token"

keycloak() { kubectl -n keycloak "$@"; }

source_field() { application_field "$APPLICATION" "a[\"spec\"][\"source\"]$1"; }

keycloak_values() { source_field '["plugin"]["env"][0]["value"]'; }

keycloak_image() {
  keycloak_values | python -I -c 'import sys, yaml
image = yaml.safe_load(sys.stdin)["image"]
print(image["repository"] + ":" + image["tag"], end="")'
}

# PostgreSQL and the client stay on the server, which gets no Keycloak: the test can switch off the node of any instance
start_surroundings() {
  kubectl create namespace postgresql --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: database, namespace: postgresql, labels: {app: database}}
spec:
  nodeName: ${CLUSTER_NODES[0]}
  containers:
    - name: postgres
      image: $DATABASE_IMAGE
      env:
        - {name: POSTGRES_DB, value: keycloak}
        - {name: POSTGRES_USER, value: keycloak_owner}
        - {name: POSTGRES_PASSWORD, value: $ADMIN_PASSWORD}
      readinessProbe: {exec: {command: [pg_isready, -h, 127.0.0.1]}, periodSeconds: 1}
---
apiVersion: v1
kind: Service
metadata: {name: postgresql-rw, namespace: postgresql}
spec: {selector: {app: database}, ports: [{port: 5432}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: postgresql}
spec:
  nodeName: ${CLUSTER_NODES[0]}
  terminationGracePeriodSeconds: 1
  containers: [{name: client, image: $CLIENT_TOOLS_IMAGE, command: [sleep, infinity]}]
---
apiVersion: v1
kind: Secret
metadata: {name: keycloak, namespace: keycloak}
stringData: {KC_DB_USERNAME: keycloak_owner, KC_DB_PASSWORD: $ADMIN_PASSWORD, KC_BOOTSTRAP_ADMIN_PASSWORD: $ADMIN_PASSWORD}
YAML
  kubectl -n postgresql wait pod/database pod/client --for=condition=Ready --timeout=90s >/dev/null
  kubectl cordon "${CLUSTER_NODES[0]}" >/dev/null
}

# Only what the test cluster lacks is different: the digest (load_images brings a tag), Prometheus and memory
install_keycloak() {
  local chart repository version
  chart=$(source_field '["chart"]')
  repository=$(source_field '["repoURL"]')
  version=$(source_field '["targetRevision"]')
  keycloak_values | helm upgrade --install "$chart" "$chart" --repo "$repository" --version "$version" --namespace keycloak \
    --values - --set image.digest= --set serviceMonitor.enabled=false --set resources.requests.memory=512Mi >/dev/null
}

is_running_twice() { [[ $(keycloak get statefulset keycloak -o jsonpath='{.status.readyReplicas}') == "$INSTANCES" ]]; }

# wait_until <seconds> <command>...: false when the time is over
wait_until() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < end)) || return 1
    sleep 1
  done
}

pod_nodes() { keycloak get pods -l app.kubernetes.io/name=keycloakx -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}'; }

pod_address() { keycloak get pod "$1" -o jsonpath='{.status.podIP}'; }

# request_token <host> <form fields>: the answer of Keycloak, empty when it refuses or does not answer
request_token() {
  kubectl -n postgresql exec client -- wget -q -T 5 -O - --post-data "client_id=admin-cli&$2" "http://$1/$TOKEN_PATH" 2>/dev/null || true
}

log_in() { request_token "$1" "grant_type=password&username=admin&password=$ADMIN_PASSWORD"; }

can_log_in() { [[ $(log_in keycloak-http.keycloak) == *access_token* ]]; }

test_cluster() {
  local nodes instance view
  nodes=$(pod_nodes | sort -u | grep -c . || true)
  assert_equals "both instances run on different nodes" "$INSTANCES" "$nodes"
  for instance in keycloak-0 keycloak-1; do
    view=$(keycloak logs "$instance" 2>/dev/null | grep -E 'ISPN000094|ISPN000093' | tail -1 || true)
    assert_contains "$instance sees a cluster of two" "($INSTANCES)" "$view"
  done
}

test_shared_session() {
  local first second refresh_token
  first=$(pod_address keycloak-0)
  second=$(pod_address keycloak-1 2>/dev/null || true)
  refresh_token=$(log_in "$first:8080" | sed -nE 's/.*"refresh_token":"([^"]+)".*/\1/p')
  assert_contains "a session of the first instance is valid at the second" "access_token" \
    "$(request_token "$second:8080" "grant_type=refresh_token&refresh_token=$refresh_token")"
}

# One line per pod: <revision> <ready>
pod_revisions() {
  keycloak get pods -l app.kubernetes.io/name=keycloakx \
    -o jsonpath='{range .items[*]}{.metadata.labels.controller-revision-hash} {.status.containerStatuses[0].ready}{"\n"}{end}'
}

# has_mixed_versions <old revision>: a new instance answers while an old one still exists
has_mixed_versions() {
  local revisions
  revisions=$(pod_revisions)
  grep -q "^$1 " <<<"$revisions" && grep -v "^$1 " <<<"$revisions" | grep -q ' true$'
}

is_changed() {
  [[ $(keycloak get statefulset keycloak -o jsonpath='{.status.updatedReplicas} {.status.readyReplicas}') == "$INSTANCES $INSTANCES" ]] &&
    ! grep -q "^$1 " <<<"$(pod_revisions)"
}

test_change_replaces_both() {
  local old_revision end mixed=no
  old_revision=$(keycloak get statefulset keycloak -o jsonpath='{.status.currentRevision}')
  keycloak set env statefulset/keycloak TEST_CHANGE=done >/dev/null
  end=$((SECONDS + START_SECONDS))
  until is_changed "$old_revision" || ((SECONDS >= end)); do
    if has_mixed_versions "$old_revision"; then mixed=yes; fi
    sleep 1
  done
  assert_equals "a change never mixes the old and the new version" "no" "$mixed"
  assert_equals "both instances get the change by themselves" "done done" \
    "$(keycloak get pods -l app.kubernetes.io/name=keycloakx -o jsonpath='{.items[*].spec.containers[0].env[?(@.name=="TEST_CHANGE")].value}')"
}

test_lost_node() {
  local node started status=0
  node=$(keycloak get pod keycloak-0 -o jsonpath='{.spec.nodeName}')
  docker stop -t 0 "$node" >/dev/null
  started=$SECONDS
  # One good answer is not enough: the Service still sends requests to the lost pod at first
  wait_until "$MAX_LOGIN_GAP_SECONDS" logs_in_steadily || status=1
  pass_or_fail "the login works again within $MAX_LOGIN_GAP_SECONDS s after a node is lost ($((SECONDS - started)) s)" "$status"
}

logs_in_steadily() {
  local attempt
  for attempt in 1 2 3 4 5; do
    can_log_in || return 1
  done
}

main() {
  create_test_cluster
  load_images "$DATABASE_IMAGE" "$CLIENT_TOOLS_IMAGE" "$(keycloak_image)"
  start_surroundings
  install_keycloak
  wait_until "$START_SECONDS" is_running_twice || log "Keycloak does not run twice"
  test_cluster
  test_shared_session
  test_change_replaces_both
  test_lost_node
  finish_tests
}

main "$@"
