#!/usr/bin/env bash
# export_roles.sh prints the roles of a server for another one: with the password hashes, without the logins the new
# cluster has itself. Needs Docker. Usage: export-roles-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly SOURCE="gitops-test-roles-source"
readonly TARGET="gitops-test-roles-target"
# What CloudNativePG creates in every new cluster, so the target has them already
readonly OPERATOR_ROLES="CREATE ROLE unused LOGIN; CREATE ROLE streaming_replica LOGIN REPLICATION; CREATE ROLE cnpg_metrics_exporter LOGIN; GRANT pg_monitor TO cnpg_metrics_exporter"

sql() { docker exec "$1" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -c "$2" 2>&1; }

# roles <container>: every role with its hash, attributes, comment and memberships
roles() {
  sql "$1" "SELECT a.rolname, a.rolpassword, a.rolcanlogin, a.rolinherit, shobj_description(a.oid, 'pg_authid'),
      (SELECT string_agg(b.rolname, ',' ORDER BY b.rolname) FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.roleid WHERE m.member = a.oid)
    FROM pg_authid a WHERE a.rolname !~ '^pg_' AND a.rolname !~ '^(postgres|prometheus|backup|unused|streaming_replica|cnpg_.*)$' ORDER BY 1"
}

main() {
  local output status=0 postgres_hash
  build_test_images
  start_network gitops-test-roles
  start_container "$SOURCE" "$HOST_IMAGE" -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_PASSWORD=source
  start_container "$TARGET" "$HOST_IMAGE" -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_PASSWORD=target
  stub_vault "$SOURCE"
  wait_for_postgres "$SOURCE"
  wait_for_postgres "$TARGET"
  docker exec "$SOURCE" sh -c "sed -i 's/^people: {}/people: {anna: {forgejo: rw}}/' $WORK_DIR/databases/postgresql.yaml && $WORK_DIR/scripts/postgresql/apply_declared.sh" >/dev/null 2>&1
  sql "$SOURCE" "CREATE ROLE prometheus LOGIN; GRANT pg_monitor TO prometheus; CREATE ROLE backup LOGIN; GRANT pg_read_all_data TO backup; $OPERATOR_ROLES" >/dev/null
  sql "$TARGET" "$OPERATOR_ROLES" >/dev/null
  postgres_hash=$(sql "$TARGET" "SELECT rolpassword FROM pg_authid WHERE rolname = 'postgres'")

  output=$(docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/export_roles.sh" 2>/dev/null) || status=$?
  assert_equals "the export succeeds" 0 "$status"
  assert_contains "it has the hashes" "SCRAM-SHA-256" "$output"
  assert_equals "it has no line about the logins of the server" "" "$(grep -E '^(CREATE|ALTER) ROLE (postgres|prometheus|backup)|^GRANT .* TO (postgres|prometheus|backup)' <<<"$output" || true)"

  status=0
  docker exec -i "$TARGET" psql -h 127.0.0.1 -U postgres -q -v ON_ERROR_STOP=1 <<<"$output" >/dev/null || status=$?
  assert_equals "the target takes it without an error" 0 "$status"
  assert_contains "the personal login is part of it" "anna|" "$(roles "$SOURCE")"
  assert_equals "both servers have the same roles" "$(roles "$SOURCE")" "$(roles "$TARGET")"
  assert_equals "the login of postgres on the target is unchanged" "$postgres_hash" "$(sql "$TARGET" "SELECT rolpassword FROM pg_authid WHERE rolname = 'postgres'")"

  status=0
  output=$(docker exec -t "$SOURCE" "$WORK_DIR/scripts/postgresql/export_roles.sh" 2>&1) || status=$?
  assert_equals "a terminal is refused" 1 "$((status != 0))"
  assert_not_contains "a terminal does not show a hash" "SCRAM-SHA-256" "$output"
  finish_tests
}

main "$@"
