#!/usr/bin/env bash
# Prints the current MariaDB state in the format of databases/mariadb.yaml (apply_declared.sh reads it), so the first
# file comes from the real state and not from memory. Read only.
#
# A database without the roles of db_create gets a comment: applying it would change its privileges, so check it
# before it stays in the file. A login that does not follow the name <db>_<name> gets a comment too and is not listed.
# People are the logins with a person role (<username>_role_person) of person_grant.
#
# Usage: export_declared.sh > databases/mariadb.yaml
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"

readonly PERSON_ROLE_SUFFIX="_role_person"
readonly LOGIN_ROLE_PATTERN='^(.+)_role_(ro|rw|owner)$'
readonly SYSTEM_DATABASES="'information_schema', 'mysql', 'performance_schema', 'sys'"

declare -A OWNER_ROLE_EXISTS=()
declare -A DATABASE_LOGINS=()
declare -A DATABASE_NOTES=()
declare -A PERSON_ACCESS=()
PERSONS=()

usage() {
  log "Usage: $0"
  exit "$EXIT_USAGE"
}

mariadb_admin() {
  sudo mariadb --batch --skip-column-names "$@"
}

# query_lines <sql>: one line per row, the columns separated by a tab
query_lines() {
  mariadb_admin -e "$1"
}

# add_login_role <login> <role>: sorts one role of an application login into the logins of its database
add_login_role() {
  local database role_type
  if [[ $2 =~ $LOGIN_ROLE_PATTERN ]]; then
    database=${BASH_REMATCH[1]}
    role_type=${BASH_REMATCH[2]}
    if [[ $1 == "${database}_owner" ]]; then
      :
    elif [[ $1 == "${database}_"* ]]; then
      DATABASE_LOGINS["$database"]+="${1#"${database}_"} $role_type"$'\n'
    else
      DATABASE_NOTES["$database"]+="# the login $1 (role $role_type) is not named ${database}_<name> and is not listed"$'\n'
    fi
  fi
}

# add_person_role <person> <role of its person role>
add_person_role() {
  if [[ $2 =~ $LOGIN_ROLE_PATTERN ]]; then
    PERSON_ACCESS["$1"]+="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"$'\n'
  fi
}

collect_state() {
  local owner_roles logins people accesses login role person
  owner_roles=$(query_lines "SELECT User FROM mysql.user WHERE is_role = 'Y' AND User REGEXP '_role_owner\$'")
  while read -r role; do
    if [[ -n $role ]]; then
      OWNER_ROLE_EXISTS["${role%_role_owner}"]=1
    fi
  done <<<"$owner_roles"

  # The logins with a role of a database (plain assignments, not the admin option of the account that created the
  # role), without the people
  logins=$(query_lines "SELECT DISTINCT u.User, m.Role FROM mysql.roles_mapping m
    JOIN mysql.user u ON u.User = m.User AND u.Host = m.Host
    WHERE u.is_role = 'N' AND m.Admin_option = 'N' AND m.Role REGEXP '_role_(ro|rw|owner)\$'
      AND CONCAT(u.User, '$PERSON_ROLE_SUFFIX') NOT IN (SELECT User FROM mysql.user WHERE is_role = 'Y')
    ORDER BY 1, 2")
  while IFS=$'\t' read -r login role; do
    if [[ -n $login ]]; then
      add_login_role "$login" "$role"
    fi
  done <<<"$logins"

  people=$(query_lines "SELECT LEFT(User, LENGTH(User) - LENGTH('$PERSON_ROLE_SUFFIX')) FROM mysql.user
    WHERE is_role = 'Y' AND RIGHT(User, LENGTH('$PERSON_ROLE_SUFFIX')) = '$PERSON_ROLE_SUFFIX' ORDER BY 1")
  while read -r person; do
    if [[ -n $person ]]; then
      PERSONS+=("$person")
    fi
  done <<<"$people"

  accesses=$(query_lines "SELECT LEFT(m.User, LENGTH(m.User) - LENGTH('$PERSON_ROLE_SUFFIX')), m.Role FROM mysql.roles_mapping m
    JOIN mysql.user r ON r.User = m.User AND r.Host = m.Host AND r.is_role = 'Y'
    WHERE RIGHT(m.User, LENGTH('$PERSON_ROLE_SUFFIX')) = '$PERSON_ROLE_SUFFIX' ORDER BY 1, 2")
  while IFS=$'\t' read -r person role; do
    if [[ -n $person ]]; then
      add_person_role "$person" "$role"
    fi
  done <<<"$accesses"
}

print_database() {
  local entry
  if [[ -z ${OWNER_ROLE_EXISTS[$1]+created} ]]; then
    echo "  # $1 was not created by db_create: applying it changes its privileges, check it first"
  fi
  if [[ -n ${DATABASE_NOTES[$1]+noted} ]]; then
    while read -r entry; do
      [[ -z $entry ]] || echo "  $entry"
    done <<<"${DATABASE_NOTES[$1]}"
  fi
  if [[ -z ${DATABASE_LOGINS[$1]+listed} ]]; then
    echo "  $1: {}"
  else
    echo "  $1:"
    echo "    logins:"
    while read -r entry; do
      [[ -z $entry ]] || echo "      ${entry% *}: ${entry#* }"
    done <<<"${DATABASE_LOGINS[$1]}"
  fi
}

print_person() {
  local entry
  if [[ -z ${PERSON_ACCESS[$1]+granted} ]]; then
    echo "  $1: {}"
  else
    echo "  $1:"
    while read -r entry; do
      [[ -z $entry ]] || echo "    ${entry% *}: ${entry#* }"
    done <<<"${PERSON_ACCESS[$1]}"
  fi
}

print_state() {
  local databases database person
  databases=$(query_lines "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME NOT IN ($SYSTEM_DATABASES) ORDER BY 1")
  echo "# Declared state of the MariaDB on docker01, applied by scripts/mariadb/apply_declared.sh."
  if [[ -z $databases ]]; then
    echo "databases: {}"
  else
    echo "databases:"
    while read -r database; do
      [[ -z $database ]] || print_database "$database"
    done <<<"$databases"
  fi

  if ((${#PERSONS[@]} == 0)); then
    echo "people: {}"
  else
    echo "people:"
    for person in "${PERSONS[@]}"; do
      print_person "$person"
    done
  fi
}

main() {
  handle_help_request "$@"
  (($# == 0)) || usage
  require_commands sudo mariadb

  collect_state
  print_state
}

main "$@"
