#!/usr/bin/env bash
# The alerts fire when they should and stay quiet otherwise: every alert-rules*.yaml of the monitoring and the rules of the DNS
# failover against the cases in tests/monitoring/*-alerts.yaml. Needs Docker and python with PyYAML, changes nothing. Usage: alerts-test.sh
set -euo pipefail

REPOSITORY_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly REPOSITORY_ROOT
readonly RULES_DIRECTORY="$REPOSITORY_ROOT/kubernetes/monitoring/kubectl"
readonly DNS_FAILOVER_RULES="$REPOSITORY_ROOT/kubernetes/infra/dns-failover/monitoring.yaml"
readonly CASES_DIRECTORY="$REPOSITORY_ROOT/tests/monitoring"
readonly PROMETHEUS_IMAGE="prom/prometheus:v3.17.0"

# promtool wants the groups without the Kubernetes objects around them. As JSON, which is YAML too
rule_groups() {
  python -I -c '
import json, sys, yaml
groups = []
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as file:
        rules = [document for document in yaml.safe_load_all(file) if document and document["kind"] == "PrometheusRule"]
    groups += [group for rule in rules for group in rule["spec"]["groups"]]
names = [group["name"] for group in groups]
assert len(names) == len(set(names)), f"a group exists twice: {names}"
print(json.dumps({"groups": groups}))' "$RULES_DIRECTORY"/alert-rules*.yaml "$DNS_FAILOVER_RULES"
}

main() {
  local tool work_directory
  for tool in docker python; do
    command -v "$tool" >/dev/null || { echo "$tool is missing" >&2; exit 1; }
  done
  work_directory=$(mktemp -d)
  # shellcheck disable=SC2064  # the path is known now
  trap "rm -rf '$work_directory'" EXIT
  rule_groups >"$work_directory/rules.yaml"
  cp "$CASES_DIRECTORY"/*-alerts.yaml "$work_directory/"
  # Through stdin, so that no path has to be mounted. Without lint: WorkloadIncomplete exists twice on purpose
  tar -C "$work_directory" -cf - . | MSYS_NO_PATHCONV=1 docker run --rm -i --entrypoint sh "$PROMETHEUS_IMAGE" -c '
    mkdir /tmp/rules && cd /tmp/rules && tar -xf - && promtool check rules --lint=none rules.yaml && promtool test rules *-alerts.yaml'
}

main "$@"
