#!/usr/bin/env bash
# Sourced after vault-and-git.sh: the CronJob postgresql-apply in the test cluster.

readonly APPLY_MANIFEST="$MANIFESTS/kubectl/kube-postgresql-apply.yaml"
readonly JOB_TIMEOUT_SECONDS=120

# A kept cluster still has the databases of the test before
delete_databases_of_earlier_test() {
  if kube get cluster postgresql >/dev/null 2>&1; then
    kube delete cluster postgresql --wait >/dev/null
    kube wait pod --selector cnpg.io/cluster=postgresql --for=delete --timeout=60s >/dev/null 2>&1 || true
  fi
}

# The manifest as it is, without the object of the Vault operator (start_vault reads it) and with the local Git server
deploy_apply_job() {
  local branch
  [[ -f $APPLY_MANIFEST ]] || { log "$APPLY_MANIFEST is missing"; exit 1; }
  branch=$(manifest_value "$APPLY_MANIFEST" ConfigMap postgresql-apply 'o["data"]["GIT_BRANCH"]')
  deploy_postgresql &
  local deployment=$!
  # The namespace comes with PostgreSQL
  until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do sleep 1; done
  start_vault "$APPLY_MANIFEST"
  start_git_server "$branch"
  wait "$deployment"
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
objects = [o for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if o["kind"] != "KubernetesAuthEngineRole"]
for o in objects:
    if o["kind"] == "ConfigMap": o["data"]["GIT_REPOSITORY"] = sys.argv[2]
    if o["kind"] == "CronJob": o["spec"]["suspend"] = True
print(yaml.safe_dump_all(objects))' "$(native_path "$APPLY_MANIFEST")" "git://$GIT_POD/gitops" | kubectl apply -f - >/dev/null
  kube delete job --all >/dev/null
}

# run_apply_job <name>: prints Complete or Failed
run_apply_job() {
  local result="" end=$((SECONDS + JOB_TIMEOUT_SECONDS))
  kube create job "$1" --from=cronjob/postgresql-apply >/dev/null
  while [[ -z $result && $SECONDS -lt $end ]]; do
    result=$(kube get job "$1" -o go-template='{{range .status.conditions}}{{if and (eq .status "True") (or (eq .type "Complete") (eq .type "Failed"))}}{{.type}}{{end}}{{end}}')
    sleep 1
  done
  echo "${result:-Timeout}"
}
