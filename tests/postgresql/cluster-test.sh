#!/usr/bin/env bash
# The manifests of kubernetes/databases lead to a working PostgreSQL. Needs what lib/cluster.sh names.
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

# A client that vanished with its node is noticed after 240 + 3 * 20 seconds. Pods do not get the value of the host
check_keepalive() {
  assert_equals "a dead connection is noticed after 5 minutes" "240 20 3" \
    "$(setting tcp_keepalives_idle) $(setting tcp_keepalives_interval) $(setting tcp_keepalives_count)"
}

# When the memory of the node runs out, the kernel ends the process with the highest score first
check_memory_protection() {
  assert_equals "the pod has fixed CPU and memory" "Guaranteed" "$(kube get pod postgresql-1 -o go-template='{{.status.qosClass}}')"
  # shellcheck disable=SC2016 # expands in the pod
  assert_equals "the kernel spares PostgreSQL when the memory runs out" "-997" \
    "$(kube exec postgresql-1 -c postgres -- sh -c 'cat "/proc/$(head -n 1 "$PGDATA/postmaster.pid")/oom_score_adj"')"
}

# Argo CD compares every field of Git with the cluster. What the operator adds to a list makes the Application OutOfSync for ever
check_same_as_git() {
  local differences
  differences=$(kube get cluster postgresql -o json | python -I -c 'import json, sys, yaml
sys.stdout.reconfigure(newline="\n")
def compare(path, git, live):
    if isinstance(git, dict) and isinstance(live, dict):
        for key, value in git.items(): compare(f"{path}.{key}", value, live.get(key))
    elif git != live: print(path)
git = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["spec"]
git["imageName"] = git["imageName"].split("@")[0]
compare("spec", git, json.load(sys.stdin)["spec"])' "$(native_path "$MANIFESTS/kubectl/kube-postgresql.yaml")")
  assert_equals "the operator changes no field of the manifest" "" "$differences"
}

main() {
  create_test_cluster
  delete_databases_of_earlier_test
  deploy_postgresql
  assert_equals "the superuser logs in with TLS and a checked certificate" "postgres t" \
    "$(cluster_sql postgres "SELECT current_user || ' ' || CASE WHEN ssl THEN 't' ELSE 'f' END FROM pg_stat_ssl WHERE pid = pg_backend_pid()")"
  assert_contains "PostgreSQL 18" "PostgreSQL 18." "$(cluster_sql postgres "SELECT version()")"
  assert_contains "pg_stat_statements is loaded" "pg_stat_statements" "$(setting shared_preload_libraries)"
  check_same_as_git
  check_parameters
  check_keepalive
  check_memory_protection
  assert_equals "no database an app could use by mistake" "postgres unused" \
    "$(cluster_sql postgres "SELECT string_agg(datname, ' ' ORDER BY datname) FROM pg_database WHERE NOT datistemplate")"
  assert_equals "umlauts have upper and lower case" "äöü t" \
    "$(cluster_sql postgres "SELECT lower('ÄÖÜ') || ' ' || CASE WHEN 'Käse MÜLLER' ILIKE '%müller%' THEN 't' ELSE 'f' END")"
  assert_equals "umlauts are letters" "C.UTF-8" "$(cluster_sql postgres "SELECT datctype FROM pg_database WHERE datname = 'postgres'")"
  finish_tests
}

main "$@"
