#!/usr/bin/env bash
# Ensures the MariaDB login <database_name>_<username> (host '%') does not exist.
#
# Refused while the login is the DEFINER of views, routines, triggers or events: they would stop working. Also
# refused for <db>_owner (it belongs to the database, db_delete.sh removes it with it) and for personal logins of
# person_grant.sh (person_revoke.sh removes them together with their person role).
#
# Idempotent: a missing login is reported as unchanged. Before the drop the login is locked and its open sessions are
# killed, DROP USER alone would leave them open with all their privileges.
# The password in Vault (databases/mariadb/<login>) is deleted first, whether the login still exists or not, so a
# repeated run also cleans up an old leftover. It needs the current policy of kubernetes/infra/kubectl/kube-vault-config.yaml (databases-write).
#
# Library of apply_declared.sh, which sources it and calls the function for what databases/mariadb.yaml
# declares; it is not run on its own (databases and logins are only made through GitOps). The function runs in a
# subshell, so its helpers and variables stay inside the call. It uses DRY_RUN of apply_declared.sh and the
# libraries apply_declared.sh sources (database-common.sh, mariadb-definer.sh, common.sh).
#
# Call: user_delete <database_name> <username>

user_delete() (
  LOGIN_NAME=""

  parse_arguments() {
    ARGUMENTS=("$@")
    ((${#ARGUMENTS[@]} == 2)) || die "wrong arguments, call: user_delete <database_name> <username>"
    validate_name "database name" "${ARGUMENTS[0]}" "$MAX_NAME_LENGTH"
    validate_name "username" "${ARGUMENTS[1]}" "$MAX_NAME_LENGTH"
    LOGIN_NAME="${ARGUMENTS[0]}_${ARGUMENTS[1]}"
  }

  # The name is validated against NAME_PATTERN, so it can be put into the SQL directly
  mariadb_admin() {
    sudo mariadb --batch --skip-column-names "$@"
  }

  login_exists() {
    [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.user WHERE User = '$LOGIN_NAME' AND Host = '$USER_HOST' AND is_role = 'N'")" ]]
  }

  # Checked before the Vault entry goes, so a refused run changes nothing
  require_login_deletable() {
    if login_exists; then
      if [[ $LOGIN_NAME == *_owner ]] && [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.roles_mapping
        WHERE User = '$LOGIN_NAME' AND Host = '$USER_HOST' AND Role = '${LOGIN_NAME%_owner}_role_owner'")" ]]; then
        die "$LOGIN_NAME belongs to the database ${LOGIN_NAME%_owner} and is removed with it (db_delete.sh)"
      fi
      if [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.user WHERE User = '${LOGIN_NAME}_role_person' AND is_role = 'Y'")" ]]; then
        die "$LOGIN_NAME is a personal login of person_grant.sh, person_revoke.sh removes it"
      fi
      require_no_definer_objects "$LOGIN_NAME" "$USER_HOST" "dropping the login"
    fi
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

  ensure_login_absent() {
    if login_exists; then
      end_login_sessions "$LOGIN_NAME"
      apply_sql dropped "login $LOGIN_NAME" <<<"DROP USER '$LOGIN_NAME'@'$USER_HOST';"
    else
      log "unchanged: login $LOGIN_NAME@$USER_HOST does not exist"
    fi
  }

  main() {
    parse_arguments "$@"
    require_commands sudo mariadb
    require_vault_access
    require_login_deletable

    ensure_vault_entry_absent "mariadb/$LOGIN_NAME"
    ensure_login_absent
  }

  main "$@"
)
