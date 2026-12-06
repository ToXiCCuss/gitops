#!/usr/bin/env bash
# Ensures the MariaDB login (host '%') does not exist.
#
# Refused while the login is the DEFINER of views, routines, triggers or events: they would stop working. Also
# refused for <db>_owner (it belongs to the database, db_delete.sh removes it with it) and for personal logins of
# person_grant.sh (person_revoke.sh removes them together with their person role).
#
# Idempotent: a missing login is reported as unchanged. Open connections of the login stay until they end.
# The password in Vault (databases/mariadb/<login>) is deleted first, whether the login still exists or not, so a
# repeated run also cleans up an old leftover. It needs the current policy of kubernetes/infra/kubectl/kube-vault-config.yaml (databases-write).
#
# Usage: user_delete.sh [--dry-run] <login>
#        user_delete.sh [--dry-run] <database_name> <username>     (login = <database_name>_<username>)
#        --dry-run  only report what would be changed
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/mariadb-definer.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/mariadb-definer.sh"

# the 80 characters of a MariaDB user name
readonly MAX_NAME_LENGTH=80
readonly USER_HOST="%"
readonly PROTECTED_LOGINS=(root mysql)
# The login of restic-backup: without it the nightly dumps fail, backup_user_create.sh manages it
readonly BACKUP_USER="backup"

LOGIN_NAME=""

usage() {
  log "Usage: $0 [--dry-run] <login> | <database_name> <username>"
  exit "$EXIT_USAGE"
}

parse_arguments() {
  local protected
  parse_options "$@"
  case ${#POSITIONAL[@]} in
  1) LOGIN_NAME=${POSITIONAL[0]} ;;
  2) LOGIN_NAME="${POSITIONAL[0]}_${POSITIONAL[1]}" ;;
  *) usage ;;
  esac
  validate_name "login name" "$LOGIN_NAME" "$MAX_NAME_LENGTH"
  for protected in "${PROTECTED_LOGINS[@]}"; do
    [[ $LOGIN_NAME != "$protected" ]] || die "$LOGIN_NAME is a system login and cannot be deleted"
  done
  [[ $LOGIN_NAME != "$BACKUP_USER" ]] ||
    die "$LOGIN_NAME is the backup login of restic-backup (backup_user_create.sh), the nightly dumps need it"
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

ensure_login_absent() {
  if login_exists; then
    if [[ $DRY_RUN == true ]]; then
      log "[dry-run] dropped: login $LOGIN_NAME (not executed)"
    else
      mariadb_admin <<<"DROP USER '$LOGIN_NAME'@'$USER_HOST';"
      log "dropped: login $LOGIN_NAME"
    fi
  else
    log "unchanged: login $LOGIN_NAME@$USER_HOST does not exist"
  fi
}

main() {
  handle_help_request "$@"
  parse_arguments "$@"
  require_commands sudo mariadb
  require_vault_access
  require_login_deletable

  ensure_vault_entry_absent "mariadb/$LOGIN_NAME"
  ensure_login_absent
}

main "$@"
