#!/usr/bin/env bash
# The CronJob postgresql-apply creates what databases/postgresql.yaml declares, with the passwords in Vault. Needs what
# lib/cluster.sh names. Usage: apply-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster for the next test)
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"
# shellcheck source=lib/vault-and-git.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/vault-and-git.sh"
# shellcheck source=lib/apply-job.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/apply-job.sh"

ALL_LOGS=""

# run_and_log <job>: sets JOB_RESULT and JOB_LOG
run_and_log() {
  JOB_RESULT=$(run_apply_job "$1")
  JOB_LOG=$(kube logs "job/$1" 2>&1)
  ALL_LOGS+=$JOB_LOG
}

# can_log_in <login> <database>
can_log_in() {
  vault_password "$1" | kube exec -i "$CLIENT_POD" -- sh -c "read -r PGPASSWORD; export PGPASSWORD; psql -qAt -U $1 -d $2 -c 'SELECT session_user'" 2>&1
}

# A pod that dies in the middle, for example with its node
check_interrupted_run() {
  local attempt=0
  kube create job interrupted --from=cronjob/postgresql-apply >/dev/null
  until [[ $(cluster_sql postgres "SELECT count(*) FROM pg_roles WHERE rolname = 'er_launcher_owner'") == 1 ]]; do
    attempt=$((attempt + 1))
    ((attempt < 90)) || { log "the first login does not appear: $(kube logs job/interrupted 2>&1 | tail -5)"; exit 1; }
    sleep 0.5
  done
  kube delete job interrupted --grace-period=0 --force >/dev/null 2>&1
  assert_equals "interrupted run: the last database is still missing" 0 \
    "$(cluster_sql postgres "SELECT count(*) FROM pg_database WHERE datname = 'edgerunner_dev'")"

  run_and_log first
  assert_equals "next run: succeeds" Complete "$JOB_RESULT"
}

check_logins() {
  local database
  for database in er_launcher er_launcher_dev developer_portal forgejo keycloak edgerunner edgerunner_dev rt_games_launcher rt_games_launcher_dev; do
    assert_equals "login ${database}_owner with the password in Vault" "${database}_owner" "$(can_log_in "${database}_owner" "$database")"
  done
}

check_second_run() {
  run_and_log second
  assert_equals "second run: succeeds" Complete "$JOB_RESULT"
  assert_equals "second run: changes nothing" "" "$(grep -E '^(created|updated|stored)' <<<"$JOB_LOG" || true)"
}

check_vault_outage() {
  commit_to_git "sed -i 's/^  forgejo: {}/  forgejo: {}\n  shop: {}/' databases/postgresql.yaml"
  vault_reachable false
  run_and_log without-vault
  assert_equals "Vault not reachable: the run fails" Failed "$JOB_RESULT"
  assert_equals "Vault not reachable: no login without a stored password" 0 \
    "$(cluster_sql postgres "SELECT count(*) FROM pg_roles WHERE rolname = 'shop_owner'")"
  vault_reachable true
  run_and_log new-database
  assert_equals "new database: the next run succeeds" Complete "$JOB_RESULT"
  assert_equals "new database: its login works" shop_owner "$(can_log_in shop_owner shop)"
}

check_no_password_in_logs() {
  local login password
  for login in keycloak_owner forgejo_owner shop_owner; do
    password=$(vault_password "$login")
    assert_equals "log: a password of $login exists" 1 "$((${#password} > 20))"
    assert_not_contains "log: does not show the password of $login" "$password" "$ALL_LOGS"
  done
}

main() {
  create_test_cluster
  delete_databases_of_earlier_test
  deploy_apply_job
  check_interrupted_run
  check_logins
  check_second_run
  check_vault_outage
  check_no_password_in_logs
  finish_tests
}

main "$@"
