#!/usr/bin/env bash
# Ensures a MariaDB database (schema) with its three roles (<db>_role_ro, _rw, _owner) and the login <db>_owner.
# <db>_owner has the privileges of <db>_role_owner also directly: views and events run with the privileges of their
# DEFINER, and MariaDB does not enable the default role of the DEFINER there. So the views and events the login
# creates work without DEFINER = CURRENT_ROLE (the application need not know it).
#
# Idempotent: a missing part is created, an existing part is left as it is, so a run that was aborted
# can simply be started again. The password of a newly created <db>_owner goes to Vault
# (databases/mariadb/<db>_owner) and is never printed; an existing user keeps its password
# (user_password.sh sets a new one).
#
# Library of apply_declared.sh, which sources it and calls the function for what databases/mariadb.yaml
# declares; it is not run on its own (databases and logins are only made through GitOps). The function runs in a
# subshell, so its helpers and variables stay inside the call. It uses DRY_RUN of apply_declared.sh and the
# libraries apply_declared.sh sources (database-common.sh, mariadb-definer.sh, common.sh).
#
# Call: db_create <database_name>

db_create() (
  # The backup login gets its privileges per database (no grant on *.*, that would open mysql); backup_user_create.sh
  # grants the same on the existing databases
  readonly BACKUP_PRIVILEGES="SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES"

  DB_NAME=""
  DB_USER=""
  ROLE_RO=""
  ROLE_RW=""
  ROLE_OWNER=""

  parse_arguments() {
    ARGUMENTS=("$@")
    ((${#ARGUMENTS[@]} == 1)) || die "wrong arguments, call: db_create <database_name>"

    DB_NAME=${ARGUMENTS[0]}
    validate_name "database name" "$DB_NAME" "$MAX_NAME_LENGTH"
    DB_USER="${DB_NAME}_owner"
    ROLE_RO="${DB_NAME}_role_ro"
    ROLE_RW="${DB_NAME}_role_rw"
    ROLE_OWNER="${DB_NAME}_role_owner"
  }

  # The names are validated against NAME_PATTERN, so they can be put into the SQL directly
  mariadb_admin() {
    sudo mariadb --batch --skip-column-names "$@"
  }

  # query_exists <sql>: true if the query returns a row
  query_exists() {
    [[ -n "$(mariadb_admin -e "$1")" ]]
  }

  # apply_sql <outcome> <resource>: runs the SQL from stdin, or only reports it with --dry-run
  apply_sql() {
    local outcome=$1 resource=$2
    if [[ $DRY_RUN == true ]]; then
      log "[dry-run] $outcome: $resource (not executed)"
    else
      mariadb_admin
      log "$outcome: $resource"
    fi
  }

  # In MariaDB, database and schema are synonymous.
  ensure_database() {
    if query_exists "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$DB_NAME'"; then
      log "unchanged: database $DB_NAME"
    else
      apply_sql created "database $DB_NAME" <<<"CREATE DATABASE \`$DB_NAME\`;"
    fi
  }

  ensure_role() {
    if query_exists "SELECT 1 FROM mysql.user WHERE User = '$1' AND is_role = 'Y'"; then
      log "unchanged: role $1"
    else
      apply_sql created "role $1" <<<"CREATE ROLE '$1';"
    fi
  }

  # Grants can be repeated without effect, so they are applied on every run
  apply_role_privileges() {
    apply_sql applied "privileges of the roles on $DB_NAME" <<SQL
GRANT SELECT, SHOW VIEW ON \`$DB_NAME\`.* TO '$ROLE_RO';
GRANT SELECT, INSERT, UPDATE, DELETE ON \`$DB_NAME\`.* TO '$ROLE_RW';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$ROLE_OWNER';
SQL
  }

  # ro only reads: TRIGGER would let it drop the triggers of the application (also those of audit_enable.sh) and
  # create its own, LOCK TABLES would let it block every write. Roles from before kept both, a GRANT only adds.
  ensure_ro_only_reads() {
    if query_exists "SELECT 1 FROM mysql.db WHERE User = '$ROLE_RO' AND Host = '' AND Db = '$DB_NAME'
      AND (Trigger_priv = 'Y' OR Lock_tables_priv = 'Y')"; then
      apply_sql updated "TRIGGER and LOCK TABLES of $ROLE_RO on $DB_NAME revoked" \
        <<<"REVOKE TRIGGER, LOCK TABLES ON \`$DB_NAME\`.* FROM '$ROLE_RO';"
    else
      log "unchanged: $ROLE_RO has no TRIGGER and LOCK TABLES on $DB_NAME"
    fi
  }

  # The role assignment and the grant below can be repeated, so a failed run is finished by running the script again
  ensure_owner_user() {
    if query_exists "SELECT 1 FROM mysql.user WHERE User = '$DB_USER' AND Host = '$USER_HOST'"; then
      log "unchanged: user $DB_USER (password kept, user_password.sh sets a new one)"
    else
      local password
      password=$(generate_password)
      # Into Vault first: if that fails nothing was created, and a rerun after a later failure just generates a new one
      [[ $DRY_RUN == true ]] || vault_store_password "mariadb/$DB_USER" "$DB_USER" "$password"
      apply_sql created "user $DB_USER" <<<"CREATE USER '$DB_USER'@'$USER_HOST' IDENTIFIED BY '$password';"
    fi

    apply_sql applied "role $ROLE_OWNER of $DB_USER" <<SQL
GRANT '$ROLE_OWNER' TO '$DB_USER'@'$USER_HOST';
SET DEFAULT ROLE '$ROLE_OWNER' FOR '$DB_USER'@'$USER_HOST';
SQL
    apply_sql applied "privileges of $DB_USER on $DB_NAME (also directly, for its views and events)" \
      <<<"GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'$USER_HOST';"
  }

  # Checked before anything is created: a personal login of person_grant.sh (marked by its role
  # <username>_role_person) with the name <db>_owner would get the owner access of the database
  require_owner_name_not_taken_by_person() {
    if query_exists "SELECT 1 FROM mysql.user WHERE User = '${DB_USER}_role_person' AND is_role = 'Y'"; then
      die "$DB_USER is a personal login of person_grant.sh, it cannot become the owner login of $DB_NAME"
    fi
  }

  # The backup login (backup_user_create.sh) may read the new database, if the login exists. Repeatable
  ensure_backup_user_can_read() {
    if query_exists "SELECT 1 FROM mysql.user WHERE User = '$BACKUP_USER' AND Host = '$USER_HOST' AND is_role = 'N'"; then
      apply_sql applied "$BACKUP_PRIVILEGES on $DB_NAME for $BACKUP_USER" \
        <<<"GRANT $BACKUP_PRIVILEGES ON \`$DB_NAME\`.* TO '$BACKUP_USER'@'$USER_HOST';"
    else
      log "unchanged: no backup login $BACKUP_USER (backup_user_create.sh creates it)"
    fi
  }

  main() {
    parse_arguments "$@"
    require_commands sudo mariadb openssl
    require_vault_access
    require_owner_name_not_taken_by_person

    ensure_database
    ensure_role "$ROLE_RO"
    ensure_role "$ROLE_RW"
    ensure_role "$ROLE_OWNER"
    apply_role_privileges
    ensure_ro_only_reads
    ensure_owner_user
    ensure_login_unlocked "$DB_USER"
    ensure_backup_user_can_read
    log "Done: $DB_NAME"
  }

  main "$@"
)
