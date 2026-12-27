#!/usr/bin/env bash
# One-way sync of all buckets of RustFS to pCloud. Deleted or overwritten files are moved to OFFSITE_DELETED/<date> and kept
# for RETENTION_DAYS, so damage in the S3 does not reach pCloud for good. Runs as the CronJob offsite-sync-backup
# (docs/backup-services.md, "Offsite sync").
#
# An S3 that lost its buckets or the repository of the databases is refused: the sync would empty the copy it is restored from.
#
# Usage: offsite_sync.sh
# Environment: S3_ENDPOINT, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY (identity offsite-sync, read only), OFFSITE_TARGET and
# OFFSITE_DELETED (rclone paths), and the rclone configuration of pCloud
set -euo pipefail

REPOSITORY_DIRECTORY=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly IDENTITIES_FILE="$REPOSITORY_DIRECTORY/storage/identities.json"
readonly DATABASES_REPOSITORY_FILE="databases/restic/config"
readonly RETENTION_DAYS=30
readonly DATE_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
readonly PARALLEL_FILES=4
readonly EXIT_USAGE=2

log() { echo "$*" >&2; }

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit "$EXIT_USAGE"
}

require_environment() {
  local name tool
  for tool in rclone jq; do
    command -v "$tool" >/dev/null || die "$tool is missing"
  done
  for name in S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY OFFSITE_TARGET OFFSITE_DELETED; do
    [[ -n ${!name:-} ]] || die "$name is not set"
  done
}

connect_rclone() {
  export RCLONE_CONFIG_RUSTFS_TYPE=s3 RCLONE_CONFIG_RUSTFS_PROVIDER=Other
  export RCLONE_CONFIG_RUSTFS_ENDPOINT="$S3_ENDPOINT"
  export RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
  export RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
}

require_filled_s3() {
  local buckets bucket repository_file
  buckets=$(rclone lsf --dirs-only RUSTFS:) || die "cannot read $S3_ENDPOINT"
  while read -r bucket; do
    grep -qxF "$bucket/" <<<"$buckets" || die "the bucket $bucket is missing, nothing was synced"
  done < <(jq -r '.buckets[]' "$IDENTITIES_FILE")
  repository_file=$(rclone lsf "RUSTFS:$DATABASES_REPOSITORY_FILE") || repository_file=""
  [[ -n $repository_file ]] || die "$DATABASES_REPOSITORY_FILE is missing, the S3 looks empty. Nothing was synced"
}

# S3 and pCloud have no hash in common, so the check compares the sizes
sync_buckets() {
  local today
  today=$(date +%Y-%m-%d)
  rclone sync RUSTFS: "$OFFSITE_TARGET" --backup-dir "$OFFSITE_DELETED/$today" \
    --transfers "$PARALLEL_FILES" --checkers "$PARALLEL_FILES" --stats-one-line -v
  rclone check RUSTFS: "$OFFSITE_TARGET" --one-way --size-only --checkers "$PARALLEL_FILES"
}

# The date in the name counts, not the age of the files: they keep their modification time when they are moved there.
# Folders with other names are left alone
remove_old_folders() {
  local folders folder oldest
  oldest=$(date -d "$RETENTION_DAYS days ago" +%Y-%m-%d)
  # The folder only exists after the first file was overwritten or deleted
  rclone mkdir "$OFFSITE_DELETED"
  folders=$(rclone lsf --dirs-only "$OFFSITE_DELETED")
  while read -r folder; do
    folder=${folder%/}
    if [[ $folder =~ $DATE_PATTERN && $folder < $oldest ]]; then
      log "removed: $OFFSITE_DELETED/$folder"
      rclone purge "$OFFSITE_DELETED/$folder"
    fi
  done <<<"$folders"
}

main() {
  (($# == 0)) || usage
  require_environment
  connect_rclone
  require_filled_s3
  sync_buckets
  remove_old_folders
  log "sync finished"
}

main "$@"
