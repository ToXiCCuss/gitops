#!/usr/bin/env bash
# The alerts for PostgreSQL in the cluster fire when they should and stay quiet otherwise (cases: postgresql-alerts.yaml).
# Needs Docker and python with PyYAML, changes nothing. Usage: postgresql-alerts-test.sh
set -euo pipefail

REPOSITORY_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly REPOSITORY_ROOT
readonly RULES="$REPOSITORY_ROOT/kubernetes/parked/monitoring/kubectl/alert-rules-postgresql.yaml"
readonly CASES="$REPOSITORY_ROOT/tests/monitoring/postgresql-alerts.yaml"
readonly PROMETHEUS_IMAGE="prom/prometheus:v3.17.0"

# promtool wants the groups without the Kubernetes object around them. As JSON, which is YAML too
rule_groups() {
  python -I -c 'import json, sys, yaml; print(json.dumps(yaml.safe_load(sys.stdin.buffer)["spec"]))' <"$RULES"
}

main() {
  local tool
  for tool in docker python; do
    command -v "$tool" >/dev/null || { echo "$tool is missing" >&2; exit 1; }
  done
  # Through stdin, so that no path has to be mounted
  { rule_groups; echo "---CASES---"; cat "$CASES"; } | MSYS_NO_PATHCONV=1 docker run --rm -i --entrypoint sh "$PROMETHEUS_IMAGE" -c '
    cd /tmp && cat >input && sed "/^---CASES---/,\$d" input >rules.yaml && sed "1,/^---CASES---/d" input >cases.yaml &&
    promtool check rules rules.yaml && promtool test rules cases.yaml'
}

main "$@"
