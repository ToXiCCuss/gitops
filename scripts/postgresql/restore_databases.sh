#!/usr/bin/env bash
# Loads the newest dumps of the restic repository into an empty PostgreSQL: first the roles with the hashes of their
# passwords, so every login keeps its password, then one database after the other. Runs as the suspended CronJob
# postgresql-restore, which is started by hand (docs/databases.md, "Restore into the cluster").
#
# What exists is left alone and reported as unchanged, so a run that was aborted can be started again, and a run on a
# filled server changes nothing. A database appears under its name only when it is complete. Until then it is called
# <name>_restoring, and as long as one of those exists postgresql-apply and postgresql-backup refuse to run.
#
# A declared database (databases/postgresql.yaml) that the backup does not have fails the run at the end.
#
# Usage: restore_databases.sh
# Environment: RESTIC_REPOSITORY and RESTIC_PASSWORD (and the S3 keys), the variables of libpq (postgresql-connection.sh)
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/postgresql-connection.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/postgresql-connection.sh"
# shellcheck source=lib/apply_lock.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/apply_lock.sh"
# shellcheck source=lib/server_roles.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/server_roles.sh"

DECLARED_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/databases/$POSTGRESQL_SERVER.yaml"
readonly DECLARED_FILE
readonly ROLES_TAG="postgresql-roles"
readonly ROLES_FILE="/roles/roles.sql"
readonly DATABASES_TAG="postgresql"
readonly DATABASES_FOLDER="dump/postgresql"
readonly UNFINISHED_SUFFIX="_restoring"
readonly DATABASE_NAME_PATTERN='^[a-z][a-z0-9_]*$'
# globals.sql is not a database, the others belong to the server and to the operator
readonly LEFT_OUT_PATTERN='^(globals|postgres|unused)$'

WORK_DIRECTORY=""
UNFINISHED_DATABASES=()

usage() {
  log "Usage: $0"
  exit "$EXIT_USAGE"
}

# The dumps hold all data in plain text
clean_up() { [[ -z $WORK_DIRECTORY ]] || rm -rf "$WORK_DIRECTORY"; }

admin_psql() { postgres_psql --no-psqlrc --quiet -v ON_ERROR_STOP=1 "$@"; }

query() { admin_psql --no-align --tuples-only "$@"; }

database_exists() { [[ -n $(query -v name="$1" <<<"SELECT 1 FROM pg_database WHERE datname = :'name'") ]]; }

# --no-lock: a repository that was copied back may hold the lock of a job that is long gone
read_backup() {
  log "== read the newest snapshots of $RESTIC_REPOSITORY"
  restic snapshots --no-lock --compact --latest 1 --tag "$ROLES_TAG" --tag "$DATABASES_TAG" >&2
  restic dump --no-lock --tag "$ROLES_TAG" latest "$ROLES_FILE" | without_server_roles >"$WORK_DIRECTORY/roles.sql"
  restic restore --no-lock latest --tag "$DATABASES_TAG" --target "$WORK_DIRECTORY" >&2
  [[ -s $WORK_DIRECTORY/roles.sql ]] || die "the backup of the roles is empty"
}

# In one transaction: either all roles of the backup exist or none
restore_roles() {
  local owners
  owners=$(query <<<"SELECT count(*) FROM pg_roles WHERE rolcanlogin AND rolname LIKE '%\_owner'")
  if ((owners > 0)); then
    log "unchanged: roles ($owners owner logins exist)"
  else
    admin_psql --single-transaction --file "$WORK_DIRECTORY/roles.sql" >/dev/null
    log "restored: roles"
  fi
}

# reserve_databases: creates every missing database under its unfinished name, before the first role exists. So other jobs
# see that the restore is not finished, whenever it breaks off
reserve_databases() {
  local file name restorable=0
  for file in "$WORK_DIRECTORY/$DATABASES_FOLDER"/*.sql; do
    name=$(basename "$file" .sql)
    if [[ ! $name =~ $LEFT_OUT_PATTERN ]]; then
      [[ $name =~ $DATABASE_NAME_PATTERN ]] || die "unexpected file in the backup: $file"
      restorable=$((restorable + 1))
      if database_exists "$name"; then
        log "unchanged: database $name exists"
      else
        admin_psql -v name="$name$UNFINISHED_SUFFIX" <<<'DROP DATABASE IF EXISTS :"name"'
        admin_psql -v name="$name$UNFINISHED_SUFFIX" <<<'CREATE DATABASE :"name"'
        UNFINISHED_DATABASES+=("$name")
      fi
    fi
  done
  ((restorable > 0)) || die "the backup holds no database"
}

restore_databases() {
  local name unfinished
  for name in "${UNFINISHED_DATABASES[@]}"; do
    unfinished="$name$UNFINISHED_SUFFIX"
    admin_psql --single-transaction --dbname "$unfinished" --file "$WORK_DIRECTORY/$DATABASES_FOLDER/$name.sql" >/dev/null
    admin_psql --dbname "$unfinished" --command ANALYZE
    admin_psql -v old="$unfinished" -v new="$name" <<<'ALTER DATABASE :"old" RENAME TO :"new"'
    log "restored: database $name"
  done
}

require_declared_databases() {
  local names name missing=()
  names=$(yq -r '.databases | keys[]' "$DECLARED_FILE") || die "cannot read $DECLARED_FILE"
  while read -r name; do
    database_exists "$name" || missing+=("$name")
  done <<<"$names"
  ((${#missing[@]} == 0)) ||
    die "everything else is restored, but the backup has no: ${missing[*]}. postgresql-apply will create them empty (docs/databases.md)"
}

main() {
  handle_help_request "$@"
  (($# == 0)) || usage
  require_commands restic yq jq
  [[ -n ${RESTIC_REPOSITORY:-} ]] || die "RESTIC_REPOSITORY is not set"
  require_postgres_client
  WORK_DIRECTORY=$(mktemp -d)
  trap clean_up EXIT
  read_backup
  hold_apply_lock
  reserve_databases
  restore_roles
  restore_databases
  require_declared_databases
  log "restore finished"
}

main "$@"
