#!/usr/bin/env bash
# Every CronJob that clones this repository gets over a connection that stands still: the clone is ended and tried again.
# Runs the command of each manifest with a git that hangs. Needs Docker and python with PyYAML. Usage: clone-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly CLIENT="gitops-test-clone"
readonly TEST_LIMIT_SECONDS=15

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

manifests() { (cd "$REPOSITORY_ROOT" && grep -rl "git clone" kubernetes --include='*.yaml' | grep -v '^kubernetes/parked/'); }

# print_command <manifest>: the shell script of the job, with a short time limit and a work folder of its own
print_command() {
  python -I -c 'import re, sys, yaml
sys.stdout.reconfigure(newline="\n")
job = next(o for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if o and o["kind"] == "CronJob")
script = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["args"][0]
print(re.sub(r"timeout \d+", "timeout 1", script).replace("/work/", sys.argv[2] + "/"))' "$(native_path "$REPOSITORY_ROOT/$1")" "$2"
}

# git hangs as often as the file "hangs" says, then the clone holds scripts that only report that they run
install_stubs() {
  docker exec -i "$CLIENT" sh -c 'mkdir -p /stubs && cat >/stubs/git && printf "#!/bin/sh\n" >/stubs/apk && chmod +x /stubs/*' <<'STUB'
#!/bin/sh
if [ "$1" = clone ]; then
  for target in "$@"; do :; done
  [ ! -e "$target" ] || { echo "$target exists" >&2; exit 128; }
  mkdir -p "$target"
  echo clone >>"$HOME/clones"
  [ "$(wc -l <"$HOME/clones")" -gt "$(cat "$HOME/hangs")" ] || exec sleep 25
  for script in postgresql/apply_declared postgresql/backup_databases postgresql/restore_databases storage/check_repositories \
    storage/offsite_sync storage/restore_buckets storage/setup_rustfs; do
    mkdir -p "$target/scripts/${script%/*}"
    printf '#!/bin/sh\necho "the script runs"\n' >"$target/scripts/$script.sh"
    chmod +x "$target/scripts/$script.sh"
  done
fi
STUB
}

# run_job_command <manifest> <number of clones that hang>
run_job_command() {
  local folder
  folder="/jobs/$(basename "$1" .yaml)-$2"
  print_command "$1" "$folder" | docker exec -i "$CLIENT" sh -c "mkdir -p $folder && cat >$folder/job.sh && echo $2 >$folder/hangs"
  docker exec -e HOME="$folder" -e PATH="/stubs:/usr/local/bin:/usr/bin:/bin" -e GIT_BRANCH=master -e GIT_REPOSITORY=test "$CLIENT" \
    timeout "$TEST_LIMIT_SECONDS" sh "$folder/job.sh" 2>&1
}

check_manifest() {
  local output status=0
  output=$(run_job_command "$1" 2) || status=$?
  assert_equals "$1: gets over two clones that hang" 0 "$status"
  assert_contains "$1: then runs its script" "the script runs" "$output"
  status=0
  output=$(run_job_command "$1" 9) || status=$?
  assert_equals "$1: fails when every clone hangs, and not by the limit of the test" "failed" "$( ((status == 0 || status == 124 || status == 143)) || echo failed)"
  ((FAILURES == 0))
}

main() {
  local manifest checks=() failed=0
  CONTAINERS+=("$CLIENT")
  trap remove_containers EXIT
  docker run -d --init --name "$CLIENT" alpine:3.25 sleep infinity >/dev/null
  install_stubs
  for manifest in $(manifests); do
    check_manifest "$manifest" &
    checks+=($!)
  done
  for manifest in "${checks[@]}"; do wait "$manifest" || failed=1; done
  pass_or_fail "all ${#checks[@]} jobs" "$failed"
  finish_tests
}

main "$@"
