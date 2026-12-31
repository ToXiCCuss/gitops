#!/usr/bin/env bash
# Ensures a login <database_name>_<username> that is a member of exactly one role of the database
# (<db>_role_ro or _rw, created by db_create.sh). The only login with owner access is <db>_owner of db_create.sh
# (applications that roll out DDL, e.g. Liquibase, use it).
#
# Idempotent: an existing user keeps its password and only gets the role membership and privileges
# it is missing. The password of a newly created user goes to Vault
# (databases/postgresql/<db>_<username>) and is never printed (user_password.sh sets a new one).
#
# Library of apply_declared.sh, which sources it and calls the function for what databases/postgresql.yaml
# declares; it is not run on its own (databases and logins are only made through GitOps). The function runs in a
# subshell, so its helpers and variables stay inside the call. It uses DRY_RUN of apply_declared.sh and the
# libraries apply_declared.sh sources (database-common.sh, postgresql-owner-role.sh, common.sh).
#
# Call: user_create <database_name> <username> <role_type: ro|rw>

user_create() (
  DB_NAME=""
  FULL_USER=""
  TARGET_ROLE=""
  ROLE_RO=""
  ROLE_RW=""
  ROLE_OWNER=""

  parse_arguments() {
    ARGUMENTS=("$@")
    ((${#ARGUMENTS[@]} == 3)) || die "wrong arguments, call: user_create <database_name> <username> <role_type: ro|rw>"

    DB_NAME=${ARGUMENTS[0]}
    validate_name "database name" "$DB_NAME" "$MAX_NAME_LENGTH"
    validate_name "username" "${ARGUMENTS[1]}" "$MAX_NAME_LENGTH"
    FULL_USER="${DB_NAME}_${ARGUMENTS[1]}"
    ((${#FULL_USER} <= MAX_LOGIN_NAME_LENGTH)) ||
      die "the login name $FULL_USER has ${#FULL_USER} characters, PostgreSQL allows $MAX_LOGIN_NAME_LENGTH"
    ROLE_RO="${DB_NAME}_role_ro"
    ROLE_RW="${DB_NAME}_role_rw"
    ROLE_OWNER="${DB_NAME}_role_owner"

    case ${ARGUMENTS[2]} in
    ro) TARGET_ROLE=$ROLE_RO ;;
    rw) TARGET_ROLE=$ROLE_RW ;;
    *) die "invalid role type '${ARGUMENTS[2]}', use 'ro' or 'rw' (owner access is the login ${DB_NAME}_owner of db_create.sh)" ;;
    esac
  }

  # The names reach the SQL as psql variables (:"x" is an identifier, :'x' a literal), never by string concatenation
  psql_admin() {
    postgres_psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 \
      -v db_name="$DB_NAME" -v full_user="$FULL_USER" -v target_role="$TARGET_ROLE" \
      -v role_ro="$ROLE_RO" -v role_rw="$ROLE_RW" -v role_owner="$ROLE_OWNER" -v person_marker="$PERSON_MARKER" "$@"
  }

  # query_value <sql>: the first column of the result, empty if there is no row
  query_value() {
    psql_admin --no-align --tuples-only <<<"$1"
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

  require_database_and_role() {
    [[ -n "$(query_value "SELECT 1 FROM pg_database WHERE datname = :'db_name'")" ]] ||
      die "database $DB_NAME does not exist (declare it in databases/postgresql.yaml)"
    [[ -n "$(query_value "SELECT 1 FROM pg_roles WHERE rolname = :'target_role'")" ]] ||
      die "role $TARGET_ROLE does not exist (declare it in databases/postgresql.yaml)"
    [[ -z "$(query_value "SELECT 1 FROM pg_roles WHERE rolname = :'full_user' AND shobj_description(oid, 'pg_authid') = :'person_marker'")" ]] ||
      die "$FULL_USER is a personal login of person_grant.sh, it cannot become an application login"
  }

  ensure_user() {
    if [[ -n "$(query_value "SELECT 1 FROM pg_roles WHERE rolname = :'full_user'")" ]]; then
      log "unchanged: user $FULL_USER (password kept, user_password.sh sets a new one)"
    else
      local password
      password=$(generate_password)
      # Into Vault first: if that fails nothing was created, and a rerun after a later failure just generates a new one
      [[ $DRY_RUN == true ]] || vault_store_password "$POSTGRESQL_SERVER/$FULL_USER" "$FULL_USER" "$password"
      apply_sql "$DB_NAME" created "user $FULL_USER" <<SQL
\\set user_password '$password'
CREATE USER :"full_user" WITH PASSWORD :'user_password';
SQL
    fi
  }

  # The user belongs to exactly one of the three roles of the database, so it moves if it had another one
  ensure_role_membership() {
    local current
    current=$(query_value "
    SELECT string_agg(b.rolname, ' ' ORDER BY b.rolname)
    FROM pg_auth_members m
    JOIN pg_roles r ON r.oid = m.member
    JOIN pg_roles b ON b.oid = m.roleid
    WHERE r.rolname = :'full_user' AND b.rolname IN (:'role_ro', :'role_rw')")

    if [[ $current == "$TARGET_ROLE" ]]; then
      log "unchanged: $FULL_USER is member of $TARGET_ROLE"
    else
      apply_sql "$DB_NAME" updated "membership of $FULL_USER (was: ${current:-none}, now: $TARGET_ROLE)" <<'SQL'
SELECT format('REVOKE %I FROM %I', b.rolname, :'full_user')
FROM pg_auth_members m
JOIN pg_roles r ON r.oid = m.member
JOIN pg_roles b ON b.oid = m.roleid
WHERE r.rolname = :'full_user' AND b.rolname IN (:'role_ro', :'role_rw')
  AND b.rolname <> :'target_role'
\gexec
GRANT :"target_role" TO :"full_user";
SQL
    fi
  }

  # Grants can be repeated without effect, so they are applied on every run. New objects get their privileges from
  # the default privileges FOR ROLE <db>_role_owner (db_create.sh)
  apply_role_privileges() {
    apply_sql "$DB_NAME" applied "privileges of the roles on the existing objects in $DB_NAME" <<'SQL'
-- Roles have access to the existing objects in the public schema
GRANT USAGE ON SCHEMA public TO :"role_ro", :"role_rw", :"role_owner";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO :"role_ro";
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO :"role_ro";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"role_rw";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"role_rw";
GRANT ALL ON ALL TABLES IN SCHEMA public TO :"role_owner";
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO :"role_owner";
SQL
  }

  main() {
    parse_arguments "$@"
    require_commands openssl
    require_postgres_client
    require_vault_access
    require_database_and_role

    ensure_user
    ensure_login_can_log_in "$FULL_USER"
    ensure_role_membership
    apply_role_privileges
    log "Done: $FULL_USER"
  }

  main "$@"
)
