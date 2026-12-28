#!/usr/bin/env bash
# The monitoring in a local k3d cluster with three nodes and a small HTTP server in place of Discord: an alert arrives exactly
# once, also while a node is off, and dashboards, logs and traces work.
# Needs what tests/postgresql/lib/cluster.sh names, and the internet for the charts and the GeoIP files of Alloy.
# Usage: stack-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster)
set -euo pipefail

readonly TEST_CLUSTER_NAME="gitops-monitoring"
# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"
# shellcheck source=../postgresql/lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/cluster.sh"

readonly MONITORING="$REPOSITORY_ROOT/kubernetes/monitoring"
readonly CRDS="$REPOSITORY_ROOT/kubernetes/infra/helm/prometheus-operator-crds.yaml"
readonly MONITORING_NAMESPACE="prometheus"
readonly TOOLS_IMAGE="python:3.14-alpine"
readonly TOOLS="test-tools"
readonly WAIT_SECONDS=300
readonly GRAFANA_PASSWORD="only-for-this-test"
readonly TRACE_ID="5b8efff798038103d269b633813fc60c"

monitoring() { kubectl -n "$MONITORING_NAMESPACE" "$@"; }

# in_tools <python code> [argument]...
in_tools() {
  local code=$1
  shift
  monitoring exec "$TOOLS" -- python -c "$code" "$@"
}

wait_until() {
  local description=$1 end=$((SECONDS + WAIT_SECONDS))
  shift
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || {
      log "timeout: $description"
      return 1
    }
    sleep 3
  done
}

check_old_hosts() {
  assert_equals "nothing refers to the former servers" "" "$(grep -rlE 'docker01|k8sdev01|server\.lan' "$MONITORING" || true)"
}

# chart_values <application file>: the values as Argo CD passes them on, with the names and addresses of the test
chart_values() {
  application_field "$1" 'a["spec"]["source"].get("plugin", {"env": [{"value": ""}]})["env"][0]["value"]' |
    sed -e 's/\$\$/$/g' -e "s#<path:argocd/data/prometheus\#discord_webhook_url>#http://$TOOLS.$MONITORING_NAMESPACE:8080/discord#" \
      -e "s#<path:argocd/data/prometheus\#password>#$GRAFANA_PASSWORD#" -e 's#<path:[^>]*>#unused#' \
      -e "s/nodecw01/${CLUSTER_NODES[0]}/"
}

# chart_command <helm command> <application file> [option]...
chart_command() {
  local command=$1 file=$2 source='a["spec"]["source"]' release chart repository version namespace
  shift 2
  release=$(application_field "$file" 'a["metadata"]["name"]')
  chart=$(application_field "$file" "${source}[\"chart\"]")
  repository=$(application_field "$file" "${source}[\"repoURL\"]")
  version=$(application_field "$file" "${source}[\"targetRevision\"]")
  namespace=$(application_field "$file" 'a["spec"]["destination"]["namespace"]')
  chart_values "$file" | helm "$command" "$release" "$chart" --repo "$repository" --version "$version" --namespace "$namespace" --values - "$@"
}

install_chart() {
  chart_command install "$1" --create-namespace --wait --timeout 300s 2>&1 >/dev/null | { grep -v 'Endpoints is deprecated' >&2 || true; }
}

# All images of the charts once from the local Docker, not on every node from the internet
load_chart_images() {
  local images
  images=$(for file in "$MONITORING"/helm/*.yaml; do chart_command template "$file"; done |
    grep -oE '(image: |prometheus-config-reloader=|baseImage=)"?[^" ]+' | sed -E 's/^(image: |[a-z-]+=)"?//; s/@sha256.*//' | grep : | sort -u)
  # shellcheck disable=SC2086  # one word per image
  load_images $images "$TOOLS_IMAGE"
}

# Keeps what is sent to /discord in memory and returns it with GET
start_tools() {
  monitoring apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $TOOLS, labels: {app: $TOOLS}}
spec:
  nodeName: ${CLUSTER_NODES[0]}
  terminationGracePeriodSeconds: 1
  containers:
    - name: tools
      image: $TOOLS_IMAGE
      command:
        - python
        - -uc
        - |
          import http.server
          messages = []
          class Discord(http.server.BaseHTTPRequestHandler):
              def do_POST(self):
                  messages.append(self.rfile.read(int(self.headers["Content-Length"])))
                  self.send_response(204)
                  self.end_headers()
              def do_GET(self):
                  self.send_response(200)
                  self.end_headers()
                  self.wfile.write(b"\n".join(messages))
              def log_message(self, *arguments):
                  pass
          print("a line for loki 4711")
          http.server.ThreadingHTTPServer(("", 8080), Discord).serve_forever()
---
apiVersion: v1
kind: Service
metadata: {name: $TOOLS}
spec:
  selector: {app: $TOOLS}
  ports: [{port: 8080}]
YAML
  monitoring wait "pod/$TOOLS" --for=condition=Ready --timeout=60s >/dev/null
}

# TestNow fires at once, TestNodeLost as soon as a node is not ready
create_test_alerts() {
  monitoring apply -f - >/dev/null <<YAML
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: test}
spec:
  groups:
    - name: test
      rules:
        - {alert: TestNow, expr: vector(1), labels: {severity: warning}, annotations: {summary: now}}
        - {alert: TestNodeLost, expr: 'max by (node) (kube_node_status_condition{condition="Ready", status="true"}) == 0', labels: {severity: warning}, annotations: {summary: lost}}
YAML
}

deploy_stack() {
  local file
  chart_command install "$CRDS" --create-namespace >/dev/null
  kubectl wait crd/prometheuses.monitoring.coreos.com --for=condition=Established --timeout=60s >/dev/null
  load_chart_images
  start_tools
  local pids=()
  for file in "$MONITORING"/helm/*.yaml; do
    install_chart "$file" &
    pids+=($!)
  done
  for file in "${pids[@]}"; do wait "$file"; done
  kubectl apply --server-side -f "$(native_path "$MONITORING/kubectl")" >/dev/null 2>"$KUBECONFIG_DIRECTORY/kinds" ||
    grep -vE 'networking.istio.io|netbird.io|namespaces "(istio-internal|argocd|postgresql)" not found|ensure CRDs' "$KUBECONFIG_DIRECTORY/kinds" >&2 || true
  create_test_alerts
}

node_of() { monitoring get pods -l "app.kubernetes.io/name=$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}'; }

# messages_about <alert>: how often Discord was told that it fires
messages_about() {
  in_tools 'import sys, urllib.request
body = urllib.request.urlopen("http://localhost:8080/").read().decode()
print(sum("FIRING" in line and sys.argv[1] in line for line in body.splitlines()))' "$1"
}

is_reported() { [[ $(messages_about "$1") -ge 1 ]]; }

# query <instance or service> <PromQL>: the number of series
query() {
  in_tools 'import json, sys, urllib.parse, urllib.request
url = "http://%s:9090/api/v1/query?%s" % (sys.argv[1], urllib.parse.urlencode({"query": sys.argv[2]}))
print(len(json.load(urllib.request.urlopen(url))["data"]["result"]))' "$1" "$2"
}

has_series() { [[ $(query "$1" "$2") -ge 1 ]]; }

grafana() {
  in_tools 'import base64, sys, urllib.request
request = urllib.request.Request("http://grafana" + sys.argv[1], headers={"Authorization": "Basic " + base64.b64encode(("admin:" + sys.argv[2]).encode()).decode()})
print(urllib.request.urlopen(request).read().decode())' "$1" "$GRAFANA_PASSWORD"
}

dashboard_count() { grafana '/api/search?type=dash-db&limit=500' | python -I -c 'import json, sys; print(len(json.load(sys.stdin)))' | tr -d '\r'; }

all_dashboards_loaded() { [[ $(dashboard_count) == "$1" ]]; }

test_spread() {
  assert_equals "Prometheus runs on two nodes" 2 "$(node_of prometheus | sort -u | grep -c .)"
  assert_equals "Alertmanager runs on two nodes" 2 "$(node_of alertmanager | sort -u | grep -c .)"
}

test_alert_once() {
  wait_until "the test alert arrives" is_reported TestNow || true
  # A second message would come from the other Alertmanager within its waiting time of 15 s
  sleep 40
  assert_equals "an alert of both instances arrives once" 1 "$(messages_about TestNow)"
}

test_dashboards() {
  local expected output
  expected=$(find "$MONITORING/kubectl" -name 'dashboard-*.yaml' | wc -l | tr -d ' ')
  wait_until "all dashboards are loaded" all_dashboards_loaded "$expected" || true
  assert_equals "every dashboard is loaded" "$expected" "$(dashboard_count)"
  # The last line proves that the queries were sent
  output=$(invalid_queries backups forgejo status volumes)
  assert_equals "every query of the changed dashboards is valid" "all queries sent" "$output"
}

# invalid_queries <dashboard>...: the PromQL that Prometheus refuses. Grafana fills in its variables itself, here they get
# fixed values, and the queries for Loki are left out
invalid_queries() {
  local name
  for name in "$@"; do
    python -I -c 'import json, re, sys, yaml
data = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["data"]
sys.stdout.reconfigure(newline="\n")
targets = [t for d in data.values() for p in json.loads(d)["panels"] for t in p.get("targets", [])
           if (t.get("datasource") or p["datasource"])["uid"] != "loki"]
print(json.dumps([re.sub(r"\$__(range|interval|rate_interval)\b", "5m", t["expr"].replace("$__interval_ms", "300000")) for t in targets]))' \
      "$(native_path "$MONITORING/kubectl/dashboard-$name.yaml")"
  done | monitoring exec -i "$TOOLS" -- python -c 'import json, sys, urllib.error, urllib.parse, urllib.request
for line in sys.stdin:
    for expression in json.loads(line):
        try: urllib.request.urlopen("http://prometheus-prometheus:9090/api/v1/query?" + urllib.parse.urlencode({"query": expression}))
        except urllib.error.HTTPError as error: print(expression, json.load(error)["error"])
print("all queries sent")'
}

log_line_found() {
  in_tools 'import json, sys, urllib.parse, urllib.request
query = urllib.parse.urlencode({"query": "{namespace=\"prometheus\", pod=\"test-tools\"} |= \"4711\""})
sys.exit(not json.load(urllib.request.urlopen("http://loki.loki:3100/loki/api/v1/query_range?" + query))["data"]["result"])'
}

send_span() {
  in_tools 'import json, sys, time, urllib.request
end = time.time_ns()
span = {"traceId": sys.argv[1], "spanId": "eee19b7ec3c1b174", "name": "test", "kind": 2, "startTimeUnixNano": str(end - 10**8), "endTimeUnixNano": str(end)}
resource = {"attributes": [{"key": "service.name", "value": {"stringValue": "stack-test"}}]}
body = json.dumps({"resourceSpans": [{"resource": resource, "scopeSpans": [{"spans": [span]}]}]}).encode()
urllib.request.urlopen(urllib.request.Request("http://tempo.tempo:4318/v1/traces", body, {"Content-Type": "application/json"}))' "$TRACE_ID"
}

test_logs_and_traces() {
  local instance series='traces_spanmetrics_calls_total{service="stack-test"}' status=0
  wait_until "the log line is in Loki" log_line_found || status=$?
  assert_equals "a log line reaches Loki" 0 "$status"
  wait_until "Tempo takes a span" send_span || true
  for instance in 0 1; do
    status=0
    wait_until "the metrics of the span" has_series "prometheus-prometheus-$instance.prometheus-operated" "$series" || status=$?
    assert_equals "Prometheus $instance has the metrics of the span" 0 "$status"
  done
}

# The server of k3d carries the API and stays on, so an agent has to have both
node_with_both() { comm -12 <(node_of prometheus | sort) <(node_of alertmanager | sort) | grep agent | head -1; }

# When the only common node is the server, its Alertmanager moves to the agent with the other Prometheus
move_alertmanager_to_agent() {
  local pod
  pod=$(monitoring get pods -l app.kubernetes.io/name=alertmanager --field-selector "spec.nodeName=${CLUSTER_NODES[0]}" -o name)
  kubectl cordon "${CLUSTER_NODES[0]}" >/dev/null
  monitoring delete "$pod" >/dev/null
  wait_until "Alertmanager runs on an agent" node_with_both
  monitoring wait pod -l app.kubernetes.io/name=alertmanager --for=condition=Ready --timeout=120s >/dev/null
  kubectl uncordon "${CLUSTER_NODES[0]}" >/dev/null
}

test_lost_node() {
  local node
  node=$(node_with_both) || { move_alertmanager_to_agent; node=$(node_with_both); }
  docker stop -t 1 "$node" >/dev/null
  wait_until "the lost node is reported" is_reported TestNodeLost || true
  sleep 40
  assert_equals "the loss of a node with a Prometheus and an Alertmanager arrives once" 1 "$(messages_about TestNodeLost)"
}

main() {
  check_old_hosts
  if ! compgen -G "$MONITORING/helm/*.yaml" >/dev/null; then
    assert_equals "the charts are in $MONITORING/helm" yes no
    finish_tests
  fi
  create_test_cluster
  deploy_stack
  test_spread
  test_alert_once
  test_dashboards
  test_logs_and_traces
  test_lost_node
  finish_tests
}

main "$@"
