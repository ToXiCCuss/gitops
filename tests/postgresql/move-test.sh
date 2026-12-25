#!/usr/bin/env bash
# The move of docs/databases.md, section "Move to the cluster": data and logins of a server like docker01 arrive in the
# cluster, every login keeps its password. Needs what lib/cluster.sh names.
# Usage: move-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster for the next test)
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"
# shellcheck source=lib/vault-and-git.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/vault-and-git.sh"
# shellcheck source=lib/apply-job.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/apply-job.sh"

readonly SOURCE="gitops-test-move-source"
readonly OLD_PASSWORD="old-password-of-this-test"
readonly DATABASES=(er_launcher er_launcher_dev developer_portal forgejo keycloak edgerunner edgerunner_dev)
readonly AUDITED_DATABASE="edgerunner"

source_sql() { docker exec "$SOURCE" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$1" -c "$2" 2>&1; }

target_psql() { kube exec -i postgresql-1 -c postgres -- psql --no-psqlrc -q -v ON_ERROR_STOP=1 "$@"; }

# as_login <login> <database> <statement>: on the target, with the password the login had on the source
as_login() {
  kube exec "$CLIENT_POD" -- env PGPASSWORD="$OLD_PASSWORD" psql -qAt -v ON_ERROR_STOP=1 -U "$1" -d "$2" -c "$3" 2>&1
}

# A server like docker01, whose locale the image of the cluster does not have
fill_source() {
  local database
  docker run -d --name "$SOURCE" -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_PASSWORD=source -e LANG=en_US.utf8 "$HOST_IMAGE" >/dev/null
  copy_repository "$SOURCE"
  stub_vault "$SOURCE"
  wait_for_postgres "$SOURCE"
  docker exec "$SOURCE" sh -c "sed -i 's/^people: {}/people: {anna: {forgejo: ro}}/' $WORK_DIR/databases/postgresql.yaml && $WORK_DIR/scripts/postgresql/apply_declared.sh" >/dev/null 2>&1
  source_sql postgres "ALTER ROLE anna PASSWORD '$OLD_PASSWORD'" >/dev/null
  for database in "${DATABASES[@]}"; do
    source_sql postgres "ALTER ROLE ${database}_owner PASSWORD '$OLD_PASSWORD'" >/dev/null
    docker exec "$SOURCE" psql -h 127.0.0.1 -qAt -U "${database}_owner" -d "$database" \
      -c "CREATE TABLE thing (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text)" \
      -c "INSERT INTO thing (name) SELECT 'Käse ' || n FROM generate_series(1, 500) n" >/dev/null
  done
  docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/audit_setup.sh" "$AUDITED_DATABASE" >/dev/null 2>&1
  docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/audit_enable.sh" "$AUDITED_DATABASE" thing >/dev/null 2>&1
  source_sql "$AUDITED_DATABASE" "UPDATE thing SET name = 'changed' WHERE id = 1" >/dev/null
}

# import_roles: the pipe of the section "Move to the cluster", with what the caller sends
import_roles() { target_psql --single-transaction >/dev/null 2>&1; }

check_broken_role_import() {
  { docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/export_roles.sh"; echo "SELECT 1 / 0;"; } | import_roles || true
  assert_equals "a failed import of the roles leaves none behind" 0 "$(cluster_sql postgres "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'keycloak%'")"
}

# The commands of the section "Move to the cluster"
move() {
  local database
  docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/export_roles.sh" | import_roles
  for database in "${DATABASES[@]}"; do
    target_psql -c "CREATE DATABASE \"$database\"" </dev/null
    docker exec "$SOURCE" sudo -u postgres pg_dump "$database" | target_psql --single-transaction -d "$database" >/dev/null
  done
}

check_data_and_logins() {
  local database
  for database in "${DATABASES[@]}"; do
    assert_equals "$database: its owner logs in with the old password and reads all rows" "$(source_sql "$database" "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")" \
      "$(as_login "${database}_owner" "$database" "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")"
    assert_equals "$database: the table belongs to the role" "${database}_role_owner" \
      "$(cluster_sql "$database" "SELECT tableowner FROM pg_tables WHERE tablename = 'thing'")"
  done
  assert_equals "a new row gets the next id" 501 "$(as_login keycloak_owner keycloak "INSERT INTO thing (name) VALUES ('new') RETURNING id")"
  assert_equals "the owner works as the role" "keycloak_role_owner" "$(as_login keycloak_owner keycloak "SELECT current_user")"
  assert_equals "the personal login reads" 500 "$(as_login anna forgejo "SELECT count(*) FROM thing")"
  assert_contains "the personal login does not write" "permission denied" "$(as_login anna forgejo "DELETE FROM thing" || true)"
  assert_contains "the personal login stays out of other databases" "permission denied" "$(as_login anna keycloak "SELECT 1" || true)"
}

check_audit_log() {
  as_login edgerunner_owner "$AUDITED_DATABASE" "UPDATE thing SET name = 'again' WHERE id = 1" >/dev/null
  assert_equals "the audit log has the old and the new entry" "changed again" \
    "$(cluster_sql "$AUDITED_DATABASE" "SELECT string_agg(new_data ->> 'name', ' ' ORDER BY id) FROM audit.audit_log")"
}

check_apply_run() {
  local result output
  commit_to_git "sed -i 's/^people: {}/people: {anna: {forgejo: ro}}/' databases/postgresql.yaml"
  result=$(run_apply_job after-the-move)
  output=$(kube logs job/after-the-move 2>&1)
  assert_equals "the CronJob succeeds" Complete "$result"
  assert_equals "the CronJob creates nothing and sets no password" "" "$(grep -E '^(created|stored)' <<<"$output" || true)"
}

main() {
  CONTAINERS+=("$SOURCE")
  build_test_images
  create_test_cluster
  trap 'remove_containers; clean_up_cluster_test' EXIT
  delete_databases_of_earlier_test
  fill_source
  deploy_apply_job

  assert_equals "the CronJob does not create logins before the move" True \
    "$(manifest_value "$APPLY_MANIFEST" CronJob postgresql-apply 'o["spec"].get("suspend", False)')"
  check_broken_role_import
  move
  assert_equals "the superuser still logs in with the Secret of the operator" postgres "$(cluster_sql postgres "SELECT current_user")"
  check_apply_run
  check_data_and_logins
  check_audit_log
  finish_tests
}

main "$@"
