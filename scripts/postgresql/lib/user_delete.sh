#!/usr/bin/env bash
# Ensures the login <database_name>_<username> does not exist: it can no longer log in, its sessions are terminated, its objects
# in the database go to <db>_role_owner, its privileges are removed and the login is dropped.
#
# Idempotent: a missing login is reported as unchanged. The password in Vault (databases/postgresql/<login>) is
# deleted first, whether the login still exists or not, so a repeated run also cleans up an old leftover.
# The delete needs the current policy of kubernetes/infra/kubectl/kube-vault-config.yaml (databases-write).
#
# Refused for <db>_owner (it belongs to the database, db_delete.sh removes it with it) and for personal logins of
# person_grant.sh (person_revoke.sh removes them).
#
# Library of apply_declared.sh, which sources it and calls the function for what databases/postgresql.yaml
# declares; it is not run on its own (databases and logins are only made through GitOps). The function runs in a
# subshell, so its helpers and variables stay inside the call. It uses DRY_RUN of apply_declared.sh and the
# libraries apply_declared.sh sources (database-common.sh, postgresql-owner-role.sh, common.sh).
#
# Call: user_delete <database_name> <username>

user_delete() (
  DB_NAME=""
  FULL_USER=""
  ROLE_OWNER=""

  parse_arguments() {
    ARGUMENTS=("$@")
    ((${#ARGUMENTS[@]} == 2)) || die "wrong arguments, call: user_delete <database_name> <username>"

    DB_NAME=${ARGUMENTS[0]}
    validate_name "database name" "$DB_NAME" "$MAX_NAME_LENGTH"
    validate_name "username" "${ARGUMENTS[1]}" "$MAX_NAME_LENGTH"
    FULL_USER="${DB_NAME}_${ARGUMENTS[1]}"
    ROLE_OWNER="${DB_NAME}_role_owner"
    [[ ${ARGUMENTS[1]} != owner ]] ||
      die "$FULL_USER belongs to the database $DB_NAME and is removed with it (removed: databases: in databases/postgresql.yaml)"
  }

  # The names reach the SQL as psql variables (:"x" is an identifier, :'x' a literal), never by string concatenation
  psql_admin() {
    sudo -u postgres psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 \
      -v db_name="$DB_NAME" -v full_user="$FULL_USER" -v role_owner="$ROLE_OWNER" -v person_marker="$PERSON_MARKER" \
      -v lock_timeout="$OWNER_ROLE_LOCK_TIMEOUT" "$@"
  }

  # query_exists <sql>: true if the query returns a row
  query_exists() {
    [[ -n "$(psql_admin --no-align --tuples-only <<<"$1")" ]]
  }

  # apply_sql <database> <outcome> <resource>: runs the SQL from stdin, or only reports it with --dry-run
  apply_sql() {
    local database=$1 outcome=$2 resource=$3
    if [[ $DRY_RUN == true ]]; then
      log "[dry-run] $outcome: $resource (not executed)"
    else
      psql_admin -d "$database"
      log "$outcome: $resource"
    fi
  }

  # The default privileges that user_create.sh sets FOR ROLE the login are objects that depend on it, so they
  # have to go before DROP ROLE. Its tables are handed to the owner role first, nothing is dropped with them.
  # A lock of a running application fails the run after the lock_timeout of postgresql-owner-role.sh instead of
  # holding it until the unit stops it; the next run tries again.
  release_objects_of_user() {
    if query_exists "SELECT 1 FROM pg_database WHERE datname = :'db_name'"; then
      apply_sql "$DB_NAME" updated "objects and privileges of $FULL_USER in $DB_NAME" <<'SQL'
BEGIN;
SET LOCAL lock_timeout = :'lock_timeout';
REASSIGN OWNED BY :"full_user" TO :"role_owner";
DROP OWNED BY :"full_user";
COMMIT;
SQL
    fi
  }

  # Checked before the Vault entry is deleted, so a refused run changes nothing
  require_not_person_login() {
    if query_exists "SELECT 1 FROM pg_roles WHERE rolname = :'full_user'
    AND shobj_description(oid, 'pg_authid') = :'person_marker'"; then
      die "$FULL_USER is a personal login, take it out of people: in databases/postgresql.yaml"
    fi
  }

  ensure_user_absent() {
    if query_exists "SELECT 1 FROM pg_roles WHERE rolname = :'full_user'"; then
      # NOLOGIN first, so a pool of the application cannot connect again after its sessions were terminated
      apply_sql postgres updated "$FULL_USER can no longer log in" <<<'ALTER ROLE :"full_user" NOLOGIN;'
      apply_sql postgres terminated "sessions of $FULL_USER" >/dev/null <<'SQL'
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = :'full_user' AND pid <> pg_backend_pid();
SQL
      release_objects_of_user
      apply_sql postgres dropped "login $FULL_USER" <<<'DROP ROLE :"full_user";'
    else
      log "unchanged: login $FULL_USER does not exist"
    fi
  }

  main() {
    parse_arguments "$@"
    require_commands sudo psql
    require_vault_access
    require_not_person_login

    ensure_vault_entry_absent "postgresql/$FULL_USER"
    ensure_user_absent
  }

  main "$@"
)
