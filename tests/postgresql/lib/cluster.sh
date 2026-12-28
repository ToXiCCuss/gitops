#!/usr/bin/env bash
# Sourced by the tests that need Kubernetes: a local k3d cluster with three nodes and the manifests of
# kubernetes/databases. Needs Docker, k3d, kubectl, helm and python with PyYAML. containers.sh is sourced before.
# The kubeconfig of the user is never read or changed. KEEP_TEST_CLUSTER=1 leaves the cluster for the next test.

readonly CLUSTER_NAME="${TEST_CLUSTER_NAME:-gitops-postgresql}"
readonly CLUSTER_NODES=("k3d-$CLUSTER_NAME-server-0" "k3d-$CLUSTER_NAME-agent-0" "k3d-$CLUSTER_NAME-agent-1")
# The version of the new cluster (ansible/roles/k3s)
readonly K3S_IMAGE="rancher/k3s:v1.37.4-k3s1"
# What this version of k3s starts by itself
readonly K3S_COMPONENT_IMAGES=(rancher/mirrored-coredns-coredns:1.15.0 rancher/local-path-provisioner:v0.0.38
  rancher/klipper-helm:v0.14.2-build20261207 rancher/mirrored-library-busybox:1.37.0)
readonly POSTGRESQL_IMAGES=(ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0)
readonly MANIFESTS="$REPOSITORY_ROOT/kubernetes/databases"
readonly NAMESPACE="postgresql"
readonly CLIENT_POD="test-client"

KUBECONFIG_DIRECTORY=$(mktemp -d)
export KUBECONFIG="$KUBECONFIG_DIRECTORY/config"
if command -v cygpath >/dev/null; then
  KUBECONFIG=$(cygpath -m "$KUBECONFIG")
fi

delete_test_cluster() {
  k3d cluster delete "$CLUSTER_NAME" >/dev/null 2>&1
}

clean_up_cluster_test() {
  # A test that stopped in the middle may have left a node frozen or switched off
  docker unpause "${CLUSTER_NODES[@]}" >/dev/null 2>&1 || true
  docker start "${CLUSTER_NODES[@]}" >/dev/null 2>&1 || true
  if [[ -z ${KEEP_TEST_CLUSTER:-} ]]; then
    delete_test_cluster
  fi
  rm -rf "$KUBECONFIG_DIRECTORY"
}

create_test_cluster() {
  trap clean_up_cluster_test EXIT
  if ! k3d cluster list "$CLUSTER_NAME" >/dev/null 2>&1; then
    k3d cluster create "$CLUSTER_NAME" --image "$K3S_IMAGE" --agents 2 --no-lb --timeout 120s \
      --kubeconfig-update-default=false --kubeconfig-switch-context=false \
      --k3s-arg '--disable=traefik,metrics-server@server:0' >/dev/null 2>&1
  fi
  k3d kubeconfig get "$CLUSTER_NAME" >"$KUBECONFIG"
  load_images "${K3S_COMPONENT_IMAGES[@]}"
  run_dns_twice
}

# load_images <image>...: takes them from the local Docker, so a new cluster does not download them again on every node
load_images() {
  local image pulls=()
  for image in "$@"; do
    docker image inspect "$image" >/dev/null 2>&1 || { docker pull -q "$image" >/dev/null & pulls+=($!); }
  done
  ((${#pulls[@]} == 0)) || wait "${pulls[@]}"
  k3d image import --cluster "$CLUSTER_NAME" "$@" >/dev/null 2>&1
}

# As in the real cluster. With one pod a lost node can take the DNS with it
run_dns_twice() {
  local end=$((SECONDS + 90))
  kubectl apply -f "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-coredns-replicas.yaml")" >/dev/null
  until [[ $(kubectl -n kube-system get deployment coredns -o jsonpath='{.status.readyReplicas}' 2>/dev/null) == 2 ]]; do
    ((SECONDS < end)) || { log "CoreDNS does not run twice"; exit 1; }
    sleep 1
  done
}

kube() { kubectl -n "$NAMESPACE" "$@"; }

# application_field <file> <python expression on the Application a>
application_field() {
  python -I -c 'import sys, yaml
a = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
sys.stdout.reconfigure(newline="\n")
print(eval(sys.argv[2]))' "$(native_path "$1")" "$2" | tr -d '\r'
}

native_path() {
  if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi
}

# Installs the operator with the chart, version and values of its Application
install_operator() {
  local application="$MANIFESTS/helm/cloudnative-pg.yaml" source='a["spec"]["source"]' chart repository version
  chart=$(application_field "$application" "${source}[\"chart\"]")
  repository=$(application_field "$application" "${source}[\"repoURL\"]")
  version=$(application_field "$application" "${source}[\"targetRevision\"]")
  application_field "$application" "${source}[\"plugin\"][\"env\"][0][\"value\"]" |
    helm upgrade --install "$chart" "$chart" --repo "$repository" --version "$version" --namespace cnpg-system --create-namespace \
      --wait --timeout 120s --values - >/dev/null
}

# apply_manifest <file>: the webhook of the operator needs a moment after the start
apply_manifest() {
  local attempt
  for attempt in 1 2 3 4 5 6; do
    # Without the digests: load_images can only bring a tag into the cluster
    if sed 's/@sha256:[0-9a-f]*//' "$1" | kubectl apply --server-side -f - >/dev/null 2>"$KUBECONFIG_DIRECTORY/error"; then return 0; fi
    sleep 5
  done
  log "cannot apply $1 ($attempt attempts): $(cat "$KUBECONFIG_DIRECTORY/error")"
  return 1
}

wait_until_ready() { kube wait cluster/postgresql --for=condition=Ready --timeout="${1:-240s}" >/dev/null; }

# start_client_pod [node]: a pod with psql that logs in as the CronJob does
start_client_pod() {
  kube delete pod "$CLIENT_POD" --ignore-not-found --grace-period=1 >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $CLIENT_POD, namespace: $NAMESPACE}
spec:
  nodeName: ${1:-${CLUSTER_NODES[0]}}
  terminationGracePeriodSeconds: 1
  containers:
    - name: client
      image: alpine:3.25
      command: [sh, -c, "apk add --no-cache -q bash postgresql18-client && touch /tmp/ready && sleep infinity"]
      readinessProbe: {exec: {command: [test, -f, /tmp/ready]}, periodSeconds: 1}
      env:
        - {name: PGHOST, value: postgresql-rw.postgresql.svc.cluster.local}
        - {name: PGUSER, value: postgres}
        - {name: PGDATABASE, value: postgres}
        - {name: PGSSLMODE, value: verify-full}
        - {name: PGSSLROOTCERT, value: /ca/ca.crt}
        - {name: PGCONNECT_TIMEOUT, value: "3"}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: postgresql-superuser, key: password}}
      volumeMounts: [{name: ca, mountPath: /ca}]
  volumes: [{name: ca, secret: {secretName: postgresql-ca, items: [{key: ca.crt, path: ca.crt}]}}]
YAML
  kube wait "pod/$CLIENT_POD" --for=condition=Ready --timeout=60s >/dev/null
}

# cluster_sql <database> <statement>
cluster_sql() { kube exec "$CLIENT_POD" -- psql -qAt -v ON_ERROR_STOP=1 -d "$1" -c "$2" 2>&1; }

# A kept cluster still has the databases of the test before
delete_databases_of_earlier_test() {
  if kube get cluster postgresql >/dev/null 2>&1; then
    kube delete cluster postgresql --wait >/dev/null
    kube wait pod --selector cnpg.io/cluster=postgresql --for=delete --timeout=60s >/dev/null 2>&1 || true
  fi
}

# Everything of kubernetes/databases that runs PostgreSQL, and a client. After create_test_cluster
deploy_postgresql() {
  load_images "${POSTGRESQL_IMAGES[@]}"
  kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  install_operator
  apply_manifest "$MANIFESTS/kubectl/kube-postgresql-network-policy.yaml"
  apply_manifest "$MANIFESTS/kubectl/kube-postgresql.yaml"
  wait_until_ready
  start_client_pod
}
