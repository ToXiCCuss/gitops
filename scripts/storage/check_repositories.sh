#!/usr/bin/env bash
# Checks the restic repositories in RustFS: their structure and a random part of the data, so every pack is read within a few
# weeks. All are checked, also after a failed one. Runs as the CronJob check-backup (docs/backup-services.md, "Repository check").
#
# Usage: check_repositories.sh
# Environment: S3_ENDPOINT, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY (identity restic-backup), RESTIC_PASSWORD_DATABASES,
# RESTIC_PASSWORD_VAULT, RESTIC_PASSWORD_FORGEJO, RESTIC_PASSWORD_NETBIRD, RESTIC_PASSWORD_VALHEIM
set -euo pipefail

readonly READ_SUBSET="10%"
# A backup may still hold the lock
readonly RETRY_LOCK="15m"
readonly EXIT_USAGE=2

FAILED_REPOSITORIES=()

log() { echo "$*" >&2; }

die() {
  log "ERROR: $*"
  exit 1
}

usage() {
  log "Usage: $0"
  exit "$EXIT_USAGE"
}

# check_repository <bucket and path> <password>
check_repository() {
  local repository="s3:$S3_ENDPOINT/$1"
  log "== $1"
  # Only removes the locks of jobs that were killed
  RESTIC_PASSWORD="$2" restic --repo "$repository" unlock --quiet >&2 || log "cannot remove old locks of $1"
  if RESTIC_PASSWORD="$2" restic --repo "$repository" check --read-data-subset "$READ_SUBSET" --retry-lock "$RETRY_LOCK" >&2; then
    log "ok: $1"
  else
    log "failed: $1"
    FAILED_REPOSITORIES+=("$1")
  fi
}

main() {
  local name
  (($# == 0)) || usage
  command -v restic >/dev/null || die "restic is missing"
  for name in S3_ENDPOINT RESTIC_PASSWORD_DATABASES RESTIC_PASSWORD_VAULT RESTIC_PASSWORD_FORGEJO RESTIC_PASSWORD_NETBIRD RESTIC_PASSWORD_VALHEIM; do
    [[ -n ${!name:-} ]] || die "$name is not set"
  done
  check_repository databases/restic "$RESTIC_PASSWORD_DATABASES"
  check_repository databases/restic-dev "$RESTIC_PASSWORD_DATABASES"
  check_repository vault/raft "$RESTIC_PASSWORD_VAULT"
  check_repository forgejo/restic "$RESTIC_PASSWORD_FORGEJO"
  check_repository netbird/restic "$RESTIC_PASSWORD_NETBIRD"
  check_repository valheim/restic "$RESTIC_PASSWORD_VALHEIM"
  ((${#FAILED_REPOSITORIES[@]} == 0)) || die "damaged or not readable: ${FAILED_REPOSITORIES[*]}"
  log "check finished"
}

main "$@"
