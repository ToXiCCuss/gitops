#!/usr/bin/env bash
# Backs up PostgreSQL into the restic repository: first the roles with the hashes of their passwords (tag postgresql-roles),
# then one plain SQL file per database (tag postgresql). restore_databases.sh loads both. Runs as the CronJob
# postgresql-backup (docs/backup-services.md, "Database dumps").
#
# A database that cannot be dumped fails the run, the others are backed up anyway (tag postgresql-incomplete, which a
# restore does not load by itself) and no old snapshot is removed. A server
# without databases, or in the middle of a restore, is refused: its dumps would be the newest ones, which a restore loads.
#
# Usage: backup_databases.sh
# Environment: RESTIC_REPOSITORY and RESTIC_PASSWORD (and the S3 keys), the variables of libpq (postgresql-connection.sh)
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/postgresql-connection.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/postgresql-connection.sh"

SCRIPT_DIRECTORY=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIRECTORY
readonly ROLES_TAG="postgresql-roles"
readonly ROLES_FILE="roles/roles.sql"
readonly DATABASES_TAG="postgresql"
readonly INCOMPLETE_TAG="postgresql-incomplete"
readonly DATABASES_FOLDER="dump/postgresql"
# A fixed name instead of the one of the pod
readonly SNAPSHOT_HOST="postgresql-backup"
readonly RETRY_LOCK="15m"
readonly RETENTION=(--keep-last 8 --keep-daily 14 --keep-weekly 8 --keep-monthly 6)
readonly MAX_UNUSED="10%"

WORK_DIRECTORY=""
FAILED_DATABASES=()

usage() {
  log "Usage: $0"
  exit "$EXIT_USAGE"
}

# The dumps hold all data in plain text
clean_up() { [[ -z $WORK_DIRECTORY ]] || rm -rf "$WORK_DIRECTORY"; }

# postgres and unused belong to the server and to the operator, they hold nothing
list_databases() {
  postgres_psql --no-psqlrc --quiet --no-align --tuples-only -v ON_ERROR_STOP=1 \
    --command "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname NOT IN ('postgres', 'unused') ORDER BY 1"
}

# store_snapshot <tag> <path below the work directory>: a relative path, so that the pod's temporary folder is not in the snapshot
store_snapshot() {
  (cd "$WORK_DIRECTORY" && restic backup --quiet --host "$SNAPSHOT_HOST" --tag "$1" --retry-lock "$RETRY_LOCK" "$2") >&2
}

back_up_roles() {
  log "== roles"
  mkdir -p "$WORK_DIRECTORY/$(dirname "$ROLES_FILE")"
  "$SCRIPT_DIRECTORY/export_roles.sh" | cat >"$WORK_DIRECTORY/$ROLES_FILE"
  store_snapshot "$ROLES_TAG" "$(dirname "$ROLES_FILE")"
}

# dump_database <name>: a truncated file never reaches a snapshot
dump_database() {
  local file="$WORK_DIRECTORY/$DATABASES_FOLDER/$1.sql"
  if postgres_command pg_dump --dbname "$1" >"$file"; then
    log "dumped: $1"
  else
    rm -f "$file"
    FAILED_DATABASES+=("$1")
  fi
}

# back_up_databases <name>...
back_up_databases() {
  local name
  log "== databases"
  mkdir -p "$WORK_DIRECTORY/$DATABASES_FOLDER"
  for name in "$@"; do
    dump_database "$name"
  done
  ((${#FAILED_DATABASES[@]} < $#)) || die "no database could be dumped"
  if ((${#FAILED_DATABASES[@]} > 0)); then
    store_snapshot "$INCOMPLETE_TAG" "$DATABASES_FOLDER"
    die "not in the backup: ${FAILED_DATABASES[*]}"
  fi
  store_snapshot "$DATABASES_TAG" "$DATABASES_FOLDER"
}

# One group per tag, so the roles and the dumps each keep their own number of snapshots
remove_old_snapshots() {
  log "== remove old snapshots"
  restic forget --quiet --tag "$ROLES_TAG" --tag "$DATABASES_TAG" --tag "$INCOMPLETE_TAG" --group-by tags "${RETENTION[@]}" \
    --prune --max-unused "$MAX_UNUSED" --retry-lock "$RETRY_LOCK" >&2
}

main() {
  local names databases
  handle_help_request "$@"
  (($# == 0)) || usage
  require_commands restic
  [[ -n ${RESTIC_REPOSITORY:-} ]] || die "RESTIC_REPOSITORY is not set"
  require_postgres_client
  names=$(list_databases)
  [[ -n $names ]] || die "the server has no database, restore it first (docs/databases.md)"
  [[ $names != *_restoring* ]] || die "a restore is not finished, run it again (docs/databases.md)"
  mapfile -t databases <<<"$names"
  # Only removes the locks of jobs that were killed
  restic unlock --quiet >&2
  WORK_DIRECTORY=$(mktemp -d)
  trap clean_up EXIT
  back_up_roles
  back_up_databases "${databases[@]}"
  remove_old_snapshots
  log "backup finished"
}

main "$@"
