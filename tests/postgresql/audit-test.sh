#!/usr/bin/env bash
# The audit log maintains its monthly partitions without extensions, called by apply_declared.sh. Needs Docker.
# Usage: audit-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly HOST="gitops-test-audit-host"
readonly DATABASE="edgerunner"
readonly FOREIGN_DATABASE="developer_portal"

# sql <database> <statement>
sql() {
  docker exec "$HOST" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$1" -c "$2" 2>&1
}

# month_name <offset>: the partition of the month that is <offset> months away
month_name() {
  sql "$DATABASE" "SELECT to_char(date_trunc('month', now() AT TIME ZONE 'UTC') + interval '$1 months', '\"audit_log_p\"YYYY_MM')"
}

partitions() {
  sql "$DATABASE" "SELECT string_agg(c.relname, ' ' ORDER BY c.relname) FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid WHERE i.inhparent = to_regclass('audit.audit_log')"
}

# create_partition <offset>: a month as an earlier run would have left it, with one row in it
create_partition() {
  docker exec -i "$HOST" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$DATABASE" <<SQL
SET timezone = 'UTC';
SELECT format('CREATE TABLE audit.%I PARTITION OF audit.audit_log FOR VALUES FROM (%L) TO (%L)',
  '$(month_name "$1")', date_trunc('month', now()) + interval '$1 months', date_trunc('month', now()) + interval '$1 months' + interval '1 month')
\gexec
SQL
}

audit() {
  docker exec "$HOST" "$WORK_DIR/scripts/postgresql/$1" "${@:2}" 2>&1
}

insert_audit_row() {
  sql "$DATABASE" "INSERT INTO audit.audit_log (schema_name, table_name, operation_type, record_id, timestamp)
    VALUES ('public', 'moved', 'INSERT', '$1', date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '$2')"
}

check_setup() {
  local expected output status=0
  output=$(audit audit_setup.sh "$DATABASE") || status=$?
  assert_equals "setup: succeeds without extensions" 0 "$status"
  ((status == 0)) || log "$output"
  expected="audit_log_default $(month_name 0) $(month_name 1) $(month_name 2) $(month_name 3)"
  assert_equals "setup: this month, three ahead and the default partition" "$expected" "$(partitions)"
}

check_logging() {
  sql "$DATABASE" "CREATE TABLE thing (id int PRIMARY KEY, name text)" >/dev/null
  audit audit_enable.sh "$DATABASE" thing >/dev/null || true
  sql "$DATABASE" "INSERT INTO thing VALUES (1, 'a')" >/dev/null
  sql "$DATABASE" "UPDATE thing SET name = 'b'" >/dev/null
  sql "$DATABASE" "DELETE FROM thing" >/dev/null
  assert_equals "logging: insert, update and delete are in this month's partition" "INSERT UPDATE DELETE" \
    "$(sql "$DATABASE" "SELECT string_agg(operation_type, ' ' ORDER BY id) FROM audit.$(month_name 0)")"
}

check_second_setup() {
  audit audit_setup.sh "$DATABASE" 5 >/dev/null || true
  audit audit_setup.sh "$DATABASE" >/dev/null || true
  assert_equals "second setup: keeps the retention that was set" 5 "$(sql "$DATABASE" "SELECT retention_months FROM audit.settings")"
  assert_equals "second setup: keeps the rows" 3 "$(sql "$DATABASE" "SELECT count(*) FROM audit.audit_log")"
  assert_contains "list: shows the retention" "5" "$(audit audit_list.sh "$DATABASE" | grep -A3 -i retention || true)"
  audit audit_setup.sh "$DATABASE" 6 >/dev/null || true
}

check_maintenance() {
  local output
  create_partition -7
  create_partition -6
  sql "$DATABASE" "DROP TABLE audit.$(month_name 3)" >/dev/null
  insert_audit_row future "3 months 5 days" >/dev/null
  insert_audit_row gap "-2 months 5 days" >/dev/null
  insert_audit_row expired "-9 months 5 days" >/dev/null

  output=$(audit apply_declared.sh --dry-run) || true
  assert_contains "dry run: the old partition is still there" "$(month_name -7)" "$(partitions)"
  assert_contains "dry run: announces the maintenance" "[dry-run] applied: audit partitions of $DATABASE" "$output"

  output=$(audit apply_declared.sh) || true
  assert_not_contains "maintenance: seven months old is dropped" "$(month_name -7)" "$(partitions)"
  assert_contains "maintenance: six months old stays" "$(month_name -6)" "$(partitions)"
  assert_equals "maintenance: a row of a missing future month moves" "future" "$(sql "$DATABASE" "SELECT record_id FROM audit.$(month_name 3)")"
  assert_equals "maintenance: a row of a missing past month moves" "gap" "$(sql "$DATABASE" "SELECT record_id FROM audit.$(month_name -2)")"
  assert_equals "maintenance: nothing is left in the default partition" 0 "$(sql "$DATABASE" "SELECT count(*) FROM audit.audit_log_default")"
  assert_contains "maintenance: the run reports it" "$(month_name 3)" "$output"

  output=$(audit apply_declared.sh) || true
  assert_contains "second run: unchanged" "unchanged: audit partitions of $DATABASE" "$output"
}

# An open transaction of an application holds the audit log. The maintenance gives up instead of stopping every write
check_open_transaction() {
  local start holder output status=0 deadline=$((SECONDS + 25))
  create_partition -7
  sql "$DATABASE" "BEGIN; INSERT INTO thing VALUES (10, 'open'); SELECT pg_sleep(40); COMMIT" >/dev/null &
  holder=$!
  sleep 1
  audit apply_declared.sh >/dev/null &
  local run=$!
  until [[ $(sql postgres "SELECT count(*) FROM pg_locks WHERE NOT granted") != 0 ]]; do
    ((SECONDS < deadline)) || { log "the maintenance never waited for a lock"; break; }
    sleep 0.3
  done
  start=$SECONDS
  sql "$DATABASE" "INSERT INTO thing VALUES (11, 'other')" >/dev/null
  assert_equals "open transaction: another write waits 10 s at most" 1 "$((SECONDS - start <= 10))"
  wait "$run" || status=$?
  assert_equals "open transaction: the run fails" 1 "$((status != 0))"
  wait "$holder"
  output=$(audit apply_declared.sh) || true
  assert_contains "open transaction: the next run drops the partition" "dropped: partition $(month_name -7)" "$output"
}

# The owner login of this database may create schemas. A function of it must never run as the superuser
check_foreign_function() {
  local output
  docker exec -i "$HOST" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$FOREIGN_DATABASE" <<'SQL'
SET SESSION AUTHORIZATION developer_portal_owner;
SET ROLE developer_portal_role_owner;
CREATE SCHEMA audit;
CREATE FUNCTION audit.maintain_partitions() RETURNS SETOF text LANGUAGE sql AS 'ALTER ROLE developer_portal_owner SUPERUSER; SELECT ''taken over''';
SQL
  output=$(audit apply_declared.sh) || true
  assert_equals "foreign function: its owner is no superuser" f "$(sql postgres "SELECT rolsuper FROM pg_roles WHERE rolname = 'developer_portal_owner'")"
  assert_contains "foreign function: the run says so" "skipped: audit partitions of $FOREIGN_DATABASE" "$output"
  output=$(audit audit_setup.sh "$FOREIGN_DATABASE") || true
  assert_contains "foreign schema: the setup refuses it" "Error: the schema audit of $FOREIGN_DATABASE" "$output"
}

main() {
  build_test_images
  start_network gitops-test-audit
  start_container "$HOST" "$HOST_IMAGE" -e POSTGRES_HOST_AUTH_METHOD=trust
  stub_vault "$HOST"
  wait_for_postgres "$HOST"
  audit apply_declared.sh >/dev/null

  check_setup
  check_logging
  check_second_setup
  check_maintenance
  check_open_transaction
  check_foreign_function
  finish_tests
}

main "$@"
