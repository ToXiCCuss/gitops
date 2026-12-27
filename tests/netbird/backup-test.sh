#!/usr/bin/env bash
# backup.sh and restore.sh of kubernetes/infra/kubectl/kube-netbird-backup.yaml with the real NetBird server and a local RustFS:
# a backup while the server writes, the way back into an empty volume, and every case in which the server must not start empty.
# Needs Docker, openssl and python with PyYAML.
# Usage: backup-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly RUSTFS="gitops-test-netbird-rustfs"
readonly SERVER="gitops-test-netbird-server"
readonly CLIENT="gitops-test-netbird-client"
readonly STORAGE_IMAGE="gitops-test-storage-client"
readonly DATA_VOLUME="gitops-test-netbird-data"
readonly ACCESS_KEY="testroot"
readonly SECRET_KEY="only-for-this-test"
readonly REPOSITORY="s3:http://$RUSTFS:9000/netbird/restic"
readonly OWNER='{"email":"owner@example.com","name":"owner","password":"Owner-12345","create_pat":true}'
readonly WRITES=60

SCRIPT_DIRECTORY=$(mktemp -d)
ENCRYPTION_KEY=$(openssl rand -base64 32)
ACCESS_TOKEN=""

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# manifest_image <file> <image name without tag>
manifest_image() { sed -n "s#^ *image: \($2:.*\)\$#\1#p" "$REPOSITORY_ROOT/kubernetes/$1" | head -1; }

clean_up() {
  remove_containers
  docker volume rm "$DATA_VOLUME" >/dev/null 2>&1 || true
  rm -rf "$SCRIPT_DIRECTORY"
}

extract_scripts() {
  python -I -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if d["kind"] == "ConfigMap":
        for name, text in d["data"].items():
            open(sys.argv[2] + "/" + name, "w", encoding="utf-8", newline="\n").write(text)' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-netbird-backup.yaml")" "$(native_path "$SCRIPT_DIRECTORY")"
}

write_server_config() {
  python -I -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if d["kind"] == "ConfigMap":
        open(sys.argv[2] + "/config.yaml", "w", encoding="utf-8", newline="\n").write(d["data"]["config.yaml"])' \
    "$(native_path "$REPOSITORY_ROOT/kubernetes/infra/kubectl/kube-netbird-server.yaml")" "$(native_path "$SCRIPT_DIRECTORY")"
}

in_client() { docker exec -i "$CLIENT" sh -euc "$1"; }

start_services() {
  docker build -q -t "$STORAGE_IMAGE" - <"$REPOSITORY_ROOT/tests/storage/client.Dockerfile" >/dev/null
  start_network gitops-test-netbird
  trap clean_up EXIT
  CONTAINERS+=("$RUSTFS" "$SERVER" "$CLIENT")
  docker volume create "$DATA_VOLUME" >/dev/null
  docker run -d --name "$RUSTFS" --network "$TEST_NETWORK" -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 \
    -e RUSTFS_ACCESS_KEY="$ACCESS_KEY" -e RUSTFS_SECRET_KEY="$SECRET_KEY" --tmpfs /data:uid=10001,gid=10001 \
    "$(manifest_image storage/kubectl/kube-rustfs.yaml rustfs/rustfs)" >/dev/null
  docker run -d --init --name "$CLIENT" --network "$TEST_NETWORK" "${restic_environment[@]}" "$STORAGE_IMAGE" sleep infinity >/dev/null
  # shellcheck disable=SC2016 # the variables belong to the container
  in_client 'export RCLONE_CONFIG_S3_TYPE=s3 RCLONE_CONFIG_S3_PROVIDER=Other RCLONE_CONFIG_S3_ENV_AUTH=true RCLONE_CONFIG_S3_ENDPOINT=http://'"$RUSTFS"':9000
    for attempt in $(seq 1 60); do rclone lsf S3: >/dev/null 2>&1 && break; sleep 1; done
    rclone mkdir S3:netbird'
}

start_server() {
  docker rm -f "$SERVER" >/dev/null 2>&1 || true
  docker create --name "$SERVER" --network "$TEST_NETWORK" -v "$DATA_VOLUME:/var/lib/netbird" -e NB_AUTH_SECRET=only-for-this-test \
    -e NB_STORE_ENCRYPTION_KEY="$ENCRYPTION_KEY" -e NB_IDP_SESSION_COOKIE_ENCRYPTION_KEY=0123456789abcdef0123456789abcdef \
    -e NB_SETUP_PAT_ENABLED=true "$(manifest_image infra/kubectl/kube-netbird-server.yaml netbirdio/netbird-server)" >/dev/null
  docker cp -q "$(native_path "$SCRIPT_DIRECTORY/config.yaml")" "$SERVER:/etc/netbird/config.yaml" 2>/dev/null ||
    { docker cp -q "$(native_path "$SCRIPT_DIRECTORY/etc")" "$SERVER:/etc/netbird"; }
  docker start "$SERVER" >/dev/null
  # shellcheck disable=SC2016
  in_client 'for attempt in $(seq 1 60); do curl -fsS http://'"$SERVER"'/api/instance >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'
}

api() {
  local path=$1
  shift
  docker exec -i "$CLIENT" curl -sS -m 20 -H "Authorization: Token $ACCESS_TOKEN" -H 'Content-Type: application/json' "$@" "http://$SERVER$path"
}

setup_key() { echo "{\"name\":\"$1\",\"type\":\"reusable\",\"expires_in\":86400,\"auto_groups\":[],\"usage_limit\":0}"; }

# run_backup: with the image and the script of the CronJob
run_backup() {
  docker run --rm --network "$TEST_NETWORK" "${restic_environment[@]}" -v "$DATA_VOLUME:/data" \
    -v "$(native_path "$SCRIPT_DIRECTORY"):/scripts:ro" "$(manifest_image infra/kubectl/kube-netbird-backup.yaml alpine)" sh /scripts/backup.sh 2>&1
}

# run_restore [docker option]...: with the image and the script of the init container
run_restore() {
  docker run --rm "$@" "${restic_environment[@]}" -e RESTORE_SNAPSHOT="${RESTORE_SNAPSHOT:-latest}" -v "$DATA_VOLUME:/data" \
    -v "$(native_path "$SCRIPT_DIRECTORY"):/scripts:ro" --entrypoint sh \
    "$(manifest_image infra/kubectl/kube-netbird-server.yaml restic/restic)" /scripts/restore.sh 2>&1
}

volume_files() { docker run --rm -v "$DATA_VOLUME:/data" --entrypoint sh "$STORAGE_IMAGE" -c 'cd /data && find . -type f -exec md5sum {} + | sort -k2'; }
empty_volume() { docker run --rm -v "$DATA_VOLUME:/data" --entrypoint sh "$STORAGE_IMAGE" -c 'find /data -mindepth 1 -delete'; }

test_missing_repository() {
  local status=0
  run_backup >/dev/null || status=$?
  assert_equals "a missing repository fails the backup" 1 "$((status != 0))"
  assert_equals "and is not created" 1 "$(in_client 'restic cat config >/dev/null 2>&1 && echo 0 || echo 1')"
}

test_first_start() {
  local output status=0
  in_client 'restic -q init'
  run_restore --network "$TEST_NETWORK" >/dev/null || status=$?
  assert_equals "a repository without a snapshot (RustFS is still being filled) stops the server" 1 "$((status != 0))"
  status=0
  output=$(RESTORE_SNAPSHOT=none run_restore --network none) || status=$?
  assert_equals "only the value none lets the server start empty" 0 "$status"
  assert_contains "and says so" "starts empty" "$output"
}

create_content() {
  local answer
  answer=$(api /api/setup -X POST -d "$OWNER")
  ACCESS_TOKEN=$(sed -n 's/.*"personal_access_token":"\([^"]*\)".*/\1/p' <<<"$answer")
  [[ -n $ACCESS_TOKEN ]] || { log "no token: $answer"; exit 1; }
  api /api/setup-keys -X POST -d "$(setup_key before-the-backup)" >/dev/null
}

test_backup_while_writing() {
  local output status=0 answers="$SCRIPT_DIRECTORY/writes" writer number
  for ((number = 1; number <= WRITES; number++)); do
    api /api/setup-keys -X POST -d "$(setup_key "write-$number")" -o /dev/null -w '%{http_code}\n'
  done >"$answers" &
  writer=$!
  output=$(run_backup) || status=$?
  wait "$writer"
  assert_equals "the backup succeeds while the server writes" 0 "$status"
  ((status == 0)) || log "$output"
  assert_equals "no write failed" "$WRITES" "$(grep -c '^200$' "$answers")"
  assert_not_contains "the server never waited in vain" "database is locked" "$(docker logs "$SERVER" 2>&1)"
  output=$(in_client 'restic ls latest --tag netbird')
  assert_contains "the store is in the snapshot" /store.db "$output"
  assert_contains "the logins too" /idp.db "$output"
  assert_not_contains "the location data is not" GeoLite "$output"
}

test_restore() {
  local output status=0 before
  docker rm -f "$SERVER" >/dev/null
  before=$(volume_files)
  run_restore --network none >/dev/null || status=$?
  assert_equals "a filled volume needs no network" 0 "$status"
  assert_equals "and stays as it is" "$before" "$(volume_files)"

  empty_volume
  # What an aborted restore leaves
  docker run --rm -v "$DATA_VOLUME:/data" --entrypoint sh "$STORAGE_IMAGE" -c 'mkdir /data/.restore; echo half >/data/.restore/store.db'
  status=0
  output=$(run_restore --network "$TEST_NETWORK") || status=$?
  assert_equals "an empty volume is filled" 0 "$status"
  ((status == 0)) || log "$output"
  start_server
  output=$(api /api/users)
  assert_contains "the owner is back, with the old token" "owner@example.com" "$output"
  assert_contains "the setup key too" "before-the-backup" "$(api /api/setup-keys)"
  assert_contains "nobody can claim the server" '"setup_required":false' "$(api /api/instance)"
}

test_storage_is_down() {
  local status=0
  docker rm -f "$SERVER" >/dev/null
  empty_volume
  docker stop -t 1 "$RUSTFS" >/dev/null
  run_restore --network "$TEST_NETWORK" >/dev/null || status=$?
  assert_equals "without RustFS the server does not start empty" 1 "$((status != 0))"
  assert_equals "the volume stays empty" "" "$(volume_files)"
}

main() {
  restic_environment=(-e RESTIC_REPOSITORY="$REPOSITORY" -e RESTIC_PASSWORD=netbird-test
    -e AWS_ACCESS_KEY_ID="$ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$SECRET_KEY")
  readonly restic_environment
  extract_scripts
  write_server_config
  mkdir -p "$SCRIPT_DIRECTORY/etc" && cp "$SCRIPT_DIRECTORY/config.yaml" "$SCRIPT_DIRECTORY/etc/"
  start_services
  test_missing_repository
  test_first_start
  start_server
  create_content
  test_backup_while_writing
  test_restore
  test_storage_is_down
  finish_tests
}

main "$@"
