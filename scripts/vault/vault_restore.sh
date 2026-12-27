#!/usr/bin/env bash
# Restores the newest Raft snapshot of the restic repository into the empty Vault of the cluster (docs/vault.md, "Restore
# into the cluster"). Afterwards Vault has the data, unseal keys and tokens of the backed-up one, pods can log in, and the
# Secret of vault-unsealer exists. Needs kubectl, restic and jq, and rclone when the repository is in pCloud.
#
# It only fills a Vault that was never initialised. A second run on the same Vault refuses.
#
# Usage: RESTIC_REPOSITORY=<repository> vault_restore.sh [--finish]
#   --finish   leaves the data alone and only repeats the steps after it: unseal, login of the pods, Secret of the
#              unsealer. For a run that stopped there, e.g. because of a mistyped key
# Asks for the password of the repository (or takes RESTIC_PASSWORD), the five unseal keys and the root token.
set -euo pipefail

readonly NAMESPACE="vault"
readonly POD="vault-0"
readonly SNAPSHOT_TAG="vault"
readonly SNAPSHOT_FILE="/dump/vault.snap"
readonly KEY_COUNT=5
readonly KEY_THRESHOLD=3
readonly UNSEALER="vault-unsealer"
readonly UNSEALER_SECRET="vault-unsealer-config"
readonly API_SERVER="https://kubernetes.default.svc:443"
readonly WAIT_SECONDS=120
readonly EXIT_USAGE=2

UNSEAL_KEYS=()
ROOT_TOKEN=""
WORK_DIRECTORY=""

log() { echo "$*" >&2; }

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "$EXIT_USAGE"
}

clean_up() { [[ -z $WORK_DIRECTORY ]] || rm -rf "$WORK_DIRECTORY"; }

require_tools() {
  local tool
  for tool in kubectl jq "$@"; do
    command -v "$tool" >/dev/null || die "$tool is missing"
  done
}

in_pod() { kubectl -n "$NAMESPACE" exec -i "$POD" -c vault -- "$@"; }

# with_token <token> <shell command>: runs the command in the pod. The token is the first line of stdin, so that it is in no
# process list; what the caller pipes in follows it
with_token() {
  { printf '%s\n' "$1" && cat; } | in_pod sh -ec "read -r VAULT_TOKEN; export VAULT_TOKEN; $2"
}

# vault status ends with 2 while sealed, which is no error here. Without /dev/null it would swallow the answers of the operator
status_field() { { in_pod vault status -format=json </dev/null || true; } 2>/dev/null | jq -r ".$1"; }

wait_for_status() {
  local field=$1 expected=$2 end=$((SECONDS + WAIT_SECONDS))
  until [[ $(status_field "$field" 2>/dev/null || true) == "$expected" ]]; do
    ((SECONDS < end)) || die "Vault does not reach $field=$expected"
    sleep 1
  done
}

wait_for_leader() {
  local end=$((SECONDS + WAIT_SECONDS))
  until with_token "$1" "vault token lookup" </dev/null >/dev/null 2>&1; do
    ((SECONDS < end)) || die "Vault does not accept the token (mistyped, or no leader)"
    sleep 1
  done
}

confirm_target() {
  local answer
  log "Cluster: $(kubectl config current-context) with the nodes $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')"
  read -rp "Type the namespace of the Vault to restore ($NAMESPACE): " answer
  [[ $answer == "$NAMESPACE" ]] || die "not confirmed, nothing changed"
}

# ask_secret <question>: sets ANSWER
ask_secret() {
  read -rsp "$1: " ANSWER || die "no answer"
  log ""
  [[ -n $ANSWER ]] || die "an empty value is not possible"
}

ask_secrets() {
  local number
  if [[ $1 == true && -z ${RESTIC_PASSWORD:-} ]]; then
    ask_secret "Password of the restic repository"
    export RESTIC_PASSWORD="$ANSWER"
  fi
  for ((number = 1; number <= KEY_COUNT; number++)); do
    ask_secret "Unseal key $number"
    UNSEAL_KEYS+=("$ANSWER")
  done
  ask_secret "Root token"
  ROOT_TOKEN=$ANSWER
}

download_snapshot() {
  log "== read the newest snapshot from $RESTIC_REPOSITORY"
  # Without a lock: the copy in pCloud must not be written to
  restic --no-lock snapshots --latest 1 --tag "$SNAPSHOT_TAG" >&2
  restic --no-lock dump --tag "$SNAPSHOT_TAG" latest "$SNAPSHOT_FILE" >"$WORK_DIRECTORY/vault.snap"
  [[ -s $WORK_DIRECTORY/vault.snap ]] || die "the snapshot is empty"
}

# The throwaway key is worthless after the restore: the snapshot brings the keys of the old Vault
restore_data() {
  local answer token
  log "== initialise with a throwaway key and load the snapshot"
  answer=$(in_pod vault operator init -format=json -key-shares=1 -key-threshold=1 </dev/null)
  token=$(jq -r .root_token <<<"$answer")
  jq -r '.unseal_keys_b64[0]' <<<"$answer" | tr -d '\n' | in_pod vault write sys/unseal key=- >/dev/null
  wait_for_leader "$token"
  with_token "$token" 'cat >/tmp/vault.snap; vault operator raft snapshot restore -force /tmp/vault.snap; rm -f /tmp/vault.snap' \
    <"$WORK_DIRECTORY/vault.snap" >/dev/null
}

# Until the restart Vault reports the throwaway key instead of the keys of the snapshot
restart_pod() {
  log "== restart $POD"
  kubectl -n "$NAMESPACE" delete pod "$POD" --wait >/dev/null
  wait_for_status n "$KEY_COUNT"
}

unseal() {
  local key
  log "== unseal"
  for key in "${UNSEAL_KEYS[@]:0:KEY_THRESHOLD}"; do
    [[ $(status_field sealed) == true ]] || break
    printf '%s' "$key" | in_pod vault write sys/unseal key=- >/dev/null || die "Vault refuses a key, start again with --finish"
  done
  wait_for_status sealed false
  wait_for_leader "$ROOT_TOKEN"
}

# The snapshot names the API server, CA and token of the old cluster. With disable_local_ca_jwt=false Vault uses its own
# ServiceAccount instead, which the chart allows to check tokens: nothing in the snapshot is bound to a cluster any more
connect_kubernetes_login() {
  log "== let Vault check the tokens of this cluster"
  with_token "$ROOT_TOKEN" "vault write auth/kubernetes/config kubernetes_host=$API_SERVER \
    kubernetes_ca_cert='' token_reviewer_jwt='' disable_local_ca_jwt=false" </dev/null >/dev/null
}

# Server-side, so that the keys are not copied into an annotation
create_unsealer_secret() {
  log "== Secret $UNSEALER_SECRET"
  printf '%s\n' "${UNSEAL_KEYS[@]}" | jq -Rn --arg name "$UNSEALER_SECRET" --arg namespace "$NAMESPACE" '{
      apiVersion: "v1", kind: "Secret", type: "Opaque",
      metadata: {name: $name, namespace: $namespace, labels: {"vault-unsealer.bakito.net/stateful-set": "vault"}},
      stringData: ([inputs] | to_entries | map({key: "unsealKey\(.key + 1)", value}) | from_entries)
    }' | kubectl apply --server-side -f - >/dev/null
}

# The unsealer reads the Secret only when it starts. On a new cluster it is installed after this script
restart_unsealer() {
  if kubectl -n "$NAMESPACE" get deployment "$UNSEALER" >/dev/null 2>&1; then
    log "== restart $UNSEALER"
    kubectl -n "$NAMESPACE" rollout restart "deployment/$UNSEALER" >/dev/null
  fi
}

main() {
  local restores_data=true
  case "${1:-}" in
    "") ;;
    --finish) restores_data=false ;;
    *) usage ;;
  esac
  (($# <= 1)) || usage
  require_tools
  if [[ $restores_data == true ]]; then
    require_tools restic
    [[ -n ${RESTIC_REPOSITORY:-} ]] || die "RESTIC_REPOSITORY is not set"
  fi
  confirm_target
  if [[ $(status_field initialized) != "$([[ $restores_data == true ]] && echo false || echo true)" ]]; then
    die "initialized is '$(status_field initialized)': without --finish Vault must be empty, with it restored"
  fi
  ask_secrets "$restores_data"
  WORK_DIRECTORY=$(mktemp -d)
  trap clean_up EXIT
  if [[ $restores_data == true ]]; then
    download_snapshot
    restore_data
    restart_pod
  fi
  unseal
  connect_kubernetes_login
  create_unsealer_secret
  restart_unsealer
  log "Vault is restored and unsealed"
}

main "$@"
