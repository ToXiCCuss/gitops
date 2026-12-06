#!/usr/bin/env bash
# shellcheck disable=SC2034 # PRUNE, PULL and DECLARED_FILE are read by the sourcing script
# Sourced by apply_declared.sh of scripts/postgresql and scripts/mariadb: the options, the git pull of the timer with
# the new start, the steps of lib/, the confirmation of --prune and the metrics of the run.
#
# The sourcing script sets DBMS (postgresql or mariadb: the label dbms of the metrics), SCRIPT_DIR, REPOSITORY_DIR and
# DECLARED_FILE, and defines usage(). database-common.sh is sourced before (log, die, parse_options).

# --pull tries the git pull this often, with this pause in between (the unit allows 15 minutes)
readonly PULL_ATTEMPTS=4
readonly PULL_RETRY_SECONDS=30

PRUNE=false
PULL=false
# The arguments without --pull, for the new start after the pull
RESTART_ARGUMENTS=()
METRICS_FILE=""

parse_arguments() {
  local remaining=()
  while (($# > 0)); do
    case $1 in
    --prune) PRUNE=true ;;
    --pull) PULL=true ;;
    --file)
      (($# >= 2)) || usage
      DECLARED_FILE=$2
      RESTART_ARGUMENTS+=("$1" "$2")
      shift
      ;;
    --metrics-file)
      (($# >= 2)) || usage
      METRICS_FILE=$2
      RESTART_ARGUMENTS+=("$1" "$2")
      shift
      ;;
    *) remaining+=("$1") ;;
    esac
    if [[ $1 == --prune ]]; then
      RESTART_ARGUMENTS+=("$1")
    fi
    shift
  done
  parse_options "${remaining[@]}"
  ((${#POSITIONAL[@]} == 0)) || usage
  if [[ $DRY_RUN == true ]]; then
    RESTART_ARGUMENTS+=(--dry-run)
  fi
}

# run_step <function of lib/> <argument>...: the function sees DRY_RUN of this run. Its stdin is closed because the
# callers read their lists from stdin, a step that read it would eat the rest of the list. Call it as a plain command,
# never in if, while, && or ||: there bash ignores set -e also inside the function, and a failed step would go on.
run_step() {
  local step=$1
  shift
  "$step" "$@" </dev/null
}

# A deletion needs a person at a terminal, so no timer or pipe can ever prune a database. The answer is read from
# /dev/tty because stdin of the loop that calls this holds the list of databases.
confirm_deletion() {
  local answer=""
  if [[ $DRY_RUN == false ]]; then
    read -r -p "Delete the database $1 and all its data for good? Type its name to confirm: " answer </dev/tty ||
      die "--prune asks for a confirmation and needs a terminal"
    [[ $answer == "$1" ]] || die "not confirmed, the database $1 is kept"
  fi
}

# The checkout of the host is brought up to date before the file is read, so a merge to master reaches the server.
# A short outage of DNS or GitHub is repeated, so it does not end in a failed run (and an alert) until the next hour.
pull_repository() {
  local attempt=1 is_pulled=false
  while [[ $is_pulled == false && $attempt -le $PULL_ATTEMPTS ]]; do
    if git -C "$REPOSITORY_DIR" pull --ff-only >&2; then
      is_pulled=true
    else
      log "git pull failed (attempt $attempt of $PULL_ATTEMPTS)"
      if ((attempt < PULL_ATTEMPTS)); then
        sleep "$PULL_RETRY_SECONDS"
      fi
      attempt=$((attempt + 1))
    fi
  done
  [[ $is_pulled == true ]] ||
    die "git pull failed $PULL_ATTEMPTS times (network, local changes or a diverged branch?), nothing is applied"
}

# The functions of lib/ were sourced before the pull: start again, so the pulled file meets the pulled code
pull_and_start_again() {
  pull_repository
  log "pulled, starting again with the pulled version"
  exec "$SCRIPT_DIR/apply_declared.sh" "${RESTART_ARGUMENTS[@]}"
}

# The time of the last successful run from the previous metrics file, 0 if there is none (also read from a file
# of the time before the label dbms)
previous_success_time() {
  local previous
  previous=$(sed -n 's/^gitops_databases_last_success_timestamp_seconds\({[^}]*}\)\{0,1\} //p' "$METRICS_FILE" 2>/dev/null | head -n 1) || true
  echo "${previous:-0}"
}

# render_metrics <exit status of the run>: the result in the format of the textfile collector. A failed run keeps the
# time of the last success, Prometheus alerts when it gets too old. The label dbms keeps the files of the two
# timers apart (the same metric from two files without it is an error of the collector)
render_metrics() {
  local now last_success apply_success=0 revision label="dbms=\"$DBMS\""
  now=$(date +%s)
  last_success=$(previous_success_time)
  if (($1 == 0)); then
    apply_success=1
    last_success=$now
  fi
  revision=$(git -C "$REPOSITORY_DIR" rev-parse --short HEAD 2>/dev/null) || revision="unknown"
  printf 'gitops_databases_apply_success{%s} %s\ngitops_databases_last_run_timestamp_seconds{%s} %s\n' "$label" "$apply_success" "$label" "$now"
  printf 'gitops_databases_last_success_timestamp_seconds{%s} %s\ngitops_databases_revision_info{%s,revision="%s"} 1\n' "$label" "$last_success" "$label" "$revision"
}

# Runs when the script ends, whatever the reason. Written to a temporary file and moved, so the node_exporter never
# reads a half written file.
write_metrics() {
  local exit_status=$?
  if ! render_metrics "$exit_status" >"$METRICS_FILE.tmp" || ! mv "$METRICS_FILE.tmp" "$METRICS_FILE"; then
    log "Writing the metrics to $METRICS_FILE failed"
  fi
}

# start_apply "$@": the help, the options, the metrics of the run (not for a dry run) and with --pull the new start
start_apply() {
  handle_help_request "$@"
  parse_arguments "$@"
  if [[ -n $METRICS_FILE && $DRY_RUN == false ]]; then
    trap write_metrics EXIT
  fi
}
