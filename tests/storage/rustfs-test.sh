#!/usr/bin/env bash
# scripts/storage/setup_rustfs.sh and restore_buckets.sh against a local RustFS and Vault: the pod login, buckets and
# rights, the restore from a folder that stands for pCloud, and what must not happen. Needs Docker and python with PyYAML.
# Usage: rustfs-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly RUSTFS="gitops-test-storage-rustfs"
readonly CONSOLE="gitops-test-storage-console"
readonly VAULT="gitops-test-storage-vault"
readonly CLIENT="gitops-test-storage-client"
readonly STORAGE_IMAGE="gitops-test-storage-client"
readonly VAULT_IMAGE="hashicorp/vault:2.2.2"
readonly ROOT_ACCESS_KEY="testroot"
# Base64 like the real one
readonly ROOT_SECRET_KEY="only+for/this+test/0000000000000="
readonly SOURCE="/pcloud/nodecw"

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# The image of the manifest, so that the test runs what is deployed
rustfs_image() { sed -n 's/^ *image: \(rustfs\/.*\)$/\1/p' "$REPOSITORY_ROOT/kubernetes/storage/kubectl/kube-rustfs.yaml"; }

# The environment of the manifest as NAME=value lines, without what comes from Secrets
rustfs_environment() {
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if o and o["kind"] == "StatefulSet":
        for e in o["spec"]["template"]["spec"]["containers"][0]["env"]:
            if "value" in e: print(e["name"] + "=" + e["value"])' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/storage/kubectl/kube-rustfs.yaml")"
}

policy_of() {
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if o and o["kind"] == "Policy" and o["metadata"]["name"] == sys.argv[2]: print(o["spec"]["policy"])' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-vault-config.yaml")" "$1"
}

vault_command() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN=root "$VAULT" vault "$@"; }

in_client() { docker exec -i "$CLIENT" bash -euo pipefail -c "$1"; }

# rclone as root of RustFS
s3() { docker exec -e RCLONE_LOG_LEVEL=ERROR "$CLIENT" rclone "$@"; }

start_services() {
  docker build -q -t "$STORAGE_IMAGE" - <"$REPOSITORY_ROOT/tests/storage/client.Dockerfile" >/dev/null
  start_network gitops-test-storage
  start_plain "$RUSTFS" "$(rustfs_image)" -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 \
    -e RUSTFS_ACCESS_KEY="$ROOT_ACCESS_KEY" -e RUSTFS_SECRET_KEY="$ROOT_SECRET_KEY" --tmpfs /data:uid=10001,gid=10001
  start_plain "$VAULT" "$VAULT_IMAGE" -e VAULT_DEV_ROOT_TOKEN_ID=root -e VAULT_DEV_LISTEN_ADDRESS=0.0.0.0:8200
  CONTAINERS+=("$CLIENT")
  docker run -d --name "$CLIENT" --network "$TEST_NETWORK" \
    -e S3_ENDPOINT="http://$RUSTFS:9000" -e VAULT_ADDR="http://$VAULT:8200" -e VAULT_KUBERNETES_ROLE=rustfs_setup \
    -e VAULT_KUBERNETES_TOKEN_FILE=/tmp/token -e RESTORE_SOURCE="$SOURCE" \
    -e RUSTFS_ACCESS_KEY="$ROOT_ACCESS_KEY" -e RUSTFS_SECRET_KEY="$ROOT_SECRET_KEY" \
    -e RCLONE_CONFIG_RUSTFS_TYPE=s3 -e RCLONE_CONFIG_RUSTFS_PROVIDER=Other -e RCLONE_CONFIG_RUSTFS_ENDPOINT="http://$RUSTFS:9000" \
    -e RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID="$ROOT_ACCESS_KEY" -e RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY="$ROOT_SECRET_KEY" \
    "$STORAGE_IMAGE" sleep infinity >/dev/null
  docker exec "$CLIENT" mkdir -p "$WORK_DIR"
  tar -C "$REPOSITORY_ROOT" -cf - scripts storage | docker exec -i "$CLIENT" tar -C "$WORK_DIR" -xf -
  in_client "find $WORK_DIR -type f -exec sed -i 's/\r\$//' {} +"
}

start_plain() {
  local name=$1 image=$2
  shift 2
  CONTAINERS+=("$name")
  docker run -d --name "$name" --network "$TEST_NETWORK" "$@" "$image" >/dev/null
}

# The login of a pod without Kubernetes: the method jwt takes the same request as the method kubernetes
prepare_vault() {
  local engine attempt=0
  until vault_command status >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    ((attempt < START_ATTEMPTS)) || { log "Vault does not start"; exit 1; }
    sleep 1
  done
  in_client 'encode() { openssl base64 -A | tr "+/" "-_" | tr -d "="; }
    openssl genrsa -out /tmp/key.pem 2048 2>/dev/null
    body="$(printf "{\"alg\":\"RS256\",\"typ\":\"JWT\"}" | encode).$(printf "{\"sub\":\"pod\",\"aud\":\"test\",\"nbf\":%s,\"exp\":%s}" $(($(date +%s) - 60)) $(($(date +%s) + 3600)) | encode)"
    echo "$body.$(printf %s "$body" | openssl dgst -sha256 -sign /tmp/key.pem -binary | encode)" >/tmp/token'
  vault_command auth enable -path=kubernetes jwt >/dev/null
  in_client 'openssl rsa -in /tmp/key.pem -pubout 2>/dev/null' | vault_command write auth/kubernetes/config jwt_validation_pubkeys=- >/dev/null
  vault_command write auth/kubernetes/role/rustfs_setup role_type=jwt user_claim=sub bound_audiences=test token_policies=rustfs-setup >/dev/null
  policy_of rustfs-setup | vault_command policy write rustfs-setup - >/dev/null
  for engine in argocd dev prod; do vault_command secrets enable -path="$engine" -version=2 kv >/dev/null; done
  vault_command kv put argocd/rustfs RUSTFS_ACCESS_KEY="$ROOT_ACCESS_KEY" RUSTFS_SECRET_KEY="$ROOT_SECRET_KEY" >/dev/null
  vault_command kv put dev/er-launcher-service other=stays >/dev/null
  # A key that exists already, like all of them after the restore of Vault
  vault_command kv put argocd/s3/vault access_key=OLDKEYOFVAULT0000000 secret_key=old-secret-of-this-test-0000000000000000 >/dev/null
}

all_keys() {
  local name
  for name in $(in_client "jq -r '.identities[].name' $WORK_DIR/storage/identities.json"); do
    vault_command kv get -field=access_key "argocd/s3/$name"
    vault_command kv get -field=secret_key "argocd/s3/$name"
  done
}

# What the last night of the old server left in pCloud: a bucket is a folder
fill_source() {
  in_client "mkdir -p $SOURCE/databases/restic/data $SOURCE/databases/restic/locks $SOURCE/databases/restic-dev $SOURCE/vault/raft $SOURCE/netbird/restic $SOURCE/forgejo/restic $SOURCE/valheim/restic $SOURCE/er-launcher $SOURCE/er-launcher-dev $SOURCE/backups
    for n in \$(seq 1 40); do echo \"pack \$n\" >$SOURCE/databases/restic/data/\$n; done
    echo config >$SOURCE/databases/restic/config; echo repository >$SOURCE/databases/restic-dev/config; echo snapshot >$SOURCE/vault/raft/config; echo lock >$SOURCE/databases/restic/locks/a
    echo repository >$SOURCE/forgejo/restic/config; echo 'Käse' >'$SOURCE/er-launcher/Käse mit Löchern.zip'; echo repository >$SOURCE/netbird/restic/config; echo repository >$SOURCE/valheim/restic/config; echo gone >$SOURCE/backups/a"
}

run_script() { in_client "$WORK_DIR/scripts/storage/$1" 2>&1; }

check_setup() {
  local output status=0 keys
  output=$(run_script setup_rustfs.sh) || status=$?
  assert_equals "the setup succeeds" 0 "$status"
  ((status == 0)) || { log "$output"; finish_tests; }
  assert_equals "the declared buckets exist" "$(in_client "jq -r '.buckets[]' $WORK_DIR/storage/identities.json | sort")" "$(s3 lsf RUSTFS: | tr -d / | sort)"
  assert_equals "an existing key stays" OLDKEYOFVAULT0000000 "$(vault_command kv get -field=access_key argocd/s3/vault)"
  assert_equals "the keys reach the app" "$(vault_command kv get -field=access_key argocd/s3/er-launcher-dev)" \
    "$(vault_command kv get -field=launcher.storage.access-key dev/er-launcher-service)"
  assert_equals "and its other secrets stay" stays "$(vault_command kv get -field=other dev/er-launcher-service)"
  keys=$(all_keys)
  status=0
  output=$(run_script setup_rustfs.sh) || status=$?
  assert_equals "a second setup succeeds" 0 "$status"
  assert_equals "and changes no key" "$keys" "$(all_keys)"
}

# curl signs a "+" in the access key in another way than RustFS, which then answers "does not exist"
check_unusable_root_key() {
  local output status=0
  vault_command kv patch argocd/rustfs RUSTFS_ACCESS_KEY="test+root" >/dev/null
  output=$(run_script setup_rustfs.sh) || status=$?
  assert_equals "a root access key with special characters is refused" 1 "$status"
  assert_contains "with the reason" "letters and digits" "$output"
  vault_command kv patch argocd/rustfs RUSTFS_ACCESS_KEY="$ROOT_ACCESS_KEY" >/dev/null
}

check_restore() {
  local output status=0
  output=$(in_client "RESTORE_SOURCE=/pcloud/missing $WORK_DIR/scripts/storage/restore_buckets.sh" 2>&1) || status=$?
  assert_equals "a missing source fails" 1 "$status"
  assert_equals "and nothing is written" "" "$(s3 lsf -R --files-only RUSTFS:)"

  status=0
  output=$(in_client "mv $SOURCE/vault/raft /tmp/raft; status=0; $WORK_DIR/scripts/storage/restore_buckets.sh || status=\$?; mv /tmp/raft $SOURCE/vault/raft; exit \$status" 2>&1) || status=$?
  assert_equals "a source without a repository fails" 1 "$status"
  assert_contains "it is named" "vault/raft" "$output"
  assert_equals "and nothing is written then" "" "$(s3 lsf -R --files-only RUSTFS:)"

  status=0
  output=$(in_client "mv $SOURCE/databases/restic-dev /tmp/dev; status=0; $WORK_DIR/scripts/storage/restore_buckets.sh || status=\$?; mv /tmp/dev $SOURCE/databases/restic-dev; exit \$status" 2>&1) || status=$?
  assert_equals "a source without the repository of the dev database fails" 1 "$status"
  assert_contains "it is named too" "databases/restic-dev" "$output"

  # A run is aborted in the third bucket: the two before it are complete
  status=0
  in_client "mkdir -p /tmp/bin; printf '#!/bin/bash\n[[ \"\$*\" != copy*/forgejo* ]] || exit 1\nexec /usr/bin/rclone \"\$@\"\n' >/tmp/bin/rclone; chmod +x /tmp/bin/rclone; PATH=/tmp/bin:\$PATH $WORK_DIR/scripts/storage/restore_buckets.sh" >/dev/null 2>&1 || status=$?
  assert_equals "a run that breaks off fails" 1 "$status"
  assert_equals "every bucket to restore carries the mark until all are complete" 6 "$(s3 lsf -R --files-only RUSTFS: | grep -c '/.restore-in-progress$')"
  status=0
  output=$(run_script restore_buckets.sh) || status=$?
  assert_equals "the restore succeeds, also after an aborted one" 0 "$status"
  ((status == 0)) || log "$output"
  assert_equals "all files are there, without the locks and the undeclared bucket" \
    "$(in_client "cd $SOURCE && find databases vault netbird forgejo valheim er-launcher -type f | grep -v /locks/ | sort")" "$(s3 lsf -R --files-only RUSTFS: | sort)"
  assert_equals "with their content" "Käse" "$(s3 cat 'RUSTFS:er-launcher/Käse mit Löchern.zip')"
  assert_contains "the bucket without files is named" er-launcher-dev "$output"
}

check_second_restore() {
  local before status=0
  s3 deletefile RUSTFS:databases/restic/data/7
  before=$(s3 lsf -R --files-only --format pst RUSTFS: | sort)
  run_script restore_buckets.sh >/dev/null || status=$?
  assert_equals "a second restore refuses" 1 "$status"
  assert_equals "and changes no object" "$before" "$(s3 lsf -R --files-only --format pst RUSTFS: | sort)"
}

# Keycloak needs the cluster, so it may start later than RustFS: the S3 must not wait for it
check_start_without_keycloak() {
  local variables=() line providers="" attempt=0
  while IFS= read -r line; do variables+=(-e "$line"); done < <(rustfs_environment)
  start_plain "$CONSOLE" "$(rustfs_image)" "${variables[@]}" -e RUSTFS_IDENTITY_OPENID_CLIENT_SECRET=test \
    -e RUSTFS_ACCESS_KEY="$ROOT_ACCESS_KEY" -e RUSTFS_SECRET_KEY="$ROOT_SECRET_KEY" --tmpfs /data:uid=10001,gid=10001
  # The login is ready a moment after the S3
  until providers=$(in_client "curl -fs -m 5 http://$CONSOLE:9001/rustfs/admin/v3/oidc/providers" 2>/dev/null) || ((attempt == START_ATTEMPTS)); do
    attempt=$((attempt + 1))
    sleep 1
  done
  assert_contains "the S3 starts without Keycloak" 200 "$(in_client "curl -s -m 5 -o /dev/null -w '%{http_code}' http://$CONSOLE:9000/health" 2>&1 || true)"
  assert_contains "the console is served" 200 "$(in_client "curl -s -m 5 -o /dev/null -w '%{http_code}' http://$CONSOLE:9001/rustfs/console/" 2>&1 || true)"
  assert_contains "and offers the login of Keycloak" Keycloak "$providers"
}

main() {
  start_services
  check_start_without_keycloak
  prepare_vault
  fill_source
  check_setup
  check_unusable_root_key
  check_restore
  check_second_restore
  finish_tests
}

main "$@"
