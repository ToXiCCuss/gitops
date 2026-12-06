#!/usr/bin/env bash
# Library of apply_declared.sh: the constants that it and the functions of this folder share. They are defined once,
# because a readonly variable cannot be defined again in the subshell of a function.

# "<name>_role_owner" has to fit into the 63 bytes of a PostgreSQL identifier
# shellcheck disable=SC2034 # used by apply_declared.sh and the other files of this folder
readonly MAX_NAME_LENGTH=52
# A schema name is not part of a role name, so it may use the whole 63 bytes
# shellcheck disable=SC2034
readonly MAX_SCHEMA_NAME_LENGTH=63
# PostgreSQL cuts longer role names to 63 bytes without an error, so the full login name <db>_<user> is checked
# shellcheck disable=SC2034
readonly MAX_LOGIN_NAME_LENGTH=63
# The role comment that marks personal logins (person_grant, person_revoke, export_declared.sh use the same text)
# shellcheck disable=SC2034
readonly PERSON_MARKER="gitops: person login"

# ensure_login_can_log_in <login>: a declared login keeps LOGIN. user_delete and person_revoke set NOLOGIN before they
# drop a login; a run that stops in between (e.g. at the lock_timeout of user_delete) and a revert of the file would
# otherwise leave it without for good. The caller defines psql_admin (psql as postgres with ON_ERROR_STOP) and DRY_RUN.
ensure_login_can_log_in() {
  if [[ -n "$(psql_admin --no-align --tuples-only -v login_name="$1" <<<"SELECT 1 FROM pg_roles WHERE rolname = :'login_name' AND NOT rolcanlogin")" ]]; then
    if [[ $DRY_RUN == true ]]; then
      log "[dry-run] updated: $1 can log in again (not executed)"
    else
      psql_admin -v login_name="$1" <<<'ALTER ROLE :"login_name" LOGIN;'
      log "updated: $1 can log in again (it was NOLOGIN from a delete that did not finish)"
    fi
  else
    log "unchanged: $1 can log in"
  fi
}
