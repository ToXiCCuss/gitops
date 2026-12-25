#!/usr/bin/env bash
# Two runs of apply_declared.sh at the same time, for example the CronJob and a Job made by hand: the password in Vault
# is the one of the login. Needs Docker. Usage: overlap-test.sh
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"

readonly HOST="gitops-test-overlap-host"

# Slow enough that both runs would find the login missing. Notes the password as Vault would keep it
stub_slow_vault() {
  docker exec -i "$HOST" bash -c "cat >$WORK_DIR/scripts/lib/vault-store-password.sh; mkdir -p /tmp/vault; : >/tmp/vault-calls" <<'STUB'
require_vault_access() { :; }
vault_store_password() { echo "$2" >>/tmp/vault-calls; sleep 1; printf %s "$3" >"/tmp/vault/$2"; }
ensure_vault_entry_absent() { :; }
STUB
}

# apply_in_background <number>
apply_in_background() {
  docker exec "$HOST" bash -c "$WORK_DIR/scripts/postgresql/apply_declared.sh >/tmp/run-$1 2>&1; echo \$? >/tmp/status-$1" &
}

check_overlap() {
  local login
  apply_in_background 1
  apply_in_background 2
  wait
  assert_equals "both runs succeed" "0 0" "$(docker exec "$HOST" bash -c 'echo $(cat /tmp/status-1 /tmp/status-2)')"
  assert_equals "every password is stored once" "" "$(docker exec "$HOST" bash -c 'sort /tmp/vault-calls | uniq -d')"
  for login in forgejo_owner edgerunner_dev_owner; do
    assert_equals "$login logs in with the password in Vault" "$login" \
      "$(docker exec "$HOST" bash -c "PGPASSWORD=\$(cat /tmp/vault/$login) psql -h \$(hostname -i) -qAt -U $login -d ${login%_owner} -c 'SELECT session_user'" 2>&1)"
  done
}

# A run that was killed must not keep the next one out
check_killed_run() {
  local status=0
  docker exec "$HOST" sh -c "sudo -u postgres psql -qAt -c \"DROP DATABASE edgerunner_dev\" -c \"DROP ROLE edgerunner_dev_owner\"" >/dev/null
  docker exec "$HOST" bash -c "timeout --signal=KILL 2 $WORK_DIR/scripts/postgresql/apply_declared.sh" >/dev/null 2>&1 || true
  docker exec "$HOST" timeout 60 "$WORK_DIR/scripts/postgresql/apply_declared.sh" >/dev/null 2>&1 || status=$?
  assert_equals "after a killed run: the next one succeeds" 0 "$status"
}

main() {
  build_test_images
  start_network gitops-test-overlap
  # --init: as process 1 PostgreSQL would inherit the processes of the killed run and take their end for a crash
  start_container "$HOST" "$HOST_IMAGE" --init -e POSTGRES_PASSWORD=only-for-this-test
  stub_slow_vault
  wait_for_postgres "$HOST"
  check_overlap
  check_killed_run
  finish_tests
}

main "$@"
