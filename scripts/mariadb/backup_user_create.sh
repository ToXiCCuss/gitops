#!/usr/bin/env bash
# Ensures the login restic-backup uses for the logical backups.
#
# The user may read everything a dump needs and write nothing: SELECT, SHOW VIEW, TRIGGER, EVENT and LOCK TABLES
# on every database except the system databases, and SELECT on mysql.proc for the routines. MariaDB cannot take a
# database out of a grant on *.*, so the grants are per database: this script gives them on the existing ones,
# db_create.sh on new ones, db_delete.sh takes them away. The system database mysql stays closed, so the login
# cannot read the password hashes of the other logins. A grant on *.* from before is revoked.
# Do not give it to the application users of user_create.sh, they would be able to read
# every database.
#
# The login is allowed from any host ('%'). Who can reach the database port is decided by the
# firewall (the rule for port 3306 only lets the Docker networks in, like the one for PostgreSQL),
# so do not open that port further.
#
# Idempotent: an existing user keeps its password and only gets the grants it is missing. The password of a
# new user goes to Vault (databases/mariadb/<username>) and is never printed; "reset" sets a new one.
# Vault is written first, so an unreachable Vault stops the script before anything is changed.
#
# --grants-only gives the existing login the privileges on the databases created since the last run and changes
# nothing else: no login is created, no password set, Vault is not needed. The timer of the Ansible role
# mariadb_backup_grants runs it daily before the backup, so a database made without db_create.sh is in the next dump.
#
# Usage: backup_user_create.sh [--dry-run] [username] [reset]     (default username: backup)
#        backup_user_create.sh [--dry-run] --grants-only [username]
#        --dry-run      only report what would be changed
#        --grants-only  only the privileges of the existing login
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"

readonly DEFAULT_USER_NAME="backup"
# the 80 characters of a MariaDB user name
readonly MAX_NAME_LENGTH=80
readonly USER_HOST="%"
# db_create.sh grants the same privileges on a new database
readonly BACKUP_PRIVILEGES="SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES"
readonly SYSTEM_DATABASES="'information_schema', 'mysql', 'performance_schema', 'sys'"

RESET=false
GRANTS_ONLY=false
USER_NAME="$DEFAULT_USER_NAME"

usage() {
  log "Usage: $0 [--dry-run] [username] [reset] | [--dry-run] --grants-only [username]"
  exit "$EXIT_USAGE"
}

parse_arguments() {
  local argument remaining=()
  for argument in "$@"; do
    if [[ $argument == --grants-only ]]; then
      GRANTS_ONLY=true
    else
      remaining+=("$argument")
    fi
  done
  parse_options "${remaining[@]}"
  ((${#POSITIONAL[@]} <= 2)) || usage

  USER_NAME=${POSITIONAL[0]:-$DEFAULT_USER_NAME}
  if ((${#POSITIONAL[@]} == 2)); then
    [[ ${POSITIONAL[1]} == reset && $GRANTS_ONLY == false ]] || usage
    RESET=true
  fi
  validate_name "username" "$USER_NAME" "$MAX_NAME_LENGTH"
}

# The name is validated against NAME_PATTERN, so it can be put into the SQL directly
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

user_exists() {
  [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.user WHERE User = '$USER_NAME' AND Host = '$USER_HOST'")" ]]
}

# apply_new_password <CREATE|ALTER> <outcome>: Vault first, then the user gets the same password
apply_new_password() {
  local statement=$1 outcome=$2 password
  password=$(generate_password)
  if [[ $DRY_RUN == true ]]; then
    log "[dry-run] $outcome: backup user $USER_NAME (not executed)"
  else
    vault_store_password "mariadb/$USER_NAME" "$USER_NAME" "$password"
    mariadb_admin <<<"$statement USER '$USER_NAME'@'$USER_HOST' IDENTIFIED BY '$password';"
    log "$outcome: backup user $USER_NAME"
  fi
}

ensure_backup_user() {
  if ! user_exists; then
    apply_new_password CREATE created
  elif [[ $RESET == true ]]; then
    apply_new_password ALTER updated
  else
    log "unchanged: backup user $USER_NAME (password kept, 'reset' sets a new one)"
  fi
}

# The grant on *.* of earlier versions also opened the database mysql (the password hashes)
ensure_no_global_privileges() {
  if [[ -n "$(mariadb_admin -e "SELECT 1 FROM mysql.user WHERE User = '$USER_NAME' AND Host = '$USER_HOST'
    AND 'Y' IN (Select_priv, Show_view_priv, Trigger_priv, Event_priv, Lock_tables_priv)")" ]]; then
    apply_sql updated "$BACKUP_PRIVILEGES on *.* of $USER_NAME revoked" \
      <<<"REVOKE $BACKUP_PRIVILEGES ON *.* FROM '$USER_NAME'@'$USER_HOST';"
  else
    log "unchanged: $USER_NAME has no privileges on *.*"
  fi
}

# Grants can be repeated without effect, so they are applied on every run
apply_backup_privileges() {
  local statements
  statements=$(mariadb_admin -e "
    SELECT CONCAT('GRANT $BACKUP_PRIVILEGES ON \`', SCHEMA_NAME, '\`.* TO ''$USER_NAME''@''$USER_HOST'';')
    FROM information_schema.SCHEMATA WHERE SCHEMA_NAME NOT IN ($SYSTEM_DATABASES) ORDER BY SCHEMA_NAME")
  statements+=$'\n'"GRANT SELECT ON mysql.proc TO '$USER_NAME'@'$USER_HOST';"
  apply_sql applied "$BACKUP_PRIVILEGES on every database and SELECT on mysql.proc for $USER_NAME" <<<"$statements"
}

main() {
  handle_help_request "$@"
  parse_arguments "$@"
  if [[ $GRANTS_ONLY == true ]]; then
    require_commands sudo mariadb
    user_exists || die "the backup login $USER_NAME does not exist, create it with $0 (without --grants-only)"
    ensure_no_global_privileges
    apply_backup_privileges
    return
  fi

  require_commands sudo mariadb openssl
  require_vault_access

  ensure_backup_user
  ensure_no_global_privileges
  apply_backup_privileges
  log "Put the password into the Vault secret docker/restic-backup as MARIADB_PASSWORD, see docs/backup-services.md (restic-backup)."
}

main "$@"
