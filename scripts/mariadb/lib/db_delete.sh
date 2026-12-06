#!/usr/bin/env bash
# Ensures the MariaDB database <database_name> and everything db_create.sh made for it does not exist: the
# database, the logins that have one of its three roles, the roles (<db>_role_ro, _rw, _owner) and the grants other
# logins still have on it (the backup login).
#
# Idempotent: parts that are already gone are reported as unchanged, so an aborted run can be repeated.
# First the logins of the database are locked and the sessions of them and every session in the database are killed:
# DROP USER would leave them open with their privileges, and an open transaction would hold DROP DATABASE (it waits
# at most LOCK_WAIT_SECONDS, then the run fails and the next one tries again).
# The data is deleted for good; use --dry-run first. The password of every login is deleted from Vault
# (databases/mariadb/<login>) before the login is dropped, so a refused delete stops the script while the
# login still exists. It needs the current policy of kubernetes/infra/kubectl/kube-vault-config.yaml (databases-write).
#
# A login belongs to the database if it has one of its roles (not by its name, so the logins of a
# database called <db>_dev are not touched).
#
# Library of apply_declared.sh, which sources it and calls the function for what databases/mariadb.yaml
# declares; it is not run on its own (databases and logins are only made through GitOps). The function runs in a
# subshell, so its helpers and variables stay inside the call. It uses DRY_RUN of apply_declared.sh and the
# libraries apply_declared.sh sources (database-common.sh, mariadb-definer.sh, common.sh).
#
# Call: db_delete <database_name>

db_delete() (
  readonly PROTECTED_DATABASES=(mysql sys information_schema performance_schema)
  readonly LOCK_WAIT_SECONDS=5

  DB_NAME=""
  ROLE_RO=""
  ROLE_RW=""
  ROLE_OWNER=""

  parse_arguments() {
    local protected
    ARGUMENTS=("$@")
    ((${#ARGUMENTS[@]} == 1)) || die "wrong arguments, call: db_delete <database_name>"

    DB_NAME=${ARGUMENTS[0]}
    validate_name "database name" "$DB_NAME" "$MAX_NAME_LENGTH"
    for protected in "${PROTECTED_DATABASES[@]}"; do
      [[ $DB_NAME != "$protected" ]] || die "$DB_NAME is a system database and cannot be deleted"
    done
    ROLE_RO="${DB_NAME}_role_ro"
    ROLE_RW="${DB_NAME}_role_rw"
    ROLE_OWNER="${DB_NAME}_role_owner"
  }

  # The names are validated against NAME_PATTERN, so they can be put into the SQL directly
  mariadb_admin() {
    sudo mariadb --batch --skip-column-names "$@"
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

  ensure_database_absent() {
    if [[ -n "$(mariadb_admin -e "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$DB_NAME'")" ]]; then
      apply_sql dropped "database $DB_NAME" <<<"SET SESSION lock_wait_timeout = $LOCK_WAIT_SECONDS; DROP DATABASE \`$DB_NAME\`;"
    else
      log "unchanged: database $DB_NAME does not exist"
    fi
  }

  # logins_of_database <SQL expression over u.User and u.Host>: one line per login that has one of the roles
  logins_of_database() {
    mariadb_admin -e "
      SELECT DISTINCT $1
      FROM mysql.roles_mapping m
      JOIN mysql.user u ON u.User = m.User AND u.Host = m.Host
      WHERE m.Role IN ('$ROLE_RO', '$ROLE_RW', '$ROLE_OWNER') AND m.Admin_option = 'N'
        AND u.is_role = 'N' AND u.User NOT IN ('root', 'mysql', 'mariadb.sys')
      ORDER BY 1"
  }

  ensure_logins_locked() {
    local statements
    statements=$(logins_of_database "CONCAT('ALTER USER ', QUOTE(u.User), '@', QUOTE(u.Host), ' ACCOUNT LOCK;')")
    if [[ -z $statements ]]; then
      log "unchanged: no logins of $DB_NAME to lock"
    else
      apply_sql updated "$(wc -l <<<"$statements") logins of $DB_NAME can no longer log in" <<<"$statements"
    fi
  }

  # The sessions of the logins and every other session in the database (a person, a login of another database)
  ensure_sessions_ended() {
    kill_sessions "$(mariadb_admin -e "
      SELECT CONCAT('KILL CONNECTION ', p.ID, ';') FROM information_schema.PROCESSLIST p
      WHERE p.ID <> CONNECTION_ID() AND p.USER NOT IN ('system user', 'event_scheduler')
        AND (p.DB = '$DB_NAME' OR p.USER IN (
          SELECT m.User FROM mysql.roles_mapping m
          WHERE m.Role IN ('$ROLE_RO', '$ROLE_RW', '$ROLE_OWNER') AND m.Admin_option = 'N'
            AND m.User NOT IN ('root', 'mysql', 'mariadb.sys')))
      ORDER BY p.ID")" "sessions on $DB_NAME and of its logins"
  }

  # CREATE ROLE gives the creating account (root) the role WITH ADMIN OPTION, which is also a row in
  # roles_mapping: only plain assignments (Admin_option = 'N') make a login belong to the database, and the system
  # logins are never dropped. QUOTE() makes the statement safe for any user and host name found in the system table.
  # One line per login: the user name, a tab and the DROP USER statement (--batch separates the columns with tabs).
  ensure_logins_absent() {
    local statements login statement
    statements=$(mariadb_admin -e "
      SELECT DISTINCT u.User, CONCAT('DROP USER ', QUOTE(u.User), '@', QUOTE(u.Host), ';')
      FROM mysql.roles_mapping m
      JOIN mysql.user u ON u.User = m.User AND u.Host = m.Host
      WHERE m.Role IN ('$ROLE_RO', '$ROLE_RW', '$ROLE_OWNER') AND m.Admin_option = 'N'
        AND u.is_role = 'N' AND u.User NOT IN ('root', 'mysql', 'mariadb.sys')
      ORDER BY 1, 2")
    if [[ -z $statements ]]; then
      log "unchanged: no logins of $DB_NAME"
    else
      while IFS=$'\t' read -r login statement; do
        ensure_vault_entry_absent "mariadb/$login"
        apply_sql dropped "${statement%;}" <<<"$statement"
      done <<<"$statements"
    fi
  }

  ensure_role_absent() {
    if [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.user WHERE User = '$1' AND is_role = 'Y'")" ]]; then
      apply_sql dropped "role $1" <<<"DROP ROLE '$1';"
    else
      log "unchanged: role $1 does not exist"
    fi
  }

  # DROP DATABASE keeps the grants on it. Left are those of logins that stay, like the backup login of
  # backup_user_create.sh; a database created later with the same name would get them back. QUOTE() makes the statement
  # safe for any user and host name found in the system table.
  ensure_no_grants_left() {
    local statements
    statements=$(mariadb_admin -e "
      SELECT CONCAT('REVOKE ALL PRIVILEGES ON \`$DB_NAME\`.* FROM ', QUOTE(User), '@', QUOTE(Host), ';')
      FROM mysql.db WHERE Db = '$DB_NAME' ORDER BY User, Host")
    if [[ -z $statements ]]; then
      log "unchanged: no grants on $DB_NAME left"
    else
      apply_sql revoked "grants on $DB_NAME of $(wc -l <<<"$statements") logins" <<<"$statements"
    fi
  }

  main() {
    parse_arguments "$@"
    require_commands sudo mariadb
    require_vault_access

    ensure_logins_locked
    ensure_sessions_ended
    ensure_database_absent
    ensure_logins_absent
    ensure_role_absent "$ROLE_RO"
    ensure_role_absent "$ROLE_RW"
    ensure_role_absent "$ROLE_OWNER"
    ensure_no_grants_left
    log "Done: $DB_NAME"
  }

  main "$@"
)
