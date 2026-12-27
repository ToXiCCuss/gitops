#!/usr/bin/env bash
# scripts/vault/vault_restore.sh in a local k3d cluster with the chart and values of kubernetes/kube-vault.yaml: the
# snapshot of a Vault with other unseal keys arrives, pods can log in, three members are unsealed without help.
# Needs what tests/postgresql/lib/cluster.sh names.
# Usage: restore-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster, the next run starts with an empty Vault)
set -euo pipefail

readonly TEST_CLUSTER_NAME="gitops-vault"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly VAULT_APPLICATION="$REPOSITORY_ROOT/kubernetes/kube-vault.yaml"
readonly SOURCE="gitops-test-vault-source"
readonly OPERATOR="gitops-test-vault-operator"
readonly ENTRY_VALUE="value-of-the-old-vault"
readonly RESTIC_TEST_PASSWORD="only-for-this-test"
readonly WAIT_SECONDS=150
readonly RESTORE="$WORK_DIR/scripts/vault/vault_restore.sh"

SOURCE_KEYS=()
SOURCE_TOKEN=""

vault_pod() { kubectl -n vault exec -i "$1" -c vault -- "${@:2}"; }

unsealer_file() {
  local file="$REPOSITORY_ROOT/kubernetes/infra/helm/vault-unsealer.yaml"
  [[ -f $file ]] || file="$REPOSITORY_ROOT/kubernetes/parked/infra/helm/vault-unsealer.yaml"
  echo "$file"
}

wait_until() {
  local description=$1 end=$((SECONDS + WAIT_SECONDS))
  shift
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || { log "timeout: $description"; return 1; }
    sleep 2
  done
}

# install_vault <replicas>
install_vault() {
  application_field "$VAULT_APPLICATION" 'a["spec"]["source"]["plugin"]["env"][0]["value"]' |
    helm upgrade --install vault vault --repo https://helm.releases.hashicorp.com \
      --version "$(application_field "$VAULT_APPLICATION" 'a["spec"]["source"]["targetRevision"]')" \
      --namespace vault --create-namespace --force-conflicts --values - --set "server.ha.replicas=$1" >/dev/null
}

install_unsealer() {
  local file source='a["spec"]["sources"][0]'
  file=$(unsealer_file)
  application_field "$file" "${source}[\"plugin\"][\"env\"][0][\"value\"]" |
    helm upgrade --install vault-unsealer "oci://$(application_field "$file" "${source}[\"repoURL\"]")/vault-unsealer" \
      --version "$(application_field "$file" "${source}[\"targetRevision\"]")" --namespace vault --values - >/dev/null
}

# The answer of the initialisation stays in the container: fill_source runs in the background
read_source_secrets() {
  local answer
  answer=$(docker exec "$SOURCE" cat /tmp/init.json)
  mapfile -t SOURCE_KEYS < <(json_value "$answer" '"\n".join(o["unseal_keys_b64"])')
  SOURCE_TOKEN=$(json_value "$answer" 'o["root_token"]')
}

# json_value <json> <python expression on the object o>
json_value() {
  python -I -c 'import json, sys
sys.stdout.reconfigure(newline="\n")
o = json.loads(sys.argv[1])
print(eval(sys.argv[2]))' "$1" "$2"
}

# A Vault like the one of the old cluster: other keys, and a Kubernetes login that points to a server that is gone
fill_source() {
  local image key
  image="hashicorp/vault:$(helm show chart vault --repo https://helm.releases.hashicorp.com \
    --version "$(application_field "$VAULT_APPLICATION" 'a["spec"]["source"]["targetRevision"]')" | sed -n 's/^appVersion: *//p' | tr -d '"\r')"
  docker run -d --name "$SOURCE" --cap-add IPC_LOCK -e VAULT_ADDR=http://127.0.0.1:8200 -e SKIP_SETCAP=1 \
    -e 'VAULT_LOCAL_CONFIG={"storage":{"raft":{"path":"/vault/file","node_id":"old"}},"listener":{"tcp":{"address":"0.0.0.0:8200","tls_disable":true}},"api_addr":"http://127.0.0.1:8200","cluster_addr":"http://127.0.0.1:8201","disable_mlock":true}' \
    "$image" server >/dev/null
  wait_until "source Vault answers" docker exec "$SOURCE" sh -c 'vault status; [ $? -eq 2 ]'
  docker exec "$SOURCE" sh -c 'vault operator init -format=json -key-shares=5 -key-threshold=3 >/tmp/init.json'
  read_source_secrets
  for key in "${SOURCE_KEYS[@]:0:3}"; do docker exec "$SOURCE" vault operator unseal "$key" >/dev/null; done
  wait_until "source Vault is active" docker exec -e VAULT_TOKEN="$SOURCE_TOKEN" "$SOURCE" vault token lookup
  docker exec -i -e VAULT_TOKEN="$SOURCE_TOKEN" "$SOURCE" sh -e >/dev/null <<SH
vault secrets enable -path=argocd -version=2 kv
vault kv put argocd/test entry=$ENTRY_VALUE
echo 'path "argocd/data/*" { capabilities = ["read"] }' | vault policy write argocd -
vault auth enable kubernetes
vault write auth/kubernetes/config kubernetes_host=https://192.0.2.1:6443 token_reviewer_jwt=token.of.gone disable_local_ca_jwt=true
vault write auth/kubernetes/role/argocd bound_service_account_names=argocd-repo-server bound_service_account_namespaces=argocd policies=argocd ttl=24h audience=https://kubernetes.default.svc.cluster.local
vault operator raft snapshot save /tmp/vault.snap
SH
}

# A machine like nodecw01: kubectl (the one of k3s), restic, jq, and the repository with the snapshot
start_operator() {
  docker run -d --name "$OPERATOR" --network "k3d-$CLUSTER_NAME" -e KUBECONFIG=/root/kubeconfig \
    -e RESTIC_REPOSITORY=/repository -e RESTIC_PASSWORD="$RESTIC_TEST_PASSWORD" alpine:3.25 sleep infinity >/dev/null
  docker exec "$OPERATOR" apk add --no-cache -q bash restic jq procps
  copy_repository "$OPERATOR"
  docker exec "${CLUSTER_NODES[0]}" cat /bin/k3s | docker exec -i "$OPERATOR" sh -c 'cat >/usr/local/bin/k3s && chmod +x /usr/local/bin/k3s && ln -s k3s /usr/local/bin/kubectl'
  sed "s#server: .*#server: https://${CLUSTER_NODES[0]}:6443#" "$KUBECONFIG" | docker exec -i "$OPERATOR" sh -c 'cat >/root/kubeconfig'
  docker exec "$OPERATOR" restic init -q
  docker exec "$SOURCE" cat /tmp/vault.snap | docker exec -i "$OPERATOR" restic backup -q --tag vault --stdin --stdin-filename /dump/vault.snap
}

# run_restore <confirmation> [argument]...: types what the operator types. Prints everything the script says
run_restore() {
  local confirmation=$1
  shift
  printf '%s\n' "$confirmation" "${SOURCE_KEYS[@]}" "$SOURCE_TOKEN" | docker exec -i "$OPERATOR" "$RESTORE" "$@" 2>&1
}

# Every command line in the pod and on the machine of the operator while the restore runs
watch_processes() {
  while :; do
    docker exec "$OPERATOR" ps -eo args
    docker exec "${CLUSTER_NODES[0]}" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" " "'
    docker exec "${CLUSTER_NODES[1]}" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" " "'
    docker exec "${CLUSTER_NODES[2]}" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" " "'
  done >"$KUBECONFIG_DIRECTORY/processes" 2>/dev/null
}

read_entry() { printf '%s\n' "$SOURCE_TOKEN" | vault_pod "$1" sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; vault kv get -field=entry argocd/test' 2>&1; }

shares_of() { vault_pod "$1" vault status -format=json 2>/dev/null | python -I -c 'import json,sys; s=json.load(sys.stdin); print(s["sealed"], s["n"], s["t"], end="")'; }

is_unsealed() { [[ $(shares_of "$1") == "False 5 3" ]]; }

count_voters() {
  printf '%s\n' "$SOURCE_TOKEN" | vault_pod vault-0 sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; vault operator raft list-peers -format=json' |
    python -I -c 'import json,sys; print(sum(s["voter"] for s in json.load(sys.stdin)["data"]["config"]["servers"]), end="")'
}

has_three_voters() { [[ $(count_voters) == 3 ]]; }

# The login of the AVP plugin of Argo CD
login_as_argocd() {
  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
  kubectl -n argocd create serviceaccount argocd-repo-server --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
  kubectl -n argocd create token argocd-repo-server |
    vault_pod vault-0 sh -c 'VAULT_TOKEN=$(vault write -field=token auth/kubernetes/login role=argocd jwt=-); export VAULT_TOKEN; vault kv get -field=entry argocd/test' 2>&1
}

check_restore() {
  local output status=0 secret watcher
  output=$(run_restore no) || status=$?
  assert_equals "without the confirmation the script stops" 1 "$status"
  assert_equals "and Vault is still empty" "True 0 0" "$(shares_of vault-0)"

  watch_processes &
  watcher=$!
  status=0
  output=$(run_restore vault) || status=$?
  kill "$watcher" 2>/dev/null || true
  assert_equals "the restore succeeds" 0 "$status"
  ((status == 0)) || { log "$output"; finish_tests; }
  assert_equals "the entry of the old Vault is there" "$ENTRY_VALUE" "$(read_entry vault-0)"
  assert_equals "unsealed, five keys, three needed" "False 5 3" "$(shares_of vault-0)"
  assert_equals "Argo CD logs in with its ServiceAccount" "$ENTRY_VALUE" "$(login_as_argocd)"
  for secret in "${SOURCE_KEYS[@]}" "$SOURCE_TOKEN"; do
    assert_not_contains "a secret is not in the output" "$secret" "$output"
    assert_not_contains "a secret is not in a process list" "$secret" "$(cat "$KUBECONFIG_DIRECTORY/processes")"
  done
}

check_second_run() {
  local status=0
  run_restore vault >/dev/null || status=$?
  assert_equals "a second restore refuses" 1 "$status"
  assert_equals "and changes nothing" "$ENTRY_VALUE" "$(read_entry vault-0)"
  status=0
  run_restore vault --finish >/dev/null || status=$?
  assert_equals "--finish can be repeated" 0 "$status"
}

check_three_members() {
  install_vault 3
  wait_until "three voters" has_three_voters || true
  assert_equals "three members are voters" 3 "$(count_voters)"
  kubectl -n vault delete pod vault-1 --wait >/dev/null
  wait_until "vault-1 is unsealed" is_unsealed vault-1 || true
  assert_equals "a restarted member is unsealed without help" "False 5 3" "$(shares_of vault-1)"
  assert_equals "and has the data" "$ENTRY_VALUE" "$(read_entry vault-1)"
}

# as_admin <shell command>: with the root token of the old Vault
as_admin() { printf '%s\n' "$SOURCE_TOKEN" | vault_pod vault-0 sh -c "read -r VAULT_TOKEN; export VAULT_TOKEN; $1" 2>&1; }

# The policy and the role as in Git, and the manifest with a repository on the disk of the node instead of the S3
deploy_snapshot_job() {
  local policy
  policy=$(python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if o and o["kind"] == "Policy" and o["metadata"]["name"] == "vault-snapshot": print(o["spec"]["policy"])' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-vault-config.yaml")")
  as_admin "echo '$policy' | vault policy write vault_snapshot - && vault write auth/kubernetes/role/vault_snapshot \
    bound_service_account_names=vault-backup bound_service_account_namespaces=vault policies=vault_snapshot ttl=10m \
    audience=https://kubernetes.default.svc.cluster.local" >/dev/null
  kubectl -n vault create secret generic vault-backup --from-literal=RESTIC_PASSWORD="$RESTIC_TEST_PASSWORD" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
objects = list(yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")))
pod = next(o for o in objects if o["kind"] == "CronJob")["spec"]["jobTemplate"]["spec"]["template"]["spec"]
pod["nodeName"] = sys.argv[2]
pod["volumes"].append({"name": "repository", "hostPath": {"path": "/tmp/vault-repository", "type": "DirectoryOrCreate"}})
pod["containers"][0]["volumeMounts"].append({"name": "repository", "mountPath": "/repository"})
for variable in pod["containers"][0]["env"]:
    if variable["name"] == "RESTIC_REPOSITORY": variable["value"] = "/repository"
print(yaml.safe_dump_all(objects))' "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-vault-backup.yaml")" "${CLUSTER_NODES[0]}" | kubectl apply -f - >/dev/null
}

# The snapshot arrives in the repository without any token in a Secret, and it is one that a restore accepts
check_snapshot_job() {
  local output snapshot_file
  deploy_snapshot_job
  kubectl -n vault create job snapshot-without-repository --from=cronjob/vault-backup >/dev/null
  kubectl -n vault wait job/snapshot-without-repository --for=condition=Failed --timeout=60s >/dev/null 2>&1 || true
  assert_equals "without its repository the job fails" 1 "$(kubectl -n vault get job snapshot-without-repository -o jsonpath='{.status.failed}')"
  assert_equals "and creates no new one" "" "$(docker exec "${CLUSTER_NODES[0]}" ls /tmp/vault-repository)"

  docker exec "$OPERATOR" sh -c 'restic init -q -r /tmp/new/vault-repository && tar -C /tmp/new -cf - vault-repository' | docker exec -i "${CLUSTER_NODES[0]}" tar -C /tmp -xf -
  kubectl -n vault create job snapshot-now --from=cronjob/vault-backup >/dev/null
  kubectl -n vault wait job/snapshot-now --for=condition=Complete --timeout=90s >/dev/null 2>&1 || true
  output=$(kubectl -n vault logs job/snapshot-now 2>&1)
  assert_equals "the snapshot job succeeds" 1 "$(kubectl -n vault get job snapshot-now -o jsonpath='{.status.succeeded}')"
  assert_contains "it says so" "Backup finished" "$output"
  docker exec "${CLUSTER_NODES[0]}" tar -C /tmp -cf - vault-repository | docker exec -i "$OPERATOR" tar -C /tmp -xf -
  snapshot_file=$(docker exec "$OPERATOR" restic -q -r /tmp/vault-repository ls latest --tag vault | grep 'vault.snap$')
  assert_equals "the file has the name that the restore looks for" /dump/vault.snap "$snapshot_file"
  output=$(docker exec "$OPERATOR" sh -c "restic -q -r /tmp/vault-repository dump latest /dump/vault.snap |
    kubectl -n vault exec -i vault-0 -c vault -- sh -c 'cat >/tmp/job.snap; vault operator raft snapshot inspect /tmp/job.snap; rm /tmp/job.snap'" 2>&1)
  assert_contains "Vault can read it" "Index" "$output"
}

remove_all() {
  docker rm -f -v "$SOURCE" "$OPERATOR" >/dev/null 2>&1 || true
  clean_up_cluster_test
}

main() {
  docker rm -f -v "$SOURCE" "$OPERATOR" >/dev/null 2>&1 || true
  fill_source &
  local filling=$!
  create_test_cluster
  trap remove_all EXIT
  wait "$filling" || { log "the source Vault does not start"; exit 1; }
  load_images hashicorp/vault:2.2.2 hashicorp/vault-k8s:1.8.0 ghcr.io/bakito/vault-unsealer:v0.5.0
  kubectl delete namespace vault --ignore-not-found >/dev/null
  install_vault 1
  install_unsealer
  read_source_secrets
  start_operator
  wait_until "vault-0 runs" vault_pod vault-0 true
  check_restore
  check_second_run
  check_three_members
  check_snapshot_job
  finish_tests
}

main "$@"
