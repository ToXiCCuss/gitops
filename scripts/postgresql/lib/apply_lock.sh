#!/usr/bin/env bash
# One run of apply_declared.sh or restore_databases.sh per server. Two runs at the same time would both find a login missing and store their own
# password in Vault, and the login could end up with the one that is not in Vault. No later run would notice.
#
# During a restore an apply would create the databases that are not restored yet, empty.
#
# Library of both scripts, uses die() of database-common.sh and postgres_psql() of postgresql-connection.sh.

readonly APPLY_LOCK_KEY=20261225
readonly APPLY_LOCK_TIMEOUT=5min

# The lock belongs to the session of a psql in the background. It ends with this script, also if that is killed: then
# its input is closed. The keepalives are for a lost node, whose connection nobody closes.
hold_apply_lock() {
  local answer
  coproc APPLY_LOCK_SESSION { postgres_psql --no-psqlrc --quiet --no-align --tuples-only -v ON_ERROR_STOP=1 2>&1; }
  cat >&"${APPLY_LOCK_SESSION[1]}" <<SQL
SET tcp_keepalives_idle = 30;
SET tcp_keepalives_interval = 10;
SET tcp_keepalives_count = 3;
SET lock_timeout = '$APPLY_LOCK_TIMEOUT';
SELECT 'locked' FROM pg_advisory_lock($APPLY_LOCK_KEY);
SQL
  read -r answer <&"${APPLY_LOCK_SESSION[0]}" || true
  [[ ${answer:-} == locked ]] || die "another run of apply_declared.sh or restore_databases.sh holds the lock: ${answer:-no answer}"
}
