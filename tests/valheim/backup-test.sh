#!/usr/bin/env bash
# The scripts of kubernetes/games/kubectl with a local RustFS: the server waits for its world, backup.sh stores the copies that the
# real image makes, refuses old and incomplete ones, and a snapshot brings the world back.
# The game itself does not run here, the world is a few files in the layout of Valheim 1.0.
# Needs Docker and python with PyYAML. Usage: backup-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly RUSTFS="gitops-test-valheim-rustfs"
readonly CLIENT="gitops-test-valheim-client"
readonly WAITER="gitops-test-valheim-wait"
readonly STORAGE_IMAGE="gitops-test-storage-client"
readonly CONFIG_VOLUME="gitops-test-valheim-backup-config"
readonly ACCESS_KEY="testroot"
readonly SECRET_KEY="only-for-this-test"
readonly REPOSITORY="s3:http://$RUSTFS:9000/valheim/restic"
readonly MANIFESTS="$REPOSITORY_ROOT/kubernetes/games/kubectl"
readonly WORLD="world1"
readonly WAIT_SECONDS=20

SCRIPT_DIRECTORY=$(mktemp -d)

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# manifest_image <file> <image name without tag>
manifest_image() { sed -n "s#^ *image: \($2:.*\)\$#\1#p" "$REPOSITORY_ROOT/kubernetes/$1" | head -1; }

clean_up() {
  remove_containers
  docker volume rm "$CONFIG_VOLUME" >/dev/null 2>&1 || true
  rm -rf "$SCRIPT_DIRECTORY"
}

extract_scripts() {
  local file
  for file in kube-valheim.yaml kube-valheim-backup.yaml; do
    python -I -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if d["kind"] == "ConfigMap":
        for name, text in d["data"].items():
            if name.endswith(".sh"):
                open(sys.argv[2] + "/" + name, "w", encoding="utf-8", newline="\n").write(text)' \
      "$(native_path "$MANIFESTS/$file")" "$(native_path "$SCRIPT_DIRECTORY")"
  done
}

in_client() { docker exec -i "$CLIENT" sh -euc "$1"; }

start_services() {
  docker build -q -t "$STORAGE_IMAGE" - <"$REPOSITORY_ROOT/tests/storage/client.Dockerfile" >/dev/null
  start_network gitops-test-valheim
  trap clean_up EXIT
  CONTAINERS+=("$RUSTFS" "$CLIENT" "$WAITER")
  docker volume create "$CONFIG_VOLUME" >/dev/null
  docker run -d --name "$RUSTFS" --network "$TEST_NETWORK" -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 \
    -e RUSTFS_ACCESS_KEY="$ACCESS_KEY" -e RUSTFS_SECRET_KEY="$SECRET_KEY" --tmpfs /data:uid=10001,gid=10001 \
    "$(manifest_image storage/kubectl/kube-rustfs.yaml rustfs/rustfs)" >/dev/null
  docker run -d --init --name "$CLIENT" --network "$TEST_NETWORK" "${restic_environment[@]}" -v "$CONFIG_VOLUME:/config" \
    "$STORAGE_IMAGE" sleep infinity >/dev/null
  # shellcheck disable=SC2016 # the variables belong to the container
  in_client 'export RCLONE_CONFIG_S3_TYPE=s3 RCLONE_CONFIG_S3_PROVIDER=Other RCLONE_CONFIG_S3_ENV_AUTH=true RCLONE_CONFIG_S3_ENDPOINT=http://'"$RUSTFS"':9000
    for attempt in $(seq 1 60); do rclone lsf S3: >/dev/null 2>&1 && break; sleep 1; done
    rclone mkdir S3:valheim'
}

# run_backup: with the image and the script of the CronJob
run_backup() {
  docker run --rm --network "$TEST_NETWORK" "${restic_environment[@]}" -e WORLD_NAME="$WORLD" -v "$CONFIG_VOLUME:/config:ro" \
    -v "$(native_path "$SCRIPT_DIRECTORY"):/scripts:ro" "$(manifest_image games/kubectl/kube-valheim-backup.yaml alpine)" \
    sh /scripts/backup.sh 2>&1
}

# copy_with_image: one copy of the world by the real image, with the settings of the Deployment that matter for it
copy_with_image() {
  docker run --rm --network none -e WORLD_NAME="$WORLD" -e BACKUPS_ZIP=false -v "$CONFIG_VOLUME:/config" --entrypoint bash \
    "$(manifest_image games/kubectl/kube-valheim.yaml ghcr.io/community-valheim-tools/valheim-server)" \
    -c 'timeout 5 /usr/local/bin/valheim-backup; ls /config/backups' 2>&1
}

wait_for_log() {
  local end=$((SECONDS + WAIT_SECONDS))
  until docker logs "$WAITER" 2>&1 | grep -q "$1" || ((SECONDS >= end)); do sleep 1; done
}

test_wait_for_world() {
  docker run -d --init --name "$WAITER" --network none -e WORLD_NAME="$WORLD" -v "$CONFIG_VOLUME:/config" \
    -v "$(native_path "$SCRIPT_DIRECTORY"):/scripts:ro" "$(manifest_image games/kubectl/kube-valheim.yaml alpine)" \
    sh /scripts/wait-for-world.sh >/dev/null
  wait_for_log "waiting for it"
  assert_equals "without a world the server waits" true "$(docker inspect -f '{{.State.Running}}' "$WAITER")"
  # As in docs/valheim.md: copied next to the target, then renamed, so a half copied world is never found
  in_client "mkdir /config/incoming && echo data >/config/incoming/$WORLD.db"
  in_client "echo meta >/config/incoming/$WORLD.fwl && mv /config/incoming /config/worlds_local"
  wait_for_log "found the world"
  assert_contains "a world from before 1.0 lets it start" "found the world $WORLD" "$(docker logs "$WAITER" 2>&1)"
  in_client "rm -r /config/worlds_local && mkdir -p /config/worlds_local/$WORLD && echo chunk >/config/worlds_local/$WORLD/chunk.1
    echo done >/config/worlds_local/$WORLD/_main.7.ok"
  docker restart -t 1 "$WAITER" >/dev/null
  sleep 2
  assert_equals "a world of 1.0 too" "0 false" "$(docker inspect -f '{{.State.ExitCode}} {{.State.Running}}' "$WAITER")"
}

test_refusals() {
  local output status=0
  output=$(run_backup) || status=$?
  assert_equals "without a copy the backup fails" 1 "$status"
  assert_contains "and says why" "there is no copy of the world" "$output"
  output=$(copy_with_image)
  assert_contains "the image names its copies as the backup expects" "AUTOBACKUP-$WORLD-" "$output"
  status=0
  run_backup >/dev/null || status=$?
  assert_equals "a missing repository fails the backup" 1 "$((status != 0))"
  assert_equals "and is not created" 1 "$(in_client 'restic cat config >/dev/null 2>&1 && echo 0 || echo 1')"
  in_client 'restic -q init'
  in_client "touch -d '3 hours ago' /config/backups/AUTOBACKUP-*"
  status=0
  run_backup >/dev/null || status=$?
  assert_equals "an old copy is refused" 1 "$status"
  in_client "mkdir /config/backups/AUTOBACKUP-$WORLD-99990101-000000"
  status=0
  output=$(run_backup) || status=$?
  assert_contains "an incomplete one too" "has no complete save" "$output"
  in_client "rmdir /config/backups/AUTOBACKUP-$WORLD-99990101-000000; touch /config/backups/AUTOBACKUP-*"
}

test_backup_and_restore() {
  local output status=0
  output=$(run_backup) || status=$?
  assert_equals "the backup succeeds" 0 "$status"
  ((status == 0)) || log "$output"
  in_client "rm -rf /restored && restic -q restore latest --tag valheim --target /restored/$WORLD"
  assert_equals "the snapshot is the world directory" "" "$(in_client "diff -r /config/worlds_local/$WORLD /restored/$WORLD 2>&1 || true")"
}

main() {
  restic_environment=(-e RESTIC_REPOSITORY="$REPOSITORY" -e RESTIC_PASSWORD=valheim-test
    -e AWS_ACCESS_KEY_ID="$ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$SECRET_KEY")
  readonly restic_environment
  extract_scripts
  start_services
  test_wait_for_world
  test_refusals
  test_backup_and_restore
  finish_tests
}

main "$@"
