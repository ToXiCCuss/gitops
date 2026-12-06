#!/usr/bin/env bash
# Sourced by apply_declared.sh (scripts/mariadb): the constants of the functions in lib/. A readonly variable cannot
# be set again inside the subshell of a function, so the ones that more than one file uses live here.

# "<name>_role_owner" and "<username>_role_person" have to fit into the 80 characters of a MariaDB user name
# shellcheck disable=SC2034 # used by apply_declared.sh and the other files of this folder
readonly MAX_NAME_LENGTH=52
# MariaDB allows user names up to 80 characters, the full name <db>_<user> is checked before any change
# shellcheck disable=SC2034
readonly MAX_USER_NAME_LENGTH=80
# The host of every login of the scripts (roles have the host '')
# shellcheck disable=SC2034
readonly USER_HOST="%"
# The login of restic-backup (backup_user_create.sh): db_create grants it the new databases, user_delete keeps it
# shellcheck disable=SC2034
readonly BACKUP_USER="backup"

# kill_sessions <KILL statements, one per line> <description>: the sessions end, also with all their privileges. With
# --force a session that ended in between (Unknown thread id) does not stop the others. The caller defines
# mariadb_admin.
kill_sessions() {
  if [[ -z $1 ]]; then
    log "unchanged: no $2"
  elif [[ $DRY_RUN == true ]]; then
    log "[dry-run] terminated: $(wc -l <<<"$1") $2 (not executed)"
  else
    mariadb_admin --force <<<"$1" 2>/dev/null || true
    log "terminated: $(wc -l <<<"$1") $2"
  fi
}

# end_login_sessions <login>: the login (host %) cannot connect any more and its open sessions end. DROP USER alone
# leaves them open with all their privileges until they end, and a pool keeps them for hours. The caller defines
# mariadb_admin and apply_sql.
end_login_sessions() {
  apply_sql updated "$1 can no longer log in" <<<"ALTER USER '$1'@'$USER_HOST' ACCOUNT LOCK;"
  kill_sessions "$(mariadb_admin -e "SELECT CONCAT('KILL CONNECTION ', ID, ';') FROM information_schema.PROCESSLIST
    WHERE USER = '$1' AND ID <> CONNECTION_ID()")" "sessions of $1"
}

# ensure_login_unlocked <login>: a declared login can log in. user_delete, person_revoke and db_delete lock a login
# before they drop it; a run that stops in between (e.g. DROP DATABASE at its lock_wait_timeout) and a revert of the
# file would otherwise leave it locked for good. The caller defines mariadb_admin and apply_sql.
ensure_login_unlocked() {
  if [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.global_priv WHERE User = '$1' AND Host = '$USER_HOST'
    AND JSON_VALUE(Priv, '\$.account_locked') IN ('1', 'true')")" ]]; then
    apply_sql updated "$1 can log in again (it was locked by a delete that did not finish)" \
      <<<"ALTER USER '$1'@'$USER_HOST' ACCOUNT UNLOCK;"
  else
    log "unchanged: $1 is not locked"
  fi
}
