#!/usr/bin/env bash
# Ensures the MariaDB state that is declared in databases/mariadb.yaml (the databases, their application logins and
# the personal logins with their access). The work is done by the functions of lib/ (sourced, they are not run on
# their own: databases and logins are only made through this file), so the file only says what should exist.
#
# Idempotent: every part is reported as created, updated or unchanged, an aborted run can be started again.
#   databases and their login <db>_owner     db_create
#   application logins <db>_<name>           user_create
#   personal logins and their access         person_grant
#   access that is no longer declared        person_revoke (only if the file has the key "people": a personal
#                                            login that is not listed is dropped, a database that is not listed for
#                                            it is taken away)
#   removed databases and logins             db_delete, user_delete (only what the key "removed:" lists, see below)
# A database or an application login that is not declared is only reported. --prune also deletes the undeclared
# databases (db_delete), after you typed the name of each one at the terminal.
#
# The key "removed:" is the only way to delete without a terminal: what it lists is deleted for good (the databases
# with all their data, the logins with their password in Vault), what it does not list is never deleted. The merge
# of the file is the confirmation. A name that is both declared and removed stops the run before anything is changed.
#   removed:
#     databases: [shop]
#     logins:
#       shop: [app]           # <database>: [<name>], the login <database>_<name>
#
# Usage: apply_declared.sh [--dry-run] [--prune] [--file <path>] [--pull] [--metrics-file <path>]
#        --dry-run       only report what would be changed
#        --prune         delete the databases that are not declared (asks for each one, needs a terminal)
#        --file          the declared state, default databases/mariadb.yaml of this repository
#        --pull          git pull --ff-only in this repository first (the mariadb-apply timer), then the run
#                        starts again with the pulled version of this script and lib/
#        --metrics-file  leave the result of the run for the textfile collector of the node_exporter
#                        (gitops_databases_* metrics with dbms="mariadb", see docs/databases.md). Not written by a --dry-run
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/declared-apply.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/declared-apply.sh"
# shellcheck source=../lib/mariadb-definer.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/mariadb-definer.sh"
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/db_create.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/db_create.sh"
# shellcheck source=lib/db_delete.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/db_delete.sh"
# shellcheck source=lib/user_create.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/user_create.sh"
# shellcheck source=lib/user_delete.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/user_delete.sh"
# shellcheck source=lib/person_grant.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/person_grant.sh"
# shellcheck source=lib/person_revoke.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/person_revoke.sh"

readonly ACCESS_ROLE_PATTERN='^(.+)_role_(ro|rw|owner)$'
readonly LOGIN_ROLE_PATTERN='^(.+)_role_(ro|rw|owner)$'
# The role that marks a personal login of person_grant and holds its access (<username>_role_person)
readonly PERSON_ROLE_SUFFIX="_role_person"
readonly SYSTEM_DATABASE_PATTERN='^(mysql|sys|information_schema|performance_schema)$'
readonly SYSTEM_DATABASES="'information_schema', 'mysql', 'performance_schema', 'sys'"
readonly OWNER_LOGIN_NAME="owner"
# One line per declared item: kind, then up to three fields, "-" for an empty one
# shellcheck disable=SC2016 # a jq program, the \( ) are jq string interpolation and must not expand in bash
readonly RECORDS_FILTER='
  ((.databases // {}) | to_entries[] | "database\t\(.key)\t-\t-"),
  ((.databases // {}) | to_entries[] | .key as $database | ((.value // {}).logins // {}) | to_entries[]
    | "login\t\($database)\t\(.key)\t\(.value)"),
  ((.people // {}) | to_entries[] | .key as $person | (.value // {}) as $access
    | if ($access | length) == 0 then "person\t\($person)\t-\t-"
      else ($access | to_entries[] | "person\t\($person)\t\(.key)\t\(.value)") end),
  ((.removed.logins // {}) | to_entries[] | .key as $database | (.value // [])[]
    | "removed-login\t\($database)\t\(.)\t-"),
  ((.removed.databases // [])[] | "removed-database\t\(.)\t-\t-")
'

readonly DBMS="mariadb"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly REPOSITORY_DIR="$SCRIPT_DIR/../.."

DECLARED_FILE="$REPOSITORY_DIR/databases/mariadb.yaml"
HAS_PEOPLE_SECTION=false
DECLARED_DATABASES=()
DECLARED_LOGINS=()
DECLARED_PEOPLE=()
REMOVED_DATABASES=()
REMOVED_LOGINS=()
declare -A DECLARED_DATABASE_SET=()
declare -A DECLARED_LOGIN_ROLE=()
declare -A DECLARED_PERSON_SET=()
declare -A DECLARED_PERSON_ACCESS=()
# The user and role names the file leads to, with what each one is; the logins that exist without the file are
# taken from the start
declare -A CLAIMED_NAMES=([root]="the superuser root" [mysql]="the system login mysql"
  [backup]="the backup login of backup_user_create.sh" [prometheus]="the login of the mysqld_exporter")

usage() {
  log "Usage: $0 [--dry-run] [--prune] [--file <path>] [--pull] [--metrics-file <path>]"
  exit "$EXIT_USAGE"
}

# The names are validated against NAME_PATTERN, so they can be put into the SQL directly
mariadb_admin() {
  sudo mariadb --batch --skip-column-names "$@"
}

# query_lines <sql>: one line per row, the columns separated by a tab
query_lines() {
  mariadb_admin -e "$1"
}

database_exists() {
  [[ -n "$(query_lines "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$1'")" ]]
}

# claim_name <user or role name> <what it is>: every login and role the file leads to (the roles and the owner login
# of each database, the application logins, the people with their person role and the removed logins) needs a name of
# its own. Two databases can lead to the same one (the login b_c of a and the login c of a_b are both a_b_c), and the
# scripts would give that one login the roles of both, with only one of them as its default role
claim_name() {
  [[ -z ${CLAIMED_NAMES[$1]+claimed} ]] ||
    die "the name $1 would be $2 and ${CLAIMED_NAMES[$1]}, keep only one of them or choose other names"
  CLAIMED_NAMES["$1"]=$2
}

register_database() {
  validate_name "database name" "$1" "$MAX_NAME_LENGTH"
  [[ ! $1 =~ $SYSTEM_DATABASE_PATTERN ]] || die "$1 is a system database of MariaDB, it cannot be declared"
  claim_name "${1}_role_ro" "the role ro of the database $1"
  claim_name "${1}_role_rw" "the role rw of the database $1"
  claim_name "${1}_role_owner" "the role owner of the database $1"
  claim_name "${1}_owner" "the owner login of the database $1"
  DECLARED_DATABASES+=("$1")
  DECLARED_DATABASE_SET["$1"]=1
}

require_declared_database() {
  [[ -n ${DECLARED_DATABASE_SET[$2]+declared} ]] || die "$1 refers to the database $2, which is not declared under 'databases:'"
}

# require_login_name_length <full login name>
require_login_name_length() {
  ((${#1} <= MAX_USER_NAME_LENGTH)) ||
    die "the login name $1 has ${#1} characters, MariaDB allows $MAX_USER_NAME_LENGTH: shorten the database or login name"
}

# register_login <database> <name> <role>
register_login() {
  validate_name "login name" "$2" "$MAX_NAME_LENGTH"
  require_login_name_length "${1}_$2"
  require_free_login_name "${1}_$2"
  require_declared_database "the login $2" "$1"
  claim_name "${1}_$2" "the login $2 of the database $1"
  case $3 in
  ro | rw) ;;
  *) die "invalid role '$3' of the login $2 in $1, use ro or rw (owner access is the login ${1}_owner)" ;;
  esac
  DECLARED_LOGINS+=("$1 $2 $3")
  DECLARED_LOGIN_ROLE["$1_$2"]=$3
}

# register_person <person> <database or -> <role or ->
register_person() {
  validate_name "person name" "$1" "$MAX_NAME_LENGTH"
  require_free_login_name "$1"
  # One record per database of the person, the names are claimed once
  if [[ -z ${DECLARED_PERSON_SET[$1]+declared} ]]; then
    claim_name "$1" "the person $1"
    claim_name "$1$PERSON_ROLE_SUFFIX" "the person role of $1"
  fi
  DECLARED_PERSON_SET["$1"]=1
  DECLARED_PEOPLE+=("$1 $2 $3")
  if [[ $2 != - ]]; then
    require_declared_database "the person $1" "$2"
    case $3 in
    ro | rw) ;;
    *) die "invalid role '$3' of the person $1 in $2, use ro or rw (owner access is the login ${2}_owner)" ;;
    esac
    DECLARED_PERSON_ACCESS["$1:$2"]=$3
  fi
}

# register_removed_database <database>: a database cannot be declared and removed at the same time
register_removed_database() {
  validate_name "removed database name" "$1" "$MAX_NAME_LENGTH"
  [[ ! $1 =~ $SYSTEM_DATABASE_PATTERN ]] || die "$1 is a system database of MariaDB, it cannot be removed"
  [[ -z ${DECLARED_DATABASE_SET[$1]+declared} ]] ||
    die "the database $1 is declared under 'databases:' and listed under 'removed:', keep only one of them"
  REMOVED_DATABASES+=("$1")
}

# register_removed_login <database> <name>: the owner login belongs to the database, db_delete removes it with it
register_removed_login() {
  validate_name "database name of a removed login" "$1" "$MAX_NAME_LENGTH"
  validate_name "removed login name" "$2" "$MAX_NAME_LENGTH"
  [[ $2 != "$OWNER_LOGIN_NAME" ]] ||
    die "the login ${1}_$OWNER_LOGIN_NAME belongs to the database $1 and is removed with it (removed: databases)"
  [[ -z ${DECLARED_LOGIN_ROLE[${1}_$2]+declared} ]] ||
    die "the login ${1}_$2 is declared under 'logins:' and listed under 'removed:', keep only one of them"
  claim_name "${1}_$2" "the removed login $2 of the database $1"
  REMOVED_LOGINS+=("$1 $2")
}

load_declared_state() {
  local json records kind first second third
  [[ -f $DECLARED_FILE ]] || die "the declared state $DECLARED_FILE does not exist"
  json=$(yq -c . "$DECLARED_FILE") || die "cannot read $DECLARED_FILE (yq has to be the apt package yq, a wrapper of jq)"
  # Empty is allowed: then the run only reports what exists
  jq -e 'has("databases") and (.databases == null or (.databases | type == "object"))' <<<"$json" >/dev/null ||
    die "$DECLARED_FILE has to have the key 'databases:' with a map of databases ({} for none)"
  jq -e '(.databases // {}) | to_entries | all((.value // {}) | type == "object" and ((keys - ["logins"]) | length == 0)
    and ((.logins // {}) | type == "object"))' <<<"$json" >/dev/null ||
    die "a database in $DECLARED_FILE has only 'logins:' (a map <name>: ro|rw); MariaDB has no ownerPrivileges or schemas"
  jq -e '(has("people") | not) or (.people | type == "object")' <<<"$json" >/dev/null ||
    die "'people:' in $DECLARED_FILE has to be a map of people (leave the key out to keep personal logins untouched)"
  if jq -e 'has("people")' <<<"$json" >/dev/null; then
    HAS_PEOPLE_SECTION=true
  fi
  jq -e '(.removed // {}) | type == "object" and ((.databases // []) | type == "array") and ((.logins // {}) | type == "object")
    and ((.logins // {}) | to_entries | all(.value == null or (.value | type == "array")))' <<<"$json" >/dev/null ||
    die "'removed:' in $DECLARED_FILE needs 'databases:' as a list and 'logins:' as a map of <database>: [<name>, ...]"

  records=$(jq -r "$RECORDS_FILTER" <<<"$json")
  while IFS=$'\t' read -r kind first second third; do
    case $kind in
    database) register_database "$first" ;;
    login) register_login "$first" "$second" "$third" ;;
    person) register_person "$first" "$second" "$third" ;;
    removed-login) register_removed_login "$first" "$second" ;;
    removed-database) register_removed_database "$first" ;;
    esac
  done <<<"$records"
}

# In a dry run a database that does not exist yet cannot be inspected, so what depends on it is only announced
database_ready() {
  local is_ready=true
  if [[ $DRY_RUN == true ]] && ! database_exists "$1"; then
    log "[dry-run] skipped: $2 (database $1 would be created first)"
    is_ready=false
  fi
  [[ $is_ready == true ]]
}

ensure_databases() {
  local database
  for database in "${DECLARED_DATABASES[@]}"; do
    run_step db_create "$database"
    log ""
  done
}

ensure_logins() {
  local entry database name role
  for entry in "${DECLARED_LOGINS[@]}"; do
    read -r database name role <<<"$entry"
    if database_ready "$database" "login ${database}_$name"; then
      run_step user_create "$database" "$name" "$role"
    fi
    log ""
  done
}

ensure_people() {
  local entry person database role
  for entry in "${DECLARED_PEOPLE[@]}"; do
    read -r person database role <<<"$entry"
    if [[ $database == - ]]; then
      run_step person_grant "$person"
    elif database_ready "$database" "access of $person to $database"; then
      run_step person_grant "$person" "$database" "$role"
    fi
  done
}

# The logins go first, while their database still exists. The functions are idempotent, so a login or database that
# is already gone is only reported as unchanged.
ensure_removed_logins() {
  local entry database name
  for entry in "${REMOVED_LOGINS[@]}"; do
    read -r database name <<<"$entry"
    run_step user_delete "$database" "$name"
  done
}

ensure_removed_databases() {
  local database
  for database in "${REMOVED_DATABASES[@]}"; do
    run_step db_delete "$database"
  done
}

# revoke_access_if_undeclared <person> <role its person role has>
revoke_access_if_undeclared() {
  local database access_key
  if [[ $2 =~ $ACCESS_ROLE_PATTERN ]]; then
    database=${BASH_REMATCH[1]}
    access_key="$1:$database"
    if [[ -n ${DECLARED_PERSON_SET[$1]+declared} && -z ${DECLARED_PERSON_ACCESS[$access_key]+declared} ]]; then
      run_step person_revoke "$1" "$database"
    fi
  fi
}

# A person is known by its person role, also when the login is already gone (person_revoke then drops the role)
revoke_undeclared_access() {
  local people accesses person role
  people=$(query_lines "SELECT LEFT(User, LENGTH(User) - LENGTH('$PERSON_ROLE_SUFFIX')) FROM mysql.user
    WHERE is_role = 'Y' AND RIGHT(User, LENGTH('$PERSON_ROLE_SUFFIX')) = '$PERSON_ROLE_SUFFIX' ORDER BY 1")
  while read -r person; do
    if [[ -n $person && -z ${DECLARED_PERSON_SET[$person]+declared} ]]; then
      run_step person_revoke "$person"
    fi
  done <<<"$people"

  accesses=$(query_lines "SELECT LEFT(m.User, LENGTH(m.User) - LENGTH('$PERSON_ROLE_SUFFIX')), m.Role FROM mysql.roles_mapping m
    JOIN mysql.user r ON r.User = m.User AND r.Host = m.Host AND r.is_role = 'Y'
    WHERE RIGHT(m.User, LENGTH('$PERSON_ROLE_SUFFIX')) = '$PERSON_ROLE_SUFFIX' ORDER BY 1, 2")
  while IFS=$'\t' read -r person role; do
    if [[ -n $person ]]; then
      revoke_access_if_undeclared "$person" "$role"
    fi
  done <<<"$accesses"
}

# report_login_if_undeclared <login> <role the login has>: the owner login of a database belongs to it
report_login_if_undeclared() {
  local database role_type
  if [[ $2 =~ $LOGIN_ROLE_PATTERN ]]; then
    database=${BASH_REMATCH[1]}
    role_type=${BASH_REMATCH[2]}
    if [[ -n ${DECLARED_DATABASE_SET[$database]+declared} && $1 != "${database}_owner" && -z ${DECLARED_LOGIN_ROLE[$1]+declared} ]]; then
      log "undeclared: login $1 (role $role_type of $database) is not touched (declare it, or list it under removed: logins:)"
    fi
  fi
}

# The logins with a role of a database, without the people (their roles are held by the person role)
report_undeclared_logins() {
  local logins login role
  logins=$(query_lines "SELECT DISTINCT u.User, m.Role FROM mysql.roles_mapping m
    JOIN mysql.user u ON u.User = m.User AND u.Host = m.Host
    WHERE u.is_role = 'N' AND m.Admin_option = 'N' AND m.Role REGEXP '_role_(ro|rw|owner)\$' ORDER BY 1, 2")
  while IFS=$'\t' read -r login role; do
    if [[ -n $login ]]; then
      report_login_if_undeclared "$login" "$role"
    fi
  done <<<"$logins"
}

handle_undeclared_database() {
  if [[ $PRUNE == true ]]; then
    confirm_deletion "$1"
    run_step db_delete "$1"
  else
    log "undeclared: database $1 is not touched (declare it, or --prune deletes it after a confirmation)"
  fi
}

report_undeclared_databases() {
  local databases database
  databases=$(query_lines "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME NOT IN ($SYSTEM_DATABASES) ORDER BY 1")
  while read -r database; do
    if [[ -n $database && -z ${DECLARED_DATABASE_SET[$database]+declared} ]]; then
      handle_undeclared_database "$database"
    fi
  done <<<"$databases"
}

main() {
  start_apply "$@"
  require_commands sudo mariadb yq jq
  if [[ $PULL == true ]]; then
    pull_and_start_again
  fi
  load_declared_state

  ensure_databases
  ensure_logins
  ensure_people
  if [[ $HAS_PEOPLE_SECTION == true ]]; then
    revoke_undeclared_access
  fi
  ensure_removed_logins
  ensure_removed_databases
  report_undeclared_logins
  report_undeclared_databases
}

main "$@"
