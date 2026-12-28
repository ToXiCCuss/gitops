#!/usr/bin/env bash
# backup.sh and restore.sh of kubernetes/cicd/kubectl/forgejo-backup.yaml with a real PostgreSQL and RustFS: the way there and
# back, and that Forgejo runs again after every failed backup. There is no cluster: kubectl only notes its calls, and one test
# checks with the real one that it asks the API server of the cluster.
# Needs Docker and python with PyYAML. Usage: forgejo-backup-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly RUSTFS="gitops-test-forgejo-rustfs"
readonly DATABASE="gitops-test-forgejo-postgresql"
readonly JOB="gitops-test-forgejo-job"
readonly CLIENT="gitops-test-forgejo-client"
readonly STORAGE_IMAGE="gitops-test-storage-client"
readonly JOB_IMAGE="gitops-test-forgejo-job"
readonly DATA_VOLUME="gitops-test-forgejo-data"
readonly ACCESS_KEY="testroot"
readonly SECRET_KEY="only-for-this-test"
readonly MANIFEST="cicd/kubectl/forgejo-backup.yaml"
readonly STOP="scale deployment forgejo --replicas=0"
readonly START="scale deployment forgejo --replicas=1"
# Kubernetes kills a stopped pod after 30 s
readonly GRACE_SECONDS=10

SCRIPT_DIRECTORY=$(mktemp -d)

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# manifest_image <file> <image name without tag>
manifest_image() { sed -n "s#^ *image: \($2:.*\)\$#\1#p" "$REPOSITORY_ROOT/kubernetes/$1" | head -1; }

clean_up() {
  docker rm -f "$JOB" >/dev/null 2>&1 || true
  remove_containers
  docker volume rm "$DATA_VOLUME" >/dev/null 2>&1 || true
  rm -rf "$SCRIPT_DIRECTORY"
}

extract_scripts() {
  mkdir -p "$SCRIPT_DIRECTORY"/{scripts,stubs,calls}
  python -I -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if d["kind"] == "ConfigMap":
        for name, text in d["data"].items():
            open(sys.argv[2] + "/" + name, "w", encoding="utf-8", newline="\n").write(text)' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/$MANIFEST")" "$(native_path "$SCRIPT_DIRECTORY/scripts")"
  # shellcheck disable=SC2016 # the variables belong to the container
  # The image has the packages already
  printf '#!/bin/sh\n' >"$SCRIPT_DIRECTORY/stubs/apk"
  # shellcheck disable=SC2016
  printf '#!/bin/sh\necho "$*" >>/calls/kubectl\n[ "$1" != get ] || echo pod/forgejo\n' >"$SCRIPT_DIRECTORY/stubs/kubectl"
  chmod +x "$SCRIPT_DIRECTORY"/stubs/*
}

build_images() {
  docker build -q -t "$STORAGE_IMAGE" - <"$REPOSITORY_ROOT/tests/storage/client.Dockerfile" >/dev/null &
  printf 'FROM %s\nRUN apk add --no-cache restic postgresql-client kubectl\n' "$(manifest_image "$MANIFEST" alpine)" | docker build -q -t "$JOB_IMAGE" - >/dev/null &
  wait
}

database() { docker exec -i "$DATABASE" psql -qAt -v ON_ERROR_STOP=1 -U "${2:-postgres}" -d forgejo -c "$1"; }

start_services() {
  start_network gitops-test-forgejo
  trap clean_up EXIT
  CONTAINERS+=("$RUSTFS" "$DATABASE" "$CLIENT")
  docker volume create "$DATA_VOLUME" >/dev/null
  docker run -d --name "$RUSTFS" --network "$TEST_NETWORK" -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 \
    -e RUSTFS_ACCESS_KEY="$ACCESS_KEY" -e RUSTFS_SECRET_KEY="$SECRET_KEY" --tmpfs /data:uid=10001,gid=10001 \
    "$(manifest_image storage/kubectl/kube-rustfs.yaml rustfs/rustfs)" >/dev/null
  docker run -d --name "$DATABASE" --network "$TEST_NETWORK" -e POSTGRES_PASSWORD="$SECRET_KEY" --tmpfs /var/lib/postgresql postgres:18-alpine >/dev/null
  docker run -d --init --name "$CLIENT" --network "$TEST_NETWORK" "${job_environment[@]}" "$STORAGE_IMAGE" sleep infinity >/dev/null
  # shellcheck disable=SC2016 # the variables belong to the container
  docker exec "$CLIENT" sh -euc 'export RCLONE_CONFIG_S3_TYPE=s3 RCLONE_CONFIG_S3_PROVIDER=Other RCLONE_CONFIG_S3_ENV_AUTH=true RCLONE_CONFIG_S3_ENDPOINT=http://'"$RUSTFS"':9000
    for attempt in $(seq 1 60); do rclone lsf S3: >/dev/null 2>&1 && break; sleep 1; done
    rclone mkdir S3:forgejo'
}

# The role model of databases/postgresql.yaml: the login works as the role that owns everything
create_content() {
  local attempt
  for ((attempt = 1; attempt <= START_ATTEMPTS; attempt++)); do
    # Over TCP: the first server of the image, which only prepares the data, has no port
    docker exec "$DATABASE" pg_isready -q -h 127.0.0.1 && break
    sleep 1
  done
  docker exec -i "$DATABASE" psql -q -v ON_ERROR_STOP=1 -U postgres >/dev/null <<SQL
CREATE ROLE forgejo_role_owner;
CREATE ROLE forgejo_owner LOGIN PASSWORD '$SECRET_KEY' IN ROLE forgejo_role_owner;
ALTER ROLE forgejo_owner SET role = forgejo_role_owner;
CREATE DATABASE forgejo OWNER forgejo_role_owner;
\c forgejo
ALTER SCHEMA public OWNER TO forgejo_role_owner;
SET ROLE forgejo_role_owner;
CREATE TABLE repository (id int PRIMARY KEY, name text);
INSERT INTO repository VALUES (1, 'before the backup');
SQL
  in_volume 'mkdir -p /data/git; echo "before the backup" >/data/git/HEAD'
}

in_volume() { docker run --rm -v "$DATA_VOLUME:/data" "$JOB_IMAGE" sh -euc "$1"; }

# start_job <script> [docker option]...: with the image and the script of the CronJob
start_job() {
  local script=$1
  shift
  docker rm -f "$JOB" >/dev/null 2>&1 || true
  rm -f "$SCRIPT_DIRECTORY/calls/kubectl"
  docker run -d --name "$JOB" --network "$TEST_NETWORK" "${job_environment[@]}" --tmpfs /dump --tmpfs /cache -v "$DATA_VOLUME:/data" \
    -v "$(native_path "$SCRIPT_DIRECTORY/scripts"):/scripts:ro" -v "$(native_path "$SCRIPT_DIRECTORY/stubs"):/stubs:ro" \
    -v "$(native_path "$SCRIPT_DIRECTORY/calls"):/calls" -e PATH=/broken:/stubs:/usr/local/bin:/usr/bin:/bin "$@" "$JOB_IMAGE" \
    sh "/scripts/$script" >/dev/null
}

# run_job <script> [docker option]...: prints its exit code
run_job() {
  start_job "$@"
  docker wait "$JOB"
}

# replace_command <name> <shell command>: writes a folder for /broken in which the program does something else
replace_command() {
  mkdir -p "$SCRIPT_DIRECTORY/$1"
  printf '#!/bin/sh\n%s\n' "$2" >"$SCRIPT_DIRECTORY/$1/$1"
  chmod +x "$SCRIPT_DIRECTORY/$1/$1"
}

broken() { echo "$(native_path "$SCRIPT_DIRECTORY/$1"):/broken:ro"; }

calls() { grep '^scale' "$SCRIPT_DIRECTORY/calls/kubectl" 2>/dev/null | xargs -d '\n' || true; }

snapshots() { docker exec "$CLIENT" restic snapshots --json | python -I -c 'import json, sys; print(len(json.load(sys.stdin)))' | tr -d '\r'; }

# Some options make kubectl ignore the service account of the pod and ask localhost:8080. Nothing listens on the address
# here, so the error names the server that was asked
test_real_kubectl() {
  local call output
  for call in stop_forgejo start_forgejo; do
    # shellcheck disable=SC2016 # the variables belong to the container
    output=$(docker run --rm --init -v "$(native_path "$SCRIPT_DIRECTORY/scripts"):/scripts:ro" -e KUBERNETES_SERVICE_HOST=127.0.0.9 \
      -e KUBERNETES_SERVICE_PORT=443 "$JOB_IMAGE" sh -c 'account=/var/run/secrets/kubernetes.io/serviceaccount
        mkdir -p "$account"; echo token >"$account/token"; echo forgejo >"$account/namespace"
        timeout 4 sh -euc ". /scripts/common.sh; $1"' sh "$call" 2>&1 || true)
    assert_contains "$call asks the API server of the cluster" "server 127.0.0.9:443 was refused" "$output"
  done
}

test_missing_repository() {
  assert_equals "a missing repository fails the backup" 1 "$(($(run_job backup.sh) != 0))"
  assert_equals "Forgejo is not stopped for that" "" "$(calls)"
  assert_equals "and no new repository is created" 1 "$(docker exec "$CLIENT" sh -c 'restic cat config >/dev/null 2>&1 && echo 0 || echo 1')"
}

test_backup() {
  docker exec "$CLIENT" restic -q init
  assert_equals "the backup succeeds" 0 "$(run_job backup.sh)"
  assert_equals "Forgejo is stopped and started" "$STOP $START" "$(calls)"
  assert_equals "there is one snapshot" 1 "$(snapshots)"
}

test_failed_backup() {
  replace_command pg_dump "exit 1"
  assert_equals "a failed dump fails the backup" 1 "$(($(run_job backup.sh -v "$(broken pg_dump)") != 0))"
  assert_equals "and Forgejo is started again" "$STOP $START" "$(calls)"
}

# The API server may not answer for a moment, for example while a disk stands still
test_start_fails_twice() {
  # shellcheck disable=SC2016 # the variables belong to the container
  replace_command kubectl 'echo "$*" >>/calls/kubectl
[ "$1" != get ] || echo pod/forgejo
case "$*" in *replicas=1*) [ "$(grep -c replicas=1 /calls/kubectl)" -gt 2 ] ;; esac'
  assert_equals "a start that fails twice does not fail the backup" 0 "$(run_job backup.sh -v "$(broken kubectl)")"
  assert_equals "it is tried until it works" "$STOP $START $START $START" "$(calls)"
}

# check_stopped_backup <phase> <program> <command that hangs> <expected calls>: activeDeadlineSeconds, a drained node or a
# deleted job end the pod with TERM. The shell must not wait for the running program
check_stopped_backup() {
  replace_command "$2" "$3"
  start_job backup.sh -v "$(broken "$2")"
  sleep 4
  docker stop -t "$GRACE_SECONDS" "$JOB" >/dev/null
  assert_equals "a backup that is stopped during $1 leaves Forgejo running" "$4" "$(calls)"
}

test_stopped_backup() {
  check_stopped_backup "the installation" apk "sleep 8" ""
  # shellcheck disable=SC2016 # the variables belong to the container
  check_stopped_backup "the stop of Forgejo" kubectl 'echo "$*" >>/calls/kubectl; case $1 in get) echo pod/forgejo ;; wait) sleep 60 ;; esac' "$STOP $START"
  check_stopped_backup "the dump" pg_dump "sleep 60" "$STOP $START"
  # shellcheck disable=SC2016
  check_stopped_backup "the upload" restic '[ "$1" != backup ] || sleep 60; exec /usr/bin/restic "$@"' "$STOP $START"
}

change_content() {
  database "SET ROLE forgejo_role_owner; UPDATE repository SET name = 'after the backup'; CREATE TABLE added (id int)" >/dev/null
  in_volume 'echo "after the backup" >/data/git/HEAD; echo new >/data/new'
}

# shellcheck disable=SC2016 # the variables belong to the container
assert_restored() {
  assert_equals "$1: the database is back" "before the backup" "$(database 'SELECT name FROM repository')"
  assert_equals "$1: the volume too, without the newer file" "./git/HEAD before the backup" "$(in_volume 'cd /data; for file in $(find . -type f); do echo "$file $(cat "$file")"; done')"
  assert_equals "$1: everything belongs to the role" "forgejo_role_owner" "$(database "SELECT DISTINCT tableowner FROM pg_tables WHERE tablename = 'repository'")"
}

test_unknown_snapshot() {
  assert_equals "an unknown snapshot fails the restore" 1 "$(($(run_job restore.sh -e SNAPSHOT=0000dead) != 0))"
  assert_equals "Forgejo is not stopped for that" "" "$(calls)"
  assert_equals "and its data stays" "after the backup" "$(in_volume 'cat /data/git/HEAD')"
  assert_contains "the log lists the snapshots there are" "1 snapshots" "$(docker logs "$JOB" 2>&1)"
}

# The nightly backup must not start a half restored Forgejo, and not become the newest snapshot
test_backup_after_failed_restore() {
  local before
  before=$(snapshots)
  assert_equals "after a failed restore the backup fails" 1 "$(($(run_job backup.sh) != 0))"
  assert_equals "and does not start Forgejo" "" "$(calls)"
  assert_equals "and stores nothing" "$before" "$(snapshots)"
}

test_restore() {
  replace_command psql "exit 1"
  assert_equals "a failed restore fails" 1 "$(($(run_job restore.sh -v "$(broken psql)") != 0))"
  assert_equals "and leaves Forgejo stopped" "$STOP" "$(calls)"
  test_backup_after_failed_restore
  assert_equals "a second restore succeeds" 0 "$(run_job restore.sh)"
  assert_equals "and starts Forgejo" "$STOP $START" "$(calls)"
  assert_restored "restore"
  assert_equals "the next backup works again" 0 "$(run_job backup.sh)"
}

main() {
  job_environment=(-e RESTIC_REPOSITORY="s3:http://$RUSTFS:9000/forgejo/restic" -e RESTIC_PASSWORD=forgejo-test -e RESTIC_CACHE_DIR=/cache
    -e AWS_ACCESS_KEY_ID="$ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$SECRET_KEY"
    -e PGHOST="$DATABASE" -e PGDATABASE=forgejo -e PGUSER=forgejo_owner -e PGPASSWORD="$SECRET_KEY")
  readonly job_environment
  extract_scripts
  build_images
  start_services
  create_content
  test_real_kubectl
  test_missing_repository
  test_backup
  test_failed_backup
  change_content
  test_unknown_snapshot
  test_restore
  test_start_fails_twice
  test_stopped_backup
  finish_tests
}

main "$@"
