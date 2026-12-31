#!/usr/bin/env bash
# Ensures the PostgreSQL state that is declared in databases/postgresql.yaml (the databases, their application
# logins and the personal logins with their access). The work is done by the functions of lib/ (sourced, they are
# not run on their own: databases and logins are only made through this file), so the file only says what should
# exist; nothing depends on any tool besides the host itself.
#
# Idempotent: every part is reported as created, updated or unchanged, an aborted run can be started again.
#   databases and their login <db>_owner     db_create
#   CREATE/TEMPORARY of <db>_role_owner      ownerPrivileges of a database (an app that makes its own schemas, e.g.
#                                            Backstage; granted and, when no longer declared, revoked). With create
#                                            the new schemas of <db>_role_owner get USAGE for the ro and rw roles.
#   schemas of a database                    schema_create (schemas: [<name>]; owned by <db>_role_owner, the three
#                                            roles get their privileges on it. A schema that is no longer listed is
#                                            kept with its data, there is no delete)
#   application logins <db>_<name>           user_create
#   personal logins and their access         person_grant
#   access that is no longer declared        person_revoke (only if the file has the key "people": a personal
#                                            login that is not listed is dropped, a database that is not listed for
#                                            it is taken away)
#   removed databases and logins             db_delete, user_delete (only what the key "removed:" lists, see below)
#   partitions of the audit log              audit_maintain (only in databases with the log of audit_setup.sh)
# A database or an application login that is not declared is only reported. --prune also deletes the undeclared
# databases (db_delete), after you typed the name of each one at the terminal.
#
# The key "removed:" is the only way to delete without a terminal: what it lists is deleted for good (the databases
# with all their data, the logins with their password in Vault), what it does not list is never deleted. The merge
# of the file is the confirmation. A name that is both declared and removed stops the run before anything is changed.
#   removed:
#     databases: [shop]
#     logins:
#       forgejo: [app]        # <database>: [<name>], the login <database>_<name>
#
# Usage: apply_declared.sh [--dry-run] [--prune] [--file <path>] [--pull] [--metrics-file <path>]
#        --dry-run       only report what would be changed
#        --prune         delete the databases that are not declared (asks for each one, needs a terminal)
#        --file          the declared state, default databases/$POSTGRESQL_SERVER.yaml of this repository
#        --pull          git pull --ff-only in this repository first (the postgresql-apply timer), then the run
#                        starts again with the pulled version of this script and lib/
#        --metrics-file  leave the result of the run for the textfile collector of the node_exporter
#                        (gitops_databases_* metrics, see docs/databases.md). Not written by a --dry-run
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/postgresql-connection.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/postgresql-connection.sh"
# shellcheck source=../lib/declared-apply.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/declared-apply.sh"
# shellcheck source=../lib/postgresql-owner-role.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/postgresql-owner-role.sh"
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/apply_lock.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/apply_lock.sh"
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
# shellcheck source=lib/schema_create.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/schema_create.sh"
# shellcheck source=lib/audit_maintain.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/audit_maintain.sh"

readonly ACCESS_ROLE_PATTERN='^(.+)_role_(ro|rw)$'
readonly LOGIN_ROLE_PATTERN='^(.+)_role_(ro|rw|owner)$'
# One line per declared item: kind, then up to three fields, "-" for an empty one
# shellcheck disable=SC2016 # a jq program, the \( ) are jq string interpolation and must not expand in bash
readonly RECORDS_FILTER='
  (.databases | to_entries[] | "database\t\(.key)\t-\t-"),
  (.databases | to_entries[] | .key as $database | (.value.ownerPrivileges // [])[]
    | "privilege\t\($database)\t\(. | ascii_upcase)\t-"),
  (.databases | to_entries[] | .key as $database | ((.value // {}).schemas // [])[]
    | "schema\t\($database)\t\(.)\t-"),
  (.databases | to_entries[] | .key as $database | (.value.logins // {}) | to_entries[]
    | "login\t\($database)\t\(.key)\t\(.value)"),
  ((.people // {}) | to_entries[] | .key as $person | (.value // {}) as $access
    | if ($access | length) == 0 then "person\t\($person)\t-\t-"
      else ($access | to_entries[] | "person\t\($person)\t\(.key)\t\(.value)") end),
  ((.removed.logins // {}) | to_entries[] | .key as $database | (.value // [])[]
    | "removed-login\t\($database)\t\(.)\t-"),
  ((.removed.databases // [])[] | "removed-database\t\(.)\t-\t-")
'
readonly OWNER_LOGIN_NAME="owner"
readonly SYSTEM_DATABASE_PATTERN='^(postgres|template0|template1)$'

readonly DBMS="postgresql"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly REPOSITORY_DIR="$SCRIPT_DIR/../.."

DECLARED_FILE="$REPOSITORY_DIR/databases/$POSTGRESQL_SERVER.yaml"
HAS_PEOPLE_SECTION=false
DECLARED_DATABASES=()
DECLARED_SCHEMAS=()
DECLARED_LOGINS=()
DECLARED_PEOPLE=()
REMOVED_DATABASES=()
REMOVED_LOGINS=()
declare -A DECLARED_DATABASE_SET=()
declare -A DECLARED_OWNER_PRIVILEGE_SET=()
declare -A DECLARED_LOGIN_ROLE=()
declare -A DECLARED_PERSON_SET=()
declare -A DECLARED_PERSON_ACCESS=()
# The role names the file leads to, with what each one is; the roles that exist without the file and the
# ones the backup leaves out (lib/server_roles.sh) are taken from the start
declare -A CLAIMED_NAMES=([postgres]="the superuser postgres" [backup]="a login of the former server"
  [prometheus]="the login of postgres_exporter")

usage() {
  log "Usage: $0 [--dry-run] [--prune] [--file <path>] [--pull] [--metrics-file <path>]"
  exit "$EXIT_USAGE"
}

# The values reach the SQL as psql variables (:'x' is a literal), never by string concatenation
psql_admin() {
  postgres_psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 -v person_marker="$PERSON_MARKER" "$@"
}

# query_lines <sql>: one line per row, the columns separated by a tab
query_lines() {
  psql_admin --no-align --tuples-only --field-separator=$'\t' <<<"$1"
}

database_exists() {
  [[ -n "$(psql_admin --no-align --tuples-only -v database="$1" <<<"SELECT 1 FROM pg_database WHERE datname = :'database'")" ]]
}

# claim_name <role name> <what it is>: every role the file leads to (the roles and the owner login of each database,
# the application logins, the people and the removed logins) needs a name of its own. Two databases can lead to the
# same one (the login b_c of a and the login c of a_b are both a_b_c, the owner login of x_role is the role
# x_role_owner of x), and the scripts would give that one role the access of both
claim_name() {
  [[ -z ${CLAIMED_NAMES[$1]+claimed} ]] ||
    die "the name $1 would be $2 and ${CLAIMED_NAMES[$1]}, keep only one of them or choose other names"
  CLAIMED_NAMES["$1"]=$2
}

# require_unreserved_name <description> <name>: PostgreSQL refuses role names that start with pg_
require_unreserved_name() {
  [[ $2 != pg_* ]] || die "the $1 $2 starts with pg_, PostgreSQL keeps these names for its own roles"
}

register_database() {
  validate_name "database name" "$1" "$MAX_NAME_LENGTH"
  [[ ! $1 =~ $SYSTEM_DATABASE_PATTERN ]] || die "$1 is a system database of PostgreSQL, it cannot be declared"
  require_unreserved_name "database name" "$1"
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

# register_privilege <database> <PRIVILEGE>
register_privilege() {
  local key="$1 $2"
  require_declared_database "ownerPrivileges" "$1"
  case $2 in
  CREATE | TEMPORARY) ;;
  *) die "invalid ownerPrivileges entry '$2' of the database $1, use create or temporary" ;;
  esac
  DECLARED_OWNER_PRIVILEGE_SET["$key"]=1
}

# register_schema <database> <schema>: checked here, so a wrong name stops the run before anything is changed. The
# schema public is set up by db_create with the database
register_schema() {
  require_declared_database "the schema $2" "$1"
  validate_name "schema name of $1" "$2" "$MAX_SCHEMA_NAME_LENGTH"
  [[ $2 != pg_* && $2 != information_schema ]] || die "the schema $2 of $1 is reserved for PostgreSQL"
  # audit_setup.sh makes it, closed for the roles of the database: schema_create would open it
  [[ $2 != audit ]] || die "the schema $2 of $1 belongs to audit_setup.sh, leave it out of 'schemas:'"
  [[ $2 != public ]] || die "the schema public of $1 is set up with the database, leave it out of 'schemas:'"
  DECLARED_SCHEMAS+=("$1 $2")
}

# require_login_name_length <full login name>
require_login_name_length() {
  ((${#1} <= MAX_LOGIN_NAME_LENGTH)) ||
    die "the login name $1 has ${#1} characters, PostgreSQL allows $MAX_LOGIN_NAME_LENGTH: shorten the database or login name"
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
  require_unreserved_name "person name" "$1"
  require_free_login_name "$1"
  # One record per database of the person, the name is claimed once
  if [[ -z ${DECLARED_PERSON_SET[$1]+declared} ]]; then
    claim_name "$1" "the person $1"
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
  [[ ! $1 =~ $SYSTEM_DATABASE_PATTERN ]] || die "$1 is a system database of PostgreSQL, it cannot be removed"
  [[ -z ${DECLARED_DATABASE_SET[$1]+declared} ]] ||
    die "the database $1 is declared under 'databases:' and listed under 'removed:', keep only one of them"
  REMOVED_DATABASES+=("$1")
}

# register_removed_login <database> <name>: the owner login belongs to the database, db_delete.sh removes it with it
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
  jq -e '(.databases | type == "object") and (.databases | length > 0)' <<<"$json" >/dev/null ||
    die "$DECLARED_FILE has to declare at least one database under 'databases:'"
  jq -e '(has("people") | not) or (.people | type == "object")' <<<"$json" >/dev/null ||
    die "'people:' in $DECLARED_FILE has to be a map of people (leave the key out to keep personal logins untouched)"
  if jq -e 'has("people")' <<<"$json" >/dev/null; then
    HAS_PEOPLE_SECTION=true
  fi
  jq -e '(.removed // {}) | type == "object" and ((.databases // []) | type == "array") and ((.logins // {}) | type == "object")
    and ((.logins // {}) | to_entries | all(.value == null or (.value | type == "array")))' <<<"$json" >/dev/null ||
    die "'removed:' in $DECLARED_FILE needs 'databases:' as a list and 'logins:' as a map of <database>: [<name>, ...]"

  jq -e '.databases | to_entries | all(((.value // {}).schemas // []) | type == "array")' <<<"$json" >/dev/null ||
    die "'schemas:' of a database in $DECLARED_FILE has to be a list of schema names"

  records=$(jq -r "$RECORDS_FILTER" <<<"$json")
  while IFS=$'\t' read -r kind first second third; do
    case $kind in
    database) register_database "$first" ;;
    privilege) register_privilege "$first" "$second" ;;
    schema) register_schema "$first" "$second" ;;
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

owner_has_privilege() {
  local has_privilege
  has_privilege=$(psql_admin --no-align --tuples-only -v database="$1" -v owner_role="${1}_role_owner" -v privilege="$2" <<<"SELECT coalesce((SELECT has_database_privilege(r.oid, d.oid, :'privilege') FROM pg_roles r, pg_database d WHERE r.rolname = :'owner_role' AND d.datname = :'database'), false)")
  [[ $has_privilege == t ]]
}

# change_owner_privilege <GRANT|REVOKE> <database> <CREATE|TEMPORARY>: format() builds the statement, \gexec runs it
change_owner_privilege() {
  local preposition=TO
  if [[ $1 == REVOKE ]]; then
    preposition=FROM
  fi
  if [[ $DRY_RUN == true ]]; then
    log "[dry-run] updated: $1 $3 on $2 for ${2}_role_owner (not executed)"
  else
    psql_admin -v verb="$1" -v preposition="$preposition" -v database="$2" -v owner_role="${2}_role_owner" -v privilege="$3" \
      <<<"SELECT format('%s %s ON DATABASE %I %s %I', :'verb', :'privilege', :'database', :'preposition', :'owner_role') \gexec"
    log "updated: $1 $3 on $2 for ${2}_role_owner"
  fi
}

# The privileges follow the file: a declared one is granted, one that is not declared (any more) is revoked
ensure_owner_privilege() {
  local key="$1 $2" is_declared=false has_privilege=false
  if [[ -n ${DECLARED_OWNER_PRIVILEGE_SET[$key]+declared} ]]; then
    is_declared=true
  fi
  if owner_has_privilege "$1" "$2"; then
    has_privilege=true
  fi
  if [[ $is_declared == true && $has_privilege == false ]]; then
    change_owner_privilege GRANT "$1" "$2"
  elif [[ $is_declared == false && $has_privilege == true ]]; then
    change_owner_privilege REVOKE "$1" "$2"
  elif [[ $is_declared == true ]]; then
    log "unchanged: $2 on $1 for ${1}_role_owner"
  fi
}

# A schema made by the owner login (it works as <db>_role_owner) gets USAGE for the ro and rw roles, like the tables in it get their privileges from
# db_create.sh. Default privileges belong to one database, only reach schemas made afterwards and can be repeated,
# so they are applied in the database on every run.
ensure_schema_usage() {
  local key="$1 CREATE"
  if [[ -n ${DECLARED_OWNER_PRIVILEGE_SET[$key]+declared} ]]; then
    if [[ $DRY_RUN == true ]]; then
      log "[dry-run] applied: USAGE on new schemas of $1 for ${1}_role_ro and ${1}_role_rw (not executed)"
    else
      psql_admin -d "$1" -v owner_role="${1}_role_owner" -v role_ro="${1}_role_ro" -v role_rw="${1}_role_rw" \
        <<<'ALTER DEFAULT PRIVILEGES FOR ROLE :"owner_role" GRANT USAGE ON SCHEMAS TO :"role_ro", :"role_rw"'
      log "applied: USAGE on new schemas of $1 for ${1}_role_ro and ${1}_role_rw"
    fi
  fi
}

ensure_owner_privileges() {
  local database privilege
  for database in "${DECLARED_DATABASES[@]}"; do
    if database_ready "$database" "privileges of ${database}_role_owner"; then
      for privilege in CREATE TEMPORARY; do
        ensure_owner_privilege "$database" "$privilege"
      done
      ensure_schema_usage "$database"
    fi
  done
}

ensure_schemas() {
  local entry database schema
  for entry in "${DECLARED_SCHEMAS[@]}"; do
    read -r database schema <<<"$entry"
    if database_ready "$database" "schema $schema of $database"; then
      run_step schema_create "$database" "$schema"
    fi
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

# The logins go first, while their database still exists and their objects can be handed to <db>_role_owner. The scripts
# are idempotent, so a login or database that is already gone is only reported as unchanged.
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

maintain_audit_logs() {
  local database
  for database in "${DECLARED_DATABASES[@]}"; do
    if database_ready "$database" "audit partitions of $database"; then
      run_step audit_maintain "$database"
    fi
  done
}

# revoke_access_if_undeclared <login> <role the login is a member of>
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

revoke_undeclared_access() {
  local logins roles login role
  # By the marker only, not rolcanlogin: a person whose person_revoke stopped after NOLOGIN is still found
  logins=$(query_lines "SELECT rolname FROM pg_roles WHERE shobj_description(oid, 'pg_authid') = :'person_marker' ORDER BY rolname")
  while read -r login; do
    if [[ -n $login && -z ${DECLARED_PERSON_SET[$login]+declared} ]]; then
      run_step person_revoke "$login"
    fi
  done <<<"$logins"

  roles=$(query_lines "SELECT r.rolname, b.rolname FROM pg_roles r
    JOIN pg_auth_members m ON m.member = r.oid JOIN pg_roles b ON b.oid = m.roleid
    WHERE shobj_description(r.oid, 'pg_authid') = :'person_marker' ORDER BY 1, 2")
  while IFS=$'\t' read -r login role; do
    if [[ -n $login ]]; then
      revoke_access_if_undeclared "$login" "$role"
    fi
  done <<<"$roles"
}

# report_login_if_undeclared <login> <role the login is a member of>: the owner login of a database belongs to it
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

report_undeclared_logins() {
  local logins login role
  logins=$(query_lines "SELECT r.rolname, b.rolname FROM pg_roles r
    JOIN pg_auth_members m ON m.member = r.oid JOIN pg_roles b ON b.oid = m.roleid
    WHERE r.rolcanlogin AND coalesce(shobj_description(r.oid, 'pg_authid'), '') <> :'person_marker'
      AND b.rolname ~ '_role_(ro|rw|owner)\$' ORDER BY 1, 2")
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
  databases=$(query_lines "SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY datname")
  while read -r database; do
    if [[ -n $database && -z ${DECLARED_DATABASE_SET[$database]+declared} ]]; then
      handle_undeclared_database "$database"
    fi
  done <<<"$databases"
}

# With REQUIRE_EXISTING_LOGINS=true an empty server is refused: it is one before its restore, and new logins would get new
# passwords that no app knows. A database under removed: counts too, otherwise a file that replaces every database would be
# refused. For a real first installation leave the variable out
require_restored_server() {
  local database unfinished owners=0
  unfinished=$(psql_admin --no-align --tuples-only <<<"SELECT string_agg(datname, ' ') FROM pg_database WHERE datname LIKE '%\_restoring'")
  [[ -z $unfinished ]] || die "a restore is not finished ($unfinished), run it again (docs/databases.md)"
  if [[ ${REQUIRE_EXISTING_LOGINS:-false} == true ]]; then
    for database in "${DECLARED_DATABASES[@]}" "${REMOVED_DATABASES[@]}"; do
      owners=$((owners + $(psql_admin --no-align --tuples-only -v login="${database}_owner" <<<"SELECT count(*) FROM pg_roles WHERE rolname = :'login'")))
    done
    ((owners > 0)) || die "no declared database has its owner login: restore the backup first (docs/databases.md)"
  fi
}

main() {
  start_apply "$@"
  require_commands yq jq
  require_postgres_client
  if [[ $PULL == true ]]; then
    pull_and_start_again
  fi
  hold_apply_lock
  load_declared_state
  require_restored_server

  ensure_databases
  ensure_owner_privileges
  ensure_schemas
  ensure_logins
  ensure_people
  if [[ $HAS_PEOPLE_SECTION == true ]]; then
    revoke_undeclared_access
  fi
  ensure_removed_logins
  ensure_removed_databases
  maintain_audit_logs
  report_undeclared_logins
  report_undeclared_databases
}

main "$@"
