#!/usr/bin/env bash
# The database scripts log in to Vault with the AppRole files of docker01 or, in the cluster, with the token of the
# ServiceAccount. Needs Docker. Usage: vault-login-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly CLIENT="gitops-test-vault-client"
readonly ROLE_ID="stub-role-id"
readonly SECRET_ID="stub-secret-id"
readonly SERVICE_ACCOUNT_TOKEN="stub-service-account-token"
readonly TOKEN_FILE="/tmp/service-account-token"
readonly USER_PASSWORD="stub-password"

# store_password [docker exec option]...: what db_create does for a new login
store_password() {
  docker exec "$CLIENT" rm -f /tmp/vault-requests.jsonl
  docker exec -e VAULT_ADDR=http://127.0.0.1:8200 "$@" "$CLIENT" bash -c "source $WORK_DIR/scripts/lib/database-common.sh
    require_vault_access && vault_store_password postgresql/shop_owner shop_owner $USER_PASSWORD" 2>&1
}

# request <number> <jq filter>
request() {
  docker exec "$CLIENT" sh -c "test -f /tmp/vault-requests.jsonl && sed -n '$1p' /tmp/vault-requests.jsonl | jq -c -r '$2'" || true
}

check_approle() {
  docker exec "$CLIENT" sh -c "mkdir -p /etc/gitops && echo $ROLE_ID >/etc/gitops/databases_role_id && echo $SECRET_ID >/etc/gitops/databases_secret_id"
  store_password >/dev/null || true
  assert_equals "AppRole: path" "/v1/auth/approle/login" "$(request 1 .path)"
  assert_equals "AppRole: body" "{\"role_id\":\"$ROLE_ID\",\"secret_id\":\"$SECRET_ID\"}" "$(request 1 .body)"
  assert_equals "AppRole: the password is stored" "/v1/databases/data/postgresql/shop_owner" "$(request 2 .path)"
  docker exec "$CLIENT" rm -r /etc/gitops
}

check_service_account() {
  local output
  docker exec "$CLIENT" sh -c "echo $SERVICE_ACCOUNT_TOKEN >$TOKEN_FILE"
  output=$(store_password -e VAULT_KUBERNETES_ROLE=database_apply -e VAULT_KUBERNETES_TOKEN_FILE="$TOKEN_FILE") || true
  assert_equals "ServiceAccount: path" "/v1/auth/kubernetes/login" "$(request 1 .path)"
  assert_equals "ServiceAccount: body" "{\"role\":\"database_apply\",\"jwt\":\"$SERVICE_ACCOUNT_TOKEN\"}" "$(request 1 .body)"
  assert_equals "ServiceAccount: the password is stored with the token of the login" "/v1/databases/data/postgresql/shop_owner stub-token" "$(request 2 '.path + " " + .token')"
  assert_contains "ServiceAccount: the process list was recorded" "curl" "$(request 1 .processes)"
  assert_not_contains "ServiceAccount: its token is not in the process list" "$SERVICE_ACCOUNT_TOKEN" "$(request 1 .processes)"
  assert_not_contains "ServiceAccount: its token is not in the output" "$SERVICE_ACCOUNT_TOKEN" "$output"
}

check_missing_token_file() {
  local output status=0
  output=$(store_password -e VAULT_KUBERNETES_ROLE=database_apply -e VAULT_KUBERNETES_TOKEN_FILE=/tmp/missing) || status=$?
  assert_equals "missing token file: stops" 1 "$status"
  assert_contains "missing token file: names the file" "/tmp/missing" "$output"
  assert_equals "missing token file: no request" "" "$(request 1 .path)"
}

main() {
  build_test_images
  start_network gitops-test-vault
  start_container "$CLIENT" "$CLIENT_IMAGE"
  docker exec -i "$CLIENT" sh -c 'cat >/tmp/vault_stub.py' <"$REPOSITORY_ROOT/tests/postgresql/images/vault_stub.py"
  docker exec -d "$CLIENT" python3 /tmp/vault_stub.py
  docker exec "$CLIENT" sh -c 'for i in 1 2 3 4 5 6 7 8 9 10; do nc -z 127.0.0.1 8200 && exit 0; sleep 1; done; exit 1'

  check_approle
  check_service_account
  check_missing_token_file
  finish_tests
}

main "$@"
