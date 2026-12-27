#!/usr/bin/env bash
# Sourced after cluster.sh: a Vault in dev mode with the login of the CronJob, and a Git server with this checkout.

readonly VAULT_TOKEN="only-for-this-test"
readonly VAULT_IMAGE="hashicorp/vault:1.21"
readonly GIT_POD="test-git"
readonly VAULT_CONFIG="$REPOSITORY_ROOT/kubernetes/parked/infra/kubectl/kube-vault-config.yaml"

# manifest_value <file> <kind> <name> <python expression on the object o>
manifest_value() {
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if o and o["kind"] == sys.argv[2] and o["metadata"]["name"] == sys.argv[3]:
        print(eval(sys.argv[4]))' "$(native_path "$1")" "$2" "$3" "$4" | tr -d '\r'
}

vault_command() { kubectl -n vault exec -i vault -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_TOKEN" vault "$@"; }

# start_vault <manifest with the KubernetesAuthEngineRole of the CronJob>
start_vault() {
  local role_file=$1 kind=KubernetesAuthEngineRole name=database-apply
  kubectl delete namespace vault --ignore-not-found >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: vault}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: vault, namespace: vault}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: test-vault}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: "system:auth-delegator"}
subjects: [{kind: ServiceAccount, name: vault, namespace: vault}]
---
apiVersion: v1
kind: Pod
metadata: {name: vault, namespace: vault, labels: {app: vault}}
spec:
  serviceAccountName: vault
  nodeName: ${CLUSTER_NODES[0]}
  containers:
    - name: vault
      image: $VAULT_IMAGE
      env:
        - {name: VAULT_DEV_ROOT_TOKEN_ID, value: $VAULT_TOKEN}
        - {name: VAULT_DEV_LISTEN_ADDRESS, value: "0.0.0.0:8200"}
      readinessProbe: {httpGet: {path: /v1/sys/health, port: 8200}, periodSeconds: 1}
---
apiVersion: v1
kind: Service
metadata: {name: vault, namespace: vault}
spec: {selector: {app: vault}, ports: [{port: 8200}]}
YAML
  kubectl -n vault wait pod/vault --for=condition=Ready --timeout=90s >/dev/null
  vault_command secrets enable -path=databases -version=2 kv >/dev/null
  vault_command auth enable kubernetes >/dev/null
  vault_command write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null
  manifest_value "$VAULT_CONFIG" Policy databases-write 'o["spec"]["policy"]' | vault_command policy write databases-write - >/dev/null
  vault_command write "auth/kubernetes/role/$(manifest_value "$role_file" "$kind" "$name" 'o["spec"]["name"]')" \
    bound_service_account_names="$(manifest_value "$role_file" "$kind" "$name" '",".join(o["spec"]["targetServiceAccounts"])')" \
    bound_service_account_namespaces="$(manifest_value "$role_file" "$kind" "$name" '",".join(o["spec"]["targetNamespaces"]["targetNamespaces"])')" \
    audience="$(manifest_value "$role_file" "$kind" "$name" 'o["spec"]["audience"]')" \
    policies="$(manifest_value "$role_file" "$kind" "$name" '",".join(o["spec"]["policies"])')" >/dev/null
}

# vault_reachable <true|false>: cuts the Service off, the data of the dev mode only lives in the pod
vault_reachable() {
  local app=vault
  [[ $1 == true ]] || app=nobody
  kubectl -n vault patch service vault -p "{\"spec\":{\"selector\":{\"app\":\"$app\"}}}" >/dev/null
}

vault_password() { vault_command kv get -field=password "databases/postgresql/$1" 2>/dev/null; }

# start_git_server <branch>
start_git_server() {
  kube delete pod "$GIT_POD" --ignore-not-found --grace-period=1 >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $GIT_POD, namespace: $NAMESPACE, labels: {app: $GIT_POD}}
spec:
  nodeName: ${CLUSTER_NODES[0]}
  terminationGracePeriodSeconds: 1
  containers:
    - name: git
      image: alpine:3.25
      command: [sh, -c, "apk add --no-cache -q git git-daemon && git init -q -b '$1' /srv/gitops && touch /tmp/ready && exec git daemon --reuseaddr --export-all --base-path=/srv"]
      readinessProbe: {exec: {command: [test, -f, /tmp/ready]}, periodSeconds: 1}
---
apiVersion: v1
kind: Service
metadata: {name: $GIT_POD, namespace: $NAMESPACE}
spec: {selector: {app: $GIT_POD}, ports: [{port: 9418}]}
YAML
  kube wait "pod/$GIT_POD" --for=condition=Ready --timeout=60s >/dev/null
  tar -C "$REPOSITORY_ROOT" -cf - scripts databases | kube exec -i "$GIT_POD" -- tar -C /srv/gitops -xf -
  kube exec "$GIT_POD" -- sh -c "find /srv/gitops -name .git -prune -o -type f -exec sed -i 's/\r\$//' {} +"
  commit_to_git true
}

# commit_to_git <shell command in the checkout>
commit_to_git() {
  kube exec "$GIT_POD" -- sh -c "cd /srv/gitops && $1 && git add -A && git -c user.name=test -c user.email=test@localhost commit -q --allow-empty -m test"
}
