#!/usr/bin/env bash
# scripts/postgresql/backup_databases.sh: its snapshots can be loaded with restore_databases.sh, a database that cannot be
# dumped fails the run but does not cost the others, and an empty or half restored server never becomes the newest backup.
# Needs Docker. Usage: backup-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly SERVER="gitops-test-backup-server"
readonly TARGET="gitops-test-backup-target"
readonly CLIENT="gitops-test-backup-client"
readonly SERVER_PASSWORD="only-for-this-test"
readonly OWNER_PASSWORD="password-of-the-owner"

sql() { docker exec "$1" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$2" -c "$3" 2>&1; }

# run_script <server> <script>: in the pod of the CronJob, over the network
run_script() {
  docker exec -e PGHOST="$1" -e PGUSER=postgres -e PGDATABASE=postgres -e PGPASSWORD="$SERVER_PASSWORD" \
    -e RESTIC_REPOSITORY=/repository -e RESTIC_PASSWORD=only-for-this-test "$CLIENT" "$WORK_DIR/scripts/postgresql/$2" 2>&1
}

in_repository() { docker exec -e RESTIC_REPOSITORY=/repository -e RESTIC_PASSWORD=only-for-this-test "$CLIENT" "$@"; }

snapshot_count() { in_repository restic snapshots --json | docker exec -i "$CLIENT" jq length; }

newest_files() { in_repository restic ls latest --tag "$1" 2>/dev/null | grep '\.sql$' | sort; }

fill_server() {
  local database
  sql "$SERVER" postgres "CREATE ROLE shop_owner LOGIN PASSWORD '$OWNER_PASSWORD'" >/dev/null
  for database in shop news; do
    sql "$SERVER" postgres "CREATE DATABASE $database OWNER shop_owner" >/dev/null
    sql "$SERVER" "$database" "CREATE TABLE thing AS SELECT n AS id, 'Käse ' || n AS name FROM generate_series(1, 200) n; ALTER TABLE thing OWNER TO shop_owner" >/dev/null
  done
}

check_empty_server() {
  local output status=0
  output=$(run_script "$SERVER" backup_databases.sh) || status=$?
  assert_equals "an empty server is refused" 1 "$status"
  assert_contains "with the reason" "no database" "$output"
  assert_equals "and leaves no snapshot" 0 "$(snapshot_count)"
}

check_backup_and_restore() {
  local output status=0
  output=$(run_script "$SERVER" backup_databases.sh) || status=$?
  assert_equals "the backup succeeds" 0 "$status"
  ((status == 0)) || { log "$output"; finish_tests; }
  assert_not_contains "no password hash in the log" "SCRAM-SHA-256" "$output"
  assert_equals "the snapshot holds the databases" $'/dump/postgresql/news.sql\n/dump/postgresql/shop.sql' "$(newest_files postgresql)"
  assert_equals "the roles are in a snapshot of their own" "/roles/roles.sql" "$(newest_files postgresql-roles)"
  assert_equals "no dump stays in the pod" "" "$(docker exec "$CLIENT" find /tmp -name '*.sql')"
  status=0
  output=$(run_script "$TARGET" restore_databases.sh) || status=$?
  assert_equals "the restore takes it" 0 "$status"
  ((status == 0)) || log "$output"
  assert_equals "all rows are back" "$(sql "$SERVER" shop "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")" \
    "$(sql "$TARGET" shop "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")"
  assert_equals "the login keeps its password" 200 \
    "$(docker exec -e PGPASSWORD="$OWNER_PASSWORD" "$CLIENT" psql -h "$TARGET" -U shop_owner -d shop -qAt -c "SELECT count(*) FROM thing" 2>&1)"
}

check_half_restored_server() {
  local before status=0
  before=$(snapshot_count)
  sql "$SERVER" postgres "CREATE DATABASE news_restoring" >/dev/null
  run_script "$SERVER" backup_databases.sh >/dev/null || status=$?
  assert_equals "a server in the middle of a restore is refused" 1 "$status"
  assert_equals "and leaves no snapshot either" "$before" "$(snapshot_count)"
  sql "$SERVER" postgres "DROP DATABASE news_restoring" >/dev/null
}

# A table whose schema is gone from the catalog: pg_dump of this database fails, the ones of the others do not
check_broken_database() {
  local output status=0
  sql "$SERVER" news "CREATE SCHEMA broken; CREATE TABLE broken.thing (); SET allow_system_table_mods = on; DELETE FROM pg_namespace WHERE nspname = 'broken'" >/dev/null
  output=$(run_script "$SERVER" backup_databases.sh) || status=$?
  assert_equals "a database that cannot be dumped fails the run" 1 "$status"
  assert_contains "it is named" "news" "$output"
  assert_equals "the others are backed up" "/dump/postgresql/shop.sql" "$(newest_files postgresql)"
}

# 11 runs of one day. restic also keeps the oldest snapshot while there are fewer days than --keep-daily
check_retention() {
  local run
  sql "$SERVER" postgres "DROP DATABASE news" >/dev/null
  for run in 1 2 3 4 5 6 7 8 9; do run_script "$SERVER" backup_databases.sh >/dev/null || log "run $run failed"; done
  assert_equals "the last eight runs and the oldest are kept, for the dumps and for the roles" 18 "$(snapshot_count)"
}

main() {
  build_test_images
  start_network gitops-test-backup
  start_container "$SERVER" "$HOST_IMAGE" -e POSTGRES_PASSWORD="$SERVER_PASSWORD"
  start_container "$TARGET" "$HOST_IMAGE" -e POSTGRES_PASSWORD="$SERVER_PASSWORD"
  start_container "$CLIENT" "$CLIENT_IMAGE"
  docker exec "$CLIENT" apk add --no-cache -q restic
  in_repository restic init -q
  wait_for_postgres "$SERVER"
  wait_for_postgres "$TARGET"

  check_empty_server
  fill_server
  check_backup_and_restore
  check_half_restored_server
  check_broken_database
  check_retention
  finish_tests
}

main "$@"
