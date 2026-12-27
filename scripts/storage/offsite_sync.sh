#!/usr/bin/env bash
# One-way sync of all buckets of RustFS to pCloud. Deleted or overwritten files are moved to OFFSITE_DELETED/<time of the run> and
# kept for RETENTION_DAYS, so damage in the S3 does not reach pCloud for good. Runs as the CronJob offsite-sync-backup
# (docs/backup-services.md, "Offsite sync").
#
# An S3 that lost a bucket or a restic repository, or that is being restored, is refused: the sync would empty the copy it is
# restored from. An empty bucket is refused as well while its copy still has files: rustfs-setup creates a lost bucket again.
#
# Usage: offsite_sync.sh
# Environment: S3_ENDPOINT, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY (identity offsite-sync, read only), OFFSITE_TARGET and
# OFFSITE_DELETED (rclone paths), and the rclone configuration of pCloud
set -euo pipefail

REPOSITORY_DIRECTORY=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly IDENTITIES_FILE="$REPOSITORY_DIRECTORY/storage/identities.json"
# restore_buckets.sh leaves it in every bucket until all are complete
readonly RESTORE_MARK=".restore-in-progress"
readonly EXIT_FOLDER_MISSING=3
readonly RETENTION_DAYS=30
readonly DATE_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}-[0-9]{2}-[0-9]{2})?$'
readonly PARALLEL_FILES=4
readonly EXIT_USAGE=2

log() { echo "$*" >&2; }

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2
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

# count_copied_files <bucket>: in pCloud
count_copied_files() {
  local files status=0
  files=$(rclone lsf -R --files-only "$OFFSITE_TARGET/$1") || status=$?
  ((status == 0 || status == EXIT_FOLDER_MISSING)) || die "cannot read $OFFSITE_TARGET/$1"
  grep -c . <<<"$files" || true
}

# require_filled_bucket <bucket>
require_filled_bucket() {
  local content copied
  content=$(rclone lsf "RUSTFS:$1") || die "cannot list the bucket $1"
  ! grep -qxF "$RESTORE_MARK" <<<"$content" || die "the restore of the bucket $1 is not finished, nothing was synced"
  if [[ -z $content ]]; then
    copied=$(count_copied_files "$1")
    ((copied == 0)) || die "the bucket $1 is empty, its copy has $copied files. Restore it, or delete $OFFSITE_TARGET/$1 if it is empty on purpose. Nothing was synced"
  fi
}

require_filled_s3() {
  local buckets bucket repository config
  buckets=$(rclone lsf --dirs-only RUSTFS:) || die "cannot read $S3_ENDPOINT"
  while read -r bucket; do
    grep -qxF "$bucket/" <<<"$buckets" || die "the bucket $bucket is missing, nothing was synced"
    require_filled_bucket "$bucket"
  done < <(jq -r '.buckets[]' "$IDENTITIES_FILE")
  while read -r repository; do
    config=$(rclone lsf "RUSTFS:$repository/config") || config=""
    [[ -n $config ]] || die "the repository $repository is missing, nothing was synced"
  done < <(jq -r '.repositories[]' "$IDENTITIES_FILE")
}

# S3 and pCloud have no hash in common, so the check compares the sizes
# The locks of restic stay out: in a copy they only block whoever restores it. One folder per run, because a file with the
# same name replaces the one that is already there
sync_buckets() {
  local run repository filters=()
  run=$(date +%Y-%m-%dT%H-%M-%S)
  while read -r repository; do
    filters+=(--exclude "/$repository/locks/**")
  done < <(jq -r '.repositories[]' "$IDENTITIES_FILE")
  rclone sync RUSTFS: "$OFFSITE_TARGET" "${filters[@]}" --backup-dir "$OFFSITE_DELETED/$run" \
    --transfers "$PARALLEL_FILES" --checkers "$PARALLEL_FILES" --stats-one-line -v
  rclone check RUSTFS: "$OFFSITE_TARGET" "${filters[@]}" --one-way --size-only --checkers "$PARALLEL_FILES"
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
