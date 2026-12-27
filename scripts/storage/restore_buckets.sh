#!/usr/bin/env bash
# Fills the empty buckets of RustFS from the offsite copy in pCloud, after a new cluster or a lost volume. Runs as the
# suspended CronJob rustfs-restore, which is started by hand (docs/backup-services.md, "RustFS").
#
# It only writes into empty buckets and never into the source. All buckets are checked before the first file is copied. A
# mark in every bucket tells that its files come from there, until all are complete: so an aborted run can be started again,
# and the offsite sync does not take a half filled S3 for the truth.
#
# Usage: restore_buckets.sh
# Environment: S3_ENDPOINT, RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY (root), RESTORE_SOURCE (rclone path of the copy, one folder
# per bucket), and the rclone configuration of the source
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
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2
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

# require_repositories <files of the source>: a copy without them is the wrong folder or damaged
require_repositories() {
  local repository
  while read -r repository; do
    grep -qxF "$repository/config" <<<"$1" || die "$RESTORE_SOURCE has no repository $repository, nothing was copied"
  done < <(jq -r '.repositories[]' "$IDENTITIES_FILE")
}

# print_buckets <files of the source>: the declared buckets to restore, one per line
print_buckets() {
  local bucket
  while read -r bucket; do
    if grep -q "^$bucket/" <<<"$1"; then
      echo "$bucket"
    else
      log "skipped: $bucket has no file in $RESTORE_SOURCE and stays empty"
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

# S3 and pCloud have no hash in common, so the check compares the sizes. restic check verifies the content.
# The locks of restic in the copy belong to jobs that are long gone
restore_bucket() {
  local repository filters=()
  log "== $1"
  while read -r repository; do
    filters+=(--exclude "/${repository#*/}/locks/**")
  done < <(jq -r --arg bucket "$1/" '.repositories[] | select(startswith($bucket))' "$IDENTITIES_FILE")
  rclone copy "$RESTORE_SOURCE/$1" "RUSTFS:$1" "${filters[@]}" --transfers "$PARALLEL_FILES" --checkers "$PARALLEL_FILES" \
    --stats 30s --stats-one-line --stats-log-level NOTICE
  rclone check "$RESTORE_SOURCE/$1" "RUSTFS:$1" "${filters[@]}" --one-way --size-only --checkers "$PARALLEL_FILES"
}

main() {
  local files bucket buckets
  (($# == 0)) || usage
  require_environment
  connect_rclone
  files=$(rclone lsf -R --files-only "$RESTORE_SOURCE") || die "cannot read $RESTORE_SOURCE"
  require_repositories "$files"
  mapfile -t buckets < <(print_buckets "$files")
  for bucket in "${buckets[@]}"; do
    require_empty_bucket "$bucket"
  done
  for bucket in "${buckets[@]}"; do
    echo "restore" | rclone rcat "RUSTFS:$bucket/$MARK"
  done
  for bucket in "${buckets[@]}"; do
    restore_bucket "$bucket"
  done
  for bucket in "${buckets[@]}"; do
    rclone deletefile "RUSTFS:$bucket/$MARK"
  done
  log "restored: ${buckets[*]}"
}

main "$@"
