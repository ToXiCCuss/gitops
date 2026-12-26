#!/usr/bin/env bash
# PostgreSQL with three instances survives the loss of the node of its primary. Two cases: the node is switched off, and
# the node is frozen (its processes stand still, its network still answers). Needs what lib/cluster.sh names, takes about
# eight minutes. Usage: failover-test.sh [off] [frozen] (default both; KEEP_TEST_CLUSTER=1 keeps the cluster)
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"

readonly INSTANCES=3
readonly MAX_FAILOVER_SECONDS=150
# The limit of the readiness probe comes on top
readonly MAX_FROZEN_SECONDS=240
readonly MAX_REJOIN_SECONDS=120
readonly STABLE_SECONDS=20
readonly WRITER_SECONDS=420

cluster_field() { kube get cluster postgresql -o jsonpath="{.$1}"; }

node_of() { kube get pod "$1" -o jsonpath='{.spec.nodeName}'; }

# The block that the comment in kube-postgresql.yaml describes for part 7
use_three_instances() {
  local end=$((SECONDS + 200))
  kube patch cluster postgresql --type=merge -p \
    "{\"spec\":{\"instances\":$INSTANCES,\"postgresql\":{\"synchronous\":{\"method\":\"any\",\"number\":1,\"dataDurability\":\"preferred\"}}}}" >/dev/null
  # Each new instance waits for a checkpoint, which PostgreSQL spreads over up to five minutes. Asked for, it is done at once
  until wait_until_all_instances 5; do
    ((SECONDS < end)) || { log "three instances are not ready: $(cluster_field status.phase)"; exit 1; }
    cluster_sql postgres CHECKPOINT >/dev/null
  done
}

# wait_until_all_instances <seconds>
wait_until_all_instances() {
  local end=$((SECONDS + $1))
  until [[ $(cluster_field status.readyInstances) == "$INSTANCES" && $(cluster_field status.phase) == "Cluster in healthy state" ]]; do
    ((SECONDS < end)) || return 1
    sleep 2
  done
}

# The pod of the operator that does the work, the others wait for its lease
operator_node() {
  local holder
  holder=$(kubectl -n cnpg-system get lease db9c8771.cnpg.io -o jsonpath='{.spec.holderIdentity}')
  kubectl -n cnpg-system get pod "${holder%_*}" -o jsonpath='{.spec.nodeName}' 2>/dev/null
}

dns_nodes() { kubectl -n kube-system get pod -l k8s-app=kube-dns --field-selector=status.phase=Running -o jsonpath='{.items[*].spec.nodeName}'; }

# put_dns_on <node>: one of the two DNS pods runs there, so the test also loses it
put_dns_on() {
  local other pod
  if [[ " $(dns_nodes) " != *" $1 "* ]]; then
    for other in "${CLUSTER_NODES[@]}"; do
      if [[ $other != "$1" ]]; then kubectl cordon "$other" >/dev/null; fi
    done
    pod=$(kubectl -n kube-system get pod -l k8s-app=kube-dns -o jsonpath='{.items[0].metadata.name}')
    kubectl -n kube-system delete pod "$pod" >/dev/null
    kubectl -n kube-system rollout status deployment coredns --timeout=60s >/dev/null
    kubectl uncordon "${CLUSTER_NODES[@]}" >/dev/null
  fi
  [[ " $(dns_nodes) " == *" $1 "* ]] || { log "no DNS pod on $1"; exit 1; }
}

# The worst case: the operator works on the node of the primary, so both are lost at once. It must not be the first node,
# the API server and the client run there. The change of the primary is the one of "kubectl cnpg promote"
put_primary_and_operator_on_one_node() {
  local node instance end=$((SECONDS + 120))
  node=$(operator_node) || node=""
  if [[ $node == "${CLUSTER_NODES[0]}" || -z $node ]]; then
    kubectl cordon "${CLUSTER_NODES[0]}" >/dev/null
    kubectl -n cnpg-system delete pod --all >/dev/null
    until node=$(operator_node) && [[ -n $node && $node != "${CLUSTER_NODES[0]}" ]]; do
      ((SECONDS < end)) || { log "the operator does not come back"; exit 1; }
      sleep 1
    done
    kubectl uncordon "${CLUSTER_NODES[0]}" >/dev/null
  fi
  instance=$(kube get pod -l cnpg.io/cluster=postgresql -o jsonpath="{.items[?(@.spec.nodeName=='$node')].metadata.name}")
  if [[ $(cluster_field status.currentPrimary) != "$instance" ]]; then
    kube patch cluster postgresql --subresource=status --type=merge -p "{\"status\":{\"targetPrimary\":\"$instance\"}}" >/dev/null
    until [[ $(cluster_field status.currentPrimary) == "$instance" ]]; do
      ((SECONDS < end)) || { log "the primary does not move to $instance"; exit 1; }
      sleep 1
    done
  fi
  put_dns_on "$node"
  wait_until_all_instances 90 || { log "not ready before the test"; exit 1; }
  log "primary $instance, operator and one of the two DNS pods are on $node"
}

# Writes numbered rows and notes the confirmed ones, until stop_writer
start_writer() {
  cluster_sql unused "DROP TABLE IF EXISTS written; CREATE TABLE written (number int, at timestamptz DEFAULT clock_timestamp())" >/dev/null
  kube exec "$CLIENT_POD" -- sh -c "rm -f /tmp/confirmed /tmp/failed /tmp/stop; nohup sh -c '
    number=0; end=\$((\$(date +%s) + $WRITER_SECONDS))
    while [ ! -f /tmp/stop ] && [ \$(date +%s) -lt \$end ]; do
      number=\$((number + 1))
      timeout 5 psql -qAt -d unused -c \"INSERT INTO written (number) VALUES (\$number)\" 2>/tmp/error && echo \"\$number \$(date +%s)\" >>/tmp/confirmed || echo \"\$number \$(date +%s) \$(tail -n 1 /tmp/error)\" >>/tmp/failed
      sleep 0.5
    done' >/dev/null 2>&1 &"
  sleep 5
}

last_confirmed() { kube exec "$CLIENT_POD" -- sh -c "tail -n 1 /tmp/confirmed | cut -d' ' -f2"; }

# seconds_until_writes_work <limit>: prints the seconds since the last write before the call, or "none"
seconds_until_writes_work() {
  local start end=$((SECONDS + $1)) before now
  start=$SECONDS
  # A write that was confirmed at the moment of the failure does not count
  sleep 3
  before=$(last_confirmed)
  now=$before
  while [[ $now == "$before" && $SECONDS -lt $end ]]; do
    sleep 1
    now=$(last_confirmed)
  done
  if [[ $now == "$before" ]]; then echo none; else echo $((SECONDS - start)); fi
}

# assert_within <description> <limit> <seconds or none>
assert_within() {
  local status=0
  [[ $3 != none ]] && (($3 <= $2)) || status=1
  pass_or_fail "$1 ($3 s, at most $2)" "$status"
}

# After the first confirmed write no other one may fail, an app would notice it
check_writes_stay() {
  local since failed
  since=$(last_confirmed)
  sleep "$STABLE_SECONDS"
  failed=$(kube exec "$CLIENT_POD" -- sh -c "awk '\$2 > $since' /tmp/failed")
  [[ -z $failed ]] || log "$failed"
  assert_equals "$1: no write fails in the $STABLE_SECONDS s after that" "" "$failed"
}

check_nothing_lost() {
  local lost
  kube exec "$CLIENT_POD" -- sh -c 'touch /tmp/stop; sleep 6'
  # A failed query must not look like lost rows
  lost=$(kube exec "$CLIENT_POD" -- sh -c "cut -d' ' -f1 /tmp/confirmed | sort >/tmp/a
    for attempt in 1 2 3 4 5; do psql -qAt -d unused -c 'SELECT DISTINCT number FROM written' >/tmp/rows && break; echo retry >&2; sleep 2; done
    sort /tmp/rows >/tmp/b; comm -23 /tmp/a /tmp/b | wc -l")
  assert_equals "$1: no confirmed row is lost" 0 "$lost"
  assert_equals "$1: rows were written before and after" 1 "$(($(kube exec "$CLIENT_POD" -- sh -c 'wc -l </tmp/confirmed') > 10))"
}

check_rejoin() {
  local start=$SECONDS status=0
  wait_until_all_instances "$MAX_REJOIN_SECONDS" || status=1
  pass_or_fail "$1: all instances are back after $((SECONDS - start)) s" "$status"
}

check_node_off() {
  local node
  put_primary_and_operator_on_one_node
  node=$(node_of "$(cluster_field status.currentPrimary)")
  start_writer
  docker kill "$node" >/dev/null
  assert_within "node off: writes work again" "$MAX_FAILOVER_SECONDS" "$(seconds_until_writes_work "$MAX_FAILOVER_SECONDS")"
  check_writes_stay "node off"
  check_nothing_lost "node off"
  docker start "$node" >/dev/null
  check_rejoin "node off"
}

# When the frozen server comes back, the replica that hung on it may have received data that the new primary does not know.
# The operator fences it then, and it has to be built again as docs/databases.md says
rebuild_fenced_instance() {
  local instance
  instance=$(kube get cluster postgresql -o go-template='{{index .metadata.annotations "cnpg.io/fencedInstances"}}' | tr -dc 'a-z0-9-')
  if [[ $instance == postgresql-* ]]; then
    log "$instance is fenced and built again"
    kube delete pvc "$instance" --wait=false >/dev/null
    kube delete pod "$instance" >/dev/null
    kube annotate cluster postgresql cnpg.io/fencedInstances- >/dev/null
    sleep 5
    cluster_sql postgres CHECKPOINT >/dev/null
  fi
}

# The replica that is left hangs on the frozen server and confirms nothing, until its readiness probe gives up
check_node_frozen() {
  local node
  put_primary_and_operator_on_one_node
  node=$(node_of "$(cluster_field status.currentPrimary)")
  start_writer
  docker pause "$node" >/dev/null
  assert_within "node frozen: writes work again without help" "$MAX_FROZEN_SECONDS" "$(seconds_until_writes_work "$MAX_FROZEN_SECONDS")"
  check_writes_stay "node frozen"
  check_nothing_lost "node frozen"
  docker unpause "$node" >/dev/null
  # The operator notices a replica that does not fit within seconds
  sleep 15
  rebuild_fenced_instance
  check_rejoin "node frozen"
}

main() {
  local cases=("$@") name
  ((${#cases[@]} > 0)) || cases=(off frozen)
  create_test_cluster
  delete_databases_of_earlier_test
  deploy_postgresql
  use_three_instances
  for name in "${cases[@]}"; do
    case $name in
    off) check_node_off ;;
    frozen) check_node_frozen ;;
    *) log "unknown case $name, use off or frozen"; exit 2 ;;
    esac
  done
  finish_tests
}

main "$@"
