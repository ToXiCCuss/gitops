#!/usr/bin/env bash
# =============================================================================
# mariadb-backup-grants-metrics.sh
# Writes the result of the last run of mariadb-backup-grants.service for the textfile collector of the
# node_exporter:
#
#   gitops_mariadb_backup_grants_success                  1 when backup_user_create.sh --grants-only succeeded
#   gitops_mariadb_backup_grants_last_run_timestamp_seconds  time of the run
#
# Prometheus alerts on them (kubernetes/monitoring/kubectl/alert-rules.yaml). Run as ExecStopPost of the service
# (Ansible role mariadb_backup_grants), so it also runs after a failed start; systemd sets SERVICE_RESULT to
# "success" only when the script ended with 0. Idempotent: the file is replaced atomically.
#
#   mariadb-backup-grants-metrics.sh <metrics file>
# =============================================================================
set -euo pipefail

temporary_file=""

log() { echo "$*" >&2; }

cleanup() {
  if [[ -n $temporary_file ]]; then
    rm -f "$temporary_file"
  fi
}

usage() {
  log "Usage: $0 <metrics file>"
  exit 2
}

main() {
  local metrics_file success=0
  (($# == 1)) || usage
  metrics_file=$1
  trap cleanup EXIT

  if [[ ${SERVICE_RESULT:-} == success ]]; then
    success=1
  fi
  temporary_file=$(mktemp "$metrics_file.XXXXXX")
  printf 'gitops_mariadb_backup_grants_success %s\ngitops_mariadb_backup_grants_last_run_timestamp_seconds %s\n' \
    "$success" "$(date +%s)" >"$temporary_file"
  chmod 0644 "$temporary_file"
  mv "$temporary_file" "$metrics_file"
  temporary_file=""
}

main "$@"
