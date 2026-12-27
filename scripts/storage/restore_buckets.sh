#!/usr/bin/env bash
# Fills the empty buckets of RustFS from the offsite copy in pCloud, after a new cluster or a lost volume. Runs as the
# suspended CronJob rustfs-restore, which is started by hand (docs/backup-services.md, "RustFS").
#
# It only writes into empty buckets and never into the source. All buckets are checked before the first file is copied. A
# run that was aborted can be started again: a mark in the bucket tells that its files come from there.
#
# Usage: restore_buckets.sh
# Environment: S3_ENDPOINT, RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY (root), RESTORE_SOURCE (rclone path of the copy, one folder
# per bucket), RESTORE_SKIPPED_BUCKETS (names separated by blanks), and the rclone configuration of the source
set -euo pipefail

REPOSITORY_DIRECTORY=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
readonly IDENTITIES_FILE="$REPOSITORY_DIRECTORY/storage/identities.json"
readonly MARK=".restore-in-progress"
readonly PARALLEL_FILES=8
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
  for name in S3_ENDPOINT RUSTFS_ACCESS_KEY RUSTFS_SECRET_KEY RESTORE_SOURCE; do
    [[ -n ${!name:-} ]] || die "$name is not set"
  done
}

connect_rclone() {
  export RCLONE_CONFIG_RUSTFS_TYPE=s3 RCLONE_CONFIG_RUSTFS_PROVIDER=Other
  export RCLONE_CONFIG_RUSTFS_ENDPOINT="$S3_ENDPOINT"
  export RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID="$RUSTFS_ACCESS_KEY"
  export RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY="$RUSTFS_SECRET_KEY"
}

is_skipped() { [[ " ${RESTORE_SKIPPED_BUCKETS:-} " == *" $1 "* ]]; }

# print_buckets <folders of the source>: the declared buckets to restore, one per line
print_buckets() {
  local bucket
  while read -r bucket; do
    if is_skipped "$bucket"; then
      log "skipped: $bucket"
    elif grep -qxF "$bucket/" <<<"$1"; then
      echo "$bucket"
    else
      log "skipped: $bucket is not in $RESTORE_SOURCE and stays empty"
    fi
  done < <(jq -r '.buckets[]' "$IDENTITIES_FILE")
}

require_empty_bucket() {
  local objects
  objects=$(rclone lsf -R --files-only "RUSTFS:$1") || die "cannot list the bucket $1, run rustfs-setup first"
  if [[ -n $objects ]] && ! grep -qxF "$MARK" <<<"$objects"; then
    die "the bucket $1 is not empty, nothing was copied"
  fi
}

# S3 and pCloud have no hash in common, so the check compares the sizes. restic check verifies the content
restore_bucket() {
  log "== $1"
  echo "restore" | rclone rcat "RUSTFS:$1/$MARK"
  rclone copy "$RESTORE_SOURCE/$1" "RUSTFS:$1" --transfers "$PARALLEL_FILES" --checkers "$PARALLEL_FILES" \
    --stats 30s --stats-one-line --stats-log-level NOTICE
  rclone check "$RESTORE_SOURCE/$1" "RUSTFS:$1" --one-way --size-only --checkers "$PARALLEL_FILES"
  rclone deletefile "RUSTFS:$1/$MARK"
}

main() {
  local folders bucket buckets
  (($# == 0)) || usage
  require_environment
  connect_rclone
  folders=$(rclone lsf --dirs-only "$RESTORE_SOURCE") || die "cannot read $RESTORE_SOURCE"
  mapfile -t buckets < <(print_buckets "$folders")
  ((${#buckets[@]} > 0)) || die "$RESTORE_SOURCE holds none of the declared buckets"
  for bucket in "${buckets[@]}"; do
    require_empty_bucket "$bucket"
  done
  for bucket in "${buckets[@]}"; do
    restore_bucket "$bucket"
  done
  log "restored: ${buckets[*]}"
}

main "$@"
