#!/usr/bin/env bash
# =============================================================================
# gameserver-backup.sh
# Copies the saves of a game server (LinuxGSM container) to a folder that the nightly restic run reads.
# Only the paths you name, not the game files (1-2 GB that can be downloaded again).
#
#   sudo scripts/docker/gameserver-backup.sh SERVER --path RELATIVE_PATH [--path ...] [--keep COPIES] [--metrics-file FILE] [--dry-run]
#
#   SERVER         name of the server: its folder is /srv/gameservers/SERVER and its container is called SERVER
#   --path PATH    a folder or file of the server folder that holds saves or config, relative to it (at least one)
#   --keep COPIES  how many finished copies stay (default 7)
#   --metrics-file FILE
#                  write the result of the run for the node_exporter textfile collector: the heartbeat
#                  backup_last_success_timestamp_seconds{backup="gameserver-SERVER"} (the alerts BackupTooOld and
#                  GameserverBackupNeverReported read it) and gameserver_backup_success{server} (alert
#                  GameserverBackupFailed). After an error the time of the last success stays as it was.
#                  A run that finds another one in progress writes nothing
#   --dry-run      print what would happen, change nothing
#
# No race with restic or another run:
#   - one run per server at a time (flock): a second one stops with an error
#   - the server is stopped while it is copied (it saves its world on stop), so the files are consistent;
#     it is started again on every exit, also after an error, but only if it was running before
#   - the copy goes to .tmp-<time> and is renamed to <time> when it is complete: restic only sees complete
#     copies (it excludes .tmp-*, docker/restic-backup/backup.sh)
# Every run adds a copy (it is a snapshot), the old ones are deleted down to --keep. Run by one systemd timer
# per server (Ansible role gameserver_backup, paths in gameserver_access_servers).
# =============================================================================

set -euo pipefail

readonly SERVERS_ROOT="/srv/gameservers"
readonly TARGET_ROOT="/root/docker/gameserver-backups"
readonly LOCK_DIRECTORY="/run"
readonly STOP_TIMEOUT_SECONDS=60
readonly DEFAULT_KEEP_COPIES=7
readonly COPY_NAME_PATTERN="[0-9]*T[0-9]*Z"
readonly TEMPORARY_PREFIX=".tmp-"
readonly SERVER_NAME_PATTERN="^[a-z0-9][a-z0-9-]*$"
readonly SAVE_PATH_PATTERN="^[A-Za-z0-9._][A-Za-z0-9._/-]*$"

server_name=""
save_paths=()
is_dry_run=false
metrics_file=""
has_lock=false
started_at=0
keep_copies="$DEFAULT_KEEP_COPIES"
stopped_by_script=false
temporary_copy=""

log() { echo "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
  log "Usage: $0 SERVER --path RELATIVE_PATH [--path ...] [--keep COPIES] [--metrics-file FILE] [--dry-run]"
  exit 2
}

is_valid_save_path() {
  [[ "$1" =~ $SAVE_PATH_PATTERN && "$1" != *..* ]]
}

parse_arguments() {
  [[ $# -ge 1 && "$1" =~ $SERVER_NAME_PATTERN ]] || usage
  server_name="$1"; shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --path)
        [[ $# -ge 2 ]] && is_valid_save_path "$2" || usage
        save_paths+=("$2"); shift 2 ;;
      --keep)
        [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || usage
        keep_copies="$2"; shift 2 ;;
      --metrics-file)
        [[ $# -ge 2 && "$2" == /* ]] || usage
        metrics_file="$2"; shift 2 ;;
      --dry-run) is_dry_run=true; shift ;;
      *) usage ;;
    esac
  done
  [[ ${#save_paths[@]} -gt 0 ]] || usage
}

check_requirements() {
  [[ $EUID -eq 0 ]] || die "run as root"
  command -v docker >/dev/null || die "docker is missing"
  command -v flock >/dev/null || die "flock is missing"
  [[ -d "$SERVERS_ROOT/$server_name" ]] || die "$SERVERS_ROOT/$server_name does not exist"
}

read_previous_success_time() {
  local previous=""
  if [[ -r "$metrics_file" ]]; then
    previous="$(awk '/^backup_last_success_timestamp_seconds/ {print $2}' "$metrics_file")"
  fi
  echo "${previous:-0}"
}

# print_metrics <exit status> <now> <time of the last success>
print_metrics() {
  local is_success=0
  [[ "$1" -eq 0 ]] && is_success=1
  printf 'backup_last_success_timestamp_seconds{backup="gameserver-%s"} %s\n' "$server_name" "$3"
  printf 'backup_last_duration_seconds{backup="gameserver-%s"} %s\n' "$server_name" "$(($2 - started_at))"
  printf 'gameserver_backup_success{server="%s"} %s\n' "$server_name" "$is_success"
  printf 'gameserver_backup_last_run_timestamp_seconds{server="%s"} %s\n' "$server_name" "$2"
}

# Written to a temporary file and moved, so the node_exporter never reads a half written file
write_metrics() {
  local exit_status="$1" now last_success
  now="$(date +%s)"
  last_success="$(read_previous_success_time)"
  if [[ "$exit_status" -eq 0 ]]; then
    last_success="$now"
  fi
  if ! print_metrics "$exit_status" "$now" "$last_success" > "$metrics_file.tmp" || ! mv "$metrics_file.tmp" "$metrics_file"; then
    log "WARNING: writing the metrics to $metrics_file failed"
  fi
}

# Starts the server again if this script stopped it, removes an unfinished copy and reports the result
cleanup() {
  local exit_status=$?
  if [[ -n "$temporary_copy" && -d "$temporary_copy" ]]; then
    rm -rf "$temporary_copy"
  fi
  if [[ "$stopped_by_script" == true ]]; then
    log "Starting $server_name"
    docker start "$server_name" >/dev/null || log "ERROR: $server_name did not start, start it by hand"
  fi
  if [[ -n "$metrics_file" && "$has_lock" == true ]]; then
    write_metrics "$exit_status"
  fi
}

acquire_lock() {
  exec 9>"$LOCK_DIRECTORY/gameserver-backup-$server_name.lock"
  flock --nonblock 9 || die "another run for $server_name is in progress"
  has_lock=true
  started_at="$(date +%s)"
}

# Unfinished copies of a run that was killed: the lock guarantees that nobody is writing them
remove_stale_copies() {
  find "$1" -mindepth 1 -maxdepth 1 -type d -name "${TEMPORARY_PREFIX}*" -exec rm -rf {} +
}

stop_server() {
  local running
  running="$(docker inspect --format '{{.State.Running}}' "$server_name")"
  if [[ "$running" == true ]]; then
    log "Stopping $server_name (it saves its world on stop)"
    docker stop --time "$STOP_TIMEOUT_SECONDS" "$server_name" >/dev/null
    stopped_by_script=true
  else
    log "$server_name is not running, copying as it is"
  fi
}

# The server is down only while it is copied. The trap starts it too if the copy fails
start_server() {
  if [[ "$stopped_by_script" == true ]]; then
    log "Starting $server_name"
    docker start "$server_name" >/dev/null
    stopped_by_script=false
  fi
}

copy_saves() {
  mkdir -p "$temporary_copy"
  (cd "$SERVERS_ROOT/$server_name" && cp -a --parents "${save_paths[@]}" "$temporary_copy")
}

delete_old_copies() {
  find "$1" -mindepth 1 -maxdepth 1 -type d -name "$COPY_NAME_PATTERN" -print0 \
    | sort -z | head -z -n "-$keep_copies" | xargs -0 --no-run-if-empty rm -rf
}

print_plan() {
  log "Dry run, nothing is changed:"
  log "  stop $server_name (timeout ${STOP_TIMEOUT_SECONDS}s), copy ${save_paths[*]} from $SERVERS_ROOT/$server_name to $TARGET_ROOT/$server_name, start it again"
  log "  keep the newest $keep_copies copies"
}

run_backup() {
  local target timestamp
  target="$TARGET_ROOT/$server_name"
  timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
  temporary_copy="$target/${TEMPORARY_PREFIX}${timestamp}"
  install -d -m 700 "$TARGET_ROOT" "$target"
  acquire_lock
  remove_stale_copies "$target"
  stop_server
  copy_saves
  start_server
  mv "$temporary_copy" "$target/$timestamp"
  temporary_copy=""
  delete_old_copies "$target"
  log "Copy $timestamp of $server_name done"
}

main() {
  parse_arguments "$@"
  check_requirements
  trap cleanup EXIT
  if [[ "$is_dry_run" == true ]]; then
    print_plan
  else
    run_backup
  fi
}

main "$@"
