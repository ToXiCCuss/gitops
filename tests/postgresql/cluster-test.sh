#!/usr/bin/env bash
# The manifests of kubernetes/parked/databases lead to a working PostgreSQL. Needs what lib/cluster.sh names.
# Usage: cluster-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster for the next test)
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"

# setting <name>
setting() { cluster_sql postgres "SHOW $1"; }

# Every setting of the manifest reached the server
check_parameters() {
  local name expected
  for name in max_connections shared_buffers effective_cache_size work_mem max_wal_size jit wal_compression pg_stat_statements.track; do
    expected=$(kube get cluster postgresql -o go-template="{{index .spec.postgresql.parameters \"$name\"}}")
    assert_equals "parameter $name" "$expected" "$(setting "$name")"
  done
}

main() {
  create_test_cluster
  delete_databases_of_earlier_test
  deploy_postgresql
  assert_equals "the superuser logs in with TLS and a checked certificate" "postgres t" \
    "$(cluster_sql postgres "SELECT current_user || ' ' || CASE WHEN ssl THEN 't' ELSE 'f' END FROM pg_stat_ssl WHERE pid = pg_backend_pid()")"
  assert_contains "PostgreSQL 18" "PostgreSQL 18." "$(cluster_sql postgres "SELECT version()")"
  assert_contains "pg_stat_statements is loaded" "pg_stat_statements" "$(setting shared_preload_libraries)"
  check_parameters
  assert_equals "no database an app could use by mistake" "postgres unused" \
    "$(cluster_sql postgres "SELECT string_agg(datname, ' ' ORDER BY datname) FROM pg_database WHERE NOT datistemplate")"
  assert_equals "umlauts have upper and lower case" "äöü t" \
    "$(cluster_sql postgres "SELECT lower('ÄÖÜ') || ' ' || CASE WHEN 'Käse MÜLLER' ILIKE '%müller%' THEN 't' ELSE 'f' END")"
  assert_equals "umlauts are letters" "C.UTF-8" "$(cluster_sql postgres "SELECT datctype FROM pg_database WHERE datname = 'postgres'")"
  finish_tests
}

main "$@"
