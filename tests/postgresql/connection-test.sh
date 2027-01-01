#!/usr/bin/env bash
# The database scripts reach PostgreSQL over the local socket and over the network (the CronJob in the
# cluster), with the same result. Needs Docker. Usage: connection-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly HOST="gitops-test-connection-host"
readonly SERVER="gitops-test-connection-server"
readonly CLIENT="gitops-test-connection-client"
readonly DEV_SERVER="gitops-test-connection-dev"
readonly SERVER_PASSWORD="only-for-this-test"
readonly CLOSED_PORT=5999

readonly NETWORK_ENVIRONMENT=(-e PGHOST="$SERVER" -e PGUSER=postgres -e PGDATABASE=postgres -e PGPASSWORD="$SERVER_PASSWORD")

# run_script <container> <script> [docker exec option]...: prints the output of both streams, returns the exit status
run_script() {
  local container=$1 script=$2
  shift 2
  docker exec "$@" "$container" "$WORK_DIR/scripts/postgresql/$script" 2>&1
}

# check_apply <case> <container> [docker exec option]...
check_apply() {
  local case_name=$1 container=$2 output status=0
  shift 2
  output=$(run_script "$container" apply_declared.sh "$@") || status=$?
  assert_equals "$case_name: the first run succeeds" 0 "$status"
  assert_contains "$case_name: the first run creates the databases" "created: database keycloak" "$output"
  status=0
  output=$(run_script "$container" apply_declared.sh "$@") || status=$?
  assert_equals "$case_name: the second run succeeds" 0 "$status"
  assert_equals "$case_name: the second run changes nothing" "" "$(grep -E '^(created|updated)' <<<"$output" || true)"
}

check_same_result() {
  local local_state network_state
  local_state=$(docker exec "$HOST" "$WORK_DIR/scripts/postgresql/export_declared.sh" 2>/dev/null) || true
  network_state=$(docker exec "${NETWORK_ENVIRONMENT[@]}" "$CLIENT" "$WORK_DIR/scripts/postgresql/export_declared.sh" 2>/dev/null) || true
  assert_contains "same result: the export lists the databases" "developer_portal" "$local_state"
  assert_equals "same result: both ways lead to the same state" "$local_state" "$network_state"
}

check_unreachable_server() {
  local status=0
  docker exec "$CLIENT" bash -c ': >/tmp/vault-calls'
  run_script "$CLIENT" apply_declared.sh "${NETWORK_ENVIRONMENT[@]}" -e PGPORT="$CLOSED_PORT" >/dev/null || status=$?
  assert_equals "unreachable: the run fails" 1 "$((status != 0))"
  assert_equals "unreachable: no password reaches Vault" "" "$(docker exec "$CLIENT" cat /tmp/vault-calls)"
}

# The second server has its own file and its own folder in Vault. A wrong name must not end in a third one
check_server_name() {
  local dev_environment=("${NETWORK_ENVIRONMENT[@]}" -e PGHOST="$DEV_SERVER" -e POSTGRESQL_SERVER=postgresql-dev) output status=0
  docker exec "$CLIENT" bash -c ': >/tmp/vault-calls'
  output=$(run_script "$CLIENT" apply_declared.sh "${dev_environment[@]}" -e POSTGRESQL_SERVER=postgresql-dve) || status=$?
  assert_equals "wrong server name: the run fails" 1 "$((status != 0))"
  assert_contains "wrong server name: with the reason" "POSTGRESQL_SERVER" "$output"
  assert_equals "wrong server name: no password reaches Vault" "" "$(docker exec "$CLIENT" cat /tmp/vault-calls)"

  status=0
  output=$(run_script "$CLIENT" apply_declared.sh "${dev_environment[@]}") || status=$?
  assert_equals "dev: the first run succeeds" 0 "$status"
  assert_contains "dev: its databases are created" "created: database er_launcher" "$output"
  assert_not_contains "dev: no database of the other server" "keycloak" "$output"
  assert_equals "dev: the passwords go to its own folder" \
    "store postgresql-dev/edgerunner_owner store postgresql-dev/er_launcher_owner store postgresql-dev/rt_games_launcher_owner store postgresql-dev/toxiccuss" \
    "$(docker exec "$CLIENT" cat /tmp/vault-calls | LC_ALL=C sort | xargs)"
  output=$(run_script "$CLIENT" apply_declared.sh "${dev_environment[@]}") || status=$?
  assert_equals "dev: the second run succeeds" 0 "$status"
  assert_equals "dev: the second run changes nothing" "" "$(grep -E '^(created|updated)' <<<"$output" || true)"
}

# Every database gets a new name in one merge. The server is not empty, so the guard against a server before its restore lets it pass
check_replaced_databases() {
  local guarded_environment=("${NETWORK_ENVIRONMENT[@]}" -e PGHOST="$DEV_SERVER" -e POSTGRESQL_SERVER=postgresql-dev -e REQUIRE_EXISTING_LOGINS=true)
  local declared_file="/tmp/replaced.yaml" output status=0
  docker exec "$CLIENT" sh -c "printf 'databases: {shop: {}}\nremoved: {databases: [er_launcher, edgerunner, rt_games_launcher]}\n' >$declared_file"
  docker exec "$CLIENT" bash -c ': >/tmp/vault-calls'
  output=$(docker exec "${guarded_environment[@]}" "$CLIENT" "$WORK_DIR/scripts/postgresql/apply_declared.sh" --file "$declared_file" 2>&1) || status=$?
  assert_equals "replaced databases: the run succeeds" 0 "$status"
  assert_contains "replaced databases: the new one is created" "created: database shop" "$output"
  assert_equals "replaced databases: only the new one is left" "shop" "$(docker exec "$DEV_SERVER" psql -U postgres -qAtc \
    "SELECT string_agg(datname, ' ') FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres'")"
}

check_empty_server() {
  local output status=0
  output=$(run_script "$CLIENT" apply_declared.sh "${NETWORK_ENVIRONMENT[@]}" -e PGHOST="$DEV_SERVER" -e POSTGRESQL_SERVER=postgresql-dev \
    -e REQUIRE_EXISTING_LOGINS=true) || status=$?
  assert_equals "empty server: the run fails" 1 "$((status != 0))"
  assert_contains "empty server: with the reason" "restore the backup first" "$output"
}

main() {
  local container
  build_test_images
  start_network gitops-test-connection
  start_container "$HOST" "$HOST_IMAGE" -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 -e POSTGRES_PASSWORD="$SERVER_PASSWORD"
  start_container "$SERVER" "$HOST_IMAGE" -e POSTGRES_PASSWORD="$SERVER_PASSWORD"
  start_container "$DEV_SERVER" "$HOST_IMAGE" -e POSTGRES_PASSWORD="$SERVER_PASSWORD"
  start_container "$CLIENT" "$CLIENT_IMAGE"
  for container in "$HOST" "$CLIENT"; do stub_vault "$container"; done
  wait_for_postgres "$HOST"
  wait_for_postgres "$SERVER"
  wait_for_postgres "$DEV_SERVER"

  check_apply local "$HOST"
  check_apply network "$CLIENT" "${NETWORK_ENVIRONMENT[@]}"
  check_same_result
  check_unreachable_server
  check_empty_server
  check_server_name
  check_replaced_databases
  finish_tests
}

main "$@"
