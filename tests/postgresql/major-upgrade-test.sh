#!/usr/bin/env bash
# PostgreSQL goes from 18 to 19 with the operator and the manifest of the real cluster: data, logins, locale and replicas are
# there afterwards, and a conversion that fails can be taken back. Needs what lib/cluster.sh names.
# Usage: major-upgrade-test.sh [missing-image] [refused] [converted] (default all; KEEP_TEST_CLUSTER=1 keeps the cluster). The cases do not need
# each other: with a TEST_CLUSTER_NAME of its own each, they can run at the same time
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"

readonly INSTANCES=3
readonly OLD_TAG="18.7-minimal-trixie"
readonly NEW_TAG="19.0-minimal-trixie"
readonly MISSING_TAG="19.0-does-not-exist"
readonly NEW_CLIENT_POD="test-client-19"
readonly CONVERSION_SECONDS=300
readonly STOP_SECONDS=120
readonly OWNER_PASSWORD="only-for-this-test"
readonly HASH_OF_ALL_ROWS="SELECT count(*) || ' ' || md5(string_agg(id || name, ',' ORDER BY id)) FROM thing"

cluster_field() { kube get cluster postgresql -o jsonpath="{.$1}"; }

# use_image <tag>: what a merge in Git does
use_image() {
  sed -E "s#(imageName: [^:]+):.*#\1:$1#" "$MANIFESTS/kubectl/kube-postgresql.yaml" >"$KUBECONFIG_DIRECTORY/cluster.yaml"
  apply_manifest "$KUBECONFIG_DIRECTORY/cluster.yaml"
}

major_version() { cluster_sql postgres "SELECT current_setting('server_version_num')::int / 10000" || true; }

# wait_for_version <major>: three healthy instances of it. A new replica waits for a checkpoint, asked for it comes at once
wait_for_version() {
  local end=$((SECONDS + CONVERSION_SECONDS))
  until [[ $(major_version) == "$1" && $(cluster_field status.readyInstances) == "$INSTANCES" &&
    $(cluster_field status.phase) == "Cluster in healthy state" ]]; do
    ((SECONDS < end)) || { log "no $INSTANCES instances of version $1: $(cluster_field status.phase), $(cluster_field status.phaseReason)"; return 1; }
    cluster_sql postgres CHECKPOINT >/dev/null || true
    sleep 2
  done
}

wait_until_stopped() {
  local end=$((SECONDS + STOP_SECONDS))
  while cluster_sql postgres "SELECT 1" >/dev/null; do
    ((SECONDS < end)) || { log "the conversion does not start: $(cluster_field status.phase)"; return 1; }
    sleep 1
  done
}

fill_database() {
  cluster_sql postgres "CREATE ROLE shop_owner LOGIN PASSWORD '$OWNER_PASSWORD'" >/dev/null
  cluster_sql postgres "CREATE DATABASE shop OWNER shop_owner" >/dev/null
  cluster_sql shop "CREATE TABLE thing (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text);
    INSERT INTO thing (name) SELECT 'Käse ' || n FROM generate_series(1, 500) n; ALTER TABLE thing OWNER TO shop_owner" >/dev/null
}

as_owner() { kube exec "$CLIENT_POD" -- env PGPASSWORD="$OWNER_PASSWORD" psql -qAt -v ON_ERROR_STOP=1 -U shop_owner -d shop -c "$1" 2>&1; }

volumes() { kube get pvc -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort; }

# Notes every second in which the server answered
start_watch() {
  kube exec "$CLIENT_POD" -- sh -c 'nohup sh -c "while true; do psql -qAtc \"SELECT 1\" >/dev/null 2>&1 && date +%s >>/tmp/answers; sleep 1; done" >/dev/null 2>&1 &'
}

# shellcheck disable=SC2016 # the $ are fields of awk
longest_gap() { kube exec "$CLIENT_POD" -- awk 'NR > 1 && $1 - last > gap { gap = $1 - last } { last = $1 } END { print gap + 0 }' /tmp/answers; }

start_new_client() {
  kube delete pod "$NEW_CLIENT_POD" --ignore-not-found --grace-period=1 >/dev/null
  kube get pod "$CLIENT_POD" -o json | python -I -c 'import json, sys
pod = json.load(sys.stdin)
container = pod["spec"]["containers"][0]
container["command"][2] = container["command"][2].replace("postgresql18-client", "postgresql19-client")
container["volumeMounts"] = [mount for mount in container["volumeMounts"] if mount["name"] == "ca"]
pod["spec"]["volumes"] = [volume for volume in pod["spec"]["volumes"] if volume["name"] == "ca"]
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": sys.argv[1], "namespace": pod["metadata"]["namespace"]},
  "spec": {key: pod["spec"][key] for key in ("nodeName", "terminationGracePeriodSeconds", "containers", "volumes")}}))' "$NEW_CLIENT_POD" |
    kubectl apply -f - >/dev/null
  kube wait "pod/$NEW_CLIENT_POD" --for=condition=Ready --timeout=60s >/dev/null
}

# check_way_back <hash of all rows>: what a revert in Git does
check_way_back() {
  local before=$1 status=0
  use_image "$OLD_TAG"
  wait_for_version 18 || status=$?
  assert_equals "with the old image it comes back on 18" 0 "$status"
  assert_equals "with all rows" "$before" "$(cluster_sql shop "$HASH_OF_ALL_ROWS")"
}

check_missing_image() {
  local status=0
  use_image "$MISSING_TAG"
  wait_until_stopped || status=$?
  assert_equals "a conversion with a missing image stops the server" 0 "$status"
  check_way_back "$1"
}

conversion_log() { kube logs --selector cnpg.io/jobRole=major-upgrade --all-containers --tail=-1 2>/dev/null || true; }

# pg_upgrade itself fails: it refuses a server with a database that allows no connections
check_refused_conversion() {
  local end=$((SECONDS + CONVERSION_SECONDS))
  cluster_sql postgres "CREATE DATABASE locked ALLOW_CONNECTIONS false" >/dev/null
  use_image "$NEW_TAG"
  until [[ $(conversion_log) == *datallowconn* ]] || ((SECONDS >= end)); do sleep 1; done
  assert_contains "pg_upgrade runs and refuses the server" "datallowconn" "$(conversion_log)"
  check_way_back "$1"
}

check_conversion() {
  local before=$1 old_volumes status=0
  old_volumes=$(volumes)
  start_watch
  use_image "$NEW_TAG"
  wait_for_version 19 || status=$?
  assert_equals "three instances run on 19" 0 "$status"
  log "longest time without an answer: $(longest_gap) s"
  assert_equals "all rows are there" "$before" "$(cluster_sql shop "$HASH_OF_ALL_ROWS")"
  assert_equals "the owner logs in with the old password" "501" "$(as_owner "INSERT INTO thing (name) VALUES ('new') RETURNING id")"
  assert_equals "umlauts still have upper and lower case" "äöü" "$(cluster_sql postgres "SELECT lower('ÄÖÜ')")"
  assert_equals "two replicas receive data" 2 "$(cluster_sql postgres "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")"
  assert_equals "the volumes of both replicas are new" 2 "$(comm -13 <(echo "$old_volumes") <(volumes) | wc -l | xargs)"
}

check_clients() {
  start_new_client
  assert_contains "pg_dump 18 refuses the server" "server version mismatch" "$(kube exec "$CLIENT_POD" -- pg_dump -d shop 2>&1 || true)"
  assert_contains "pg_dump 19 works" "PostgreSQL database dump complete" "$(kube exec "$NEW_CLIENT_POD" -- pg_dump -d shop 2>&1 || true)"
}

report_extension_script() {
  # shellcheck disable=SC2016 # expands in the pod
  log "update_extensions.sql: $(kube exec "$(cluster_field status.currentPrimary)" -c postgres -- sh -c 'ls "$PGDATA/update_extensions.sql" 2>/dev/null || echo "not there"')"
}

usage() {
  log "Usage: $0 [missing-image] [refused] [converted]"
  exit 2
}

run_case() {
  case $1 in
  missing-image) check_missing_image "$2" ;;
  refused) check_refused_conversion "$2" ;;
  converted)
    check_conversion "$2"
    check_clients
    report_extension_script
    ;;
  esac
}

main() {
  local before name cases=("$@")
  ((${#cases[@]} > 0)) || cases=(missing-image refused converted)
  for name in "${cases[@]}"; do [[ $name =~ ^(missing-image|refused|converted)$ ]] || usage; done
  create_test_cluster
  delete_databases_of_earlier_test
  load_images "ghcr.io/cloudnative-pg/postgresql:$NEW_TAG"
  deploy_postgresql
  fill_database
  before=$(cluster_sql shop "$HASH_OF_ALL_ROWS")
  for name in "${cases[@]}"; do run_case "$name" "$before"; done
  finish_tests
}

main "$@"
