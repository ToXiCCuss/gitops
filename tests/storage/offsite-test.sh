#!/usr/bin/env bash
# scripts/storage/offsite_sync.sh and check_repositories.sh against a local RustFS, with a folder that stands for pCloud:
# what is deleted or overwritten is kept, a lost S3 never empties the copy, a damaged repository is reported. Needs Docker.
# Usage: offsite-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly RUSTFS="gitops-test-offsite-rustfs"
readonly CLIENT="gitops-test-offsite-client"
readonly STORAGE_IMAGE="gitops-test-storage-client"
readonly ACCESS_KEY="testroot"
readonly SECRET_KEY="only-for-this-test"
readonly TARGET="/pcloud/Backups/nodecw"
readonly DELETED="/pcloud/Backups-deleted/nodecw"

rustfs_image() { sed -n 's/^ *image: \(rustfs\/.*\)$/\1/p' "$REPOSITORY_ROOT/kubernetes/storage/kubectl/kube-rustfs.yaml"; }

in_client() { docker exec -i "$CLIENT" bash -euo pipefail -c "$1"; }

run_script() { in_client "$WORK_DIR/scripts/storage/$1" 2>&1; }

target_state() { in_client "cd $TARGET && find . -type f -exec md5sum {} + | sort"; }

start_services() {
  docker build -q -t "$STORAGE_IMAGE" - <"$REPOSITORY_ROOT/tests/storage/client.Dockerfile" >/dev/null
  start_network gitops-test-offsite
  CONTAINERS+=("$RUSTFS" "$CLIENT")
  docker run -d --name "$RUSTFS" --network "$TEST_NETWORK" -e RUSTFS_VOLUMES=/data -e RUSTFS_ADDRESS=0.0.0.0:9000 \
    -e RUSTFS_ACCESS_KEY="$ACCESS_KEY" -e RUSTFS_SECRET_KEY="$SECRET_KEY" --tmpfs /data:uid=10001,gid=10001 "$(rustfs_image)" >/dev/null
  # --init: a killed restic must not stay as a zombie, its lock would look alive
  docker run -d --init --name "$CLIENT" --network "$TEST_NETWORK" -e S3_ENDPOINT="http://$RUSTFS:9000" \
    -e AWS_ACCESS_KEY_ID="$ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$SECRET_KEY" \
    -e OFFSITE_TARGET="$TARGET" -e OFFSITE_DELETED="$DELETED" \
    -e RESTIC_PASSWORD_DATABASES=databases-test -e RESTIC_PASSWORD_VAULT=vault-test -e RESTIC_PASSWORD_FORGEJO=forgejo-test -e RESTIC_PASSWORD_NETBIRD=netbird-test -e RESTIC_PASSWORD_VALHEIM=valheim-test \
    -e RCLONE_CONFIG_S3_TYPE=s3 -e RCLONE_CONFIG_S3_PROVIDER=Other -e RCLONE_CONFIG_S3_ENDPOINT="http://$RUSTFS:9000" \
    -e RCLONE_CONFIG_S3_ACCESS_KEY_ID="$ACCESS_KEY" -e RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="$SECRET_KEY" \
    "$STORAGE_IMAGE" sleep infinity >/dev/null
  docker exec "$CLIENT" mkdir -p "$WORK_DIR"
  tar -C "$REPOSITORY_ROOT" -cf - scripts storage | docker exec -i "$CLIENT" tar -C "$WORK_DIR" -xf -
  in_client "find $WORK_DIR -type f -exec sed -i 's/\r\$//' {} +
    for attempt in \$(seq 1 60); do rclone lsf S3: >/dev/null 2>&1 && break; sleep 1; done
    jq -r '.buckets[]' $WORK_DIR/storage/identities.json | while read -r bucket; do rclone mkdir S3:\$bucket; done"
}

fill_s3() {
  in_client "echo one >/tmp/file
    for name in databases/restic databases/restic-dev vault/raft forgejo/restic netbird/restic valheim/restic; do
      RESTIC_PASSWORD=\${name%%/*}-test restic -q -r s3:http://$RUSTFS:9000/\$name init
      RESTIC_PASSWORD=\${name%%/*}-test restic -q -r s3:http://$RUSTFS:9000/\$name backup /tmp/file
    done
    echo first | rclone rcat 'S3:er-launcher/Käse mit Löchern.zip'
    echo gone | rclone rcat S3:er-launcher/deleted.zip"
}

check_sync() {
  local output status=0 today
  today=$(in_client "date +%Y-%m-%d")
  in_client "mkdir -p $DELETED/2020-01-01 $DELETED/keep-me $DELETED/\$(date -d '29 days ago' +%Y-%m-%d) $DELETED/\$(date -d '31 days ago' +%Y-%m-%d)
    for folder in $DELETED/*; do echo x >\$folder/file; done"
  output=$(run_script offsite_sync.sh) || status=$?
  assert_equals "the first sync succeeds" 0 "$status"
  ((status == 0)) || { log "$output"; finish_tests; }
  assert_equals "every object arrives" "$(in_client "rclone lsf -R --files-only S3: | grep -v /locks/ | sort")" "$(in_client "cd $TARGET && find . -type f | sed 's#^\./##' | sort")"
  assert_equals "folders older than 30 days are gone, younger ones and other names stay" \
    "$(in_client "printf '%s\n' \$(date -d '29 days ago' +%Y-%m-%d) keep-me | sort")" "$(in_client "ls $DELETED | grep -v T | sort")"

  in_client "echo second-version | rclone rcat 'S3:er-launcher/Käse mit Löchern.zip'; rclone deletefile S3:er-launcher/deleted.zip"
  status=0
  run_script offsite_sync.sh >/dev/null || status=$?
  assert_equals "the second sync succeeds" 0 "$status"
  assert_equals "the copy has the new version" second-version "$(in_client "cat '$TARGET/er-launcher/Käse mit Löchern.zip'")"
  assert_equals "the old version is kept" first "$(in_client "cat $DELETED/${today}T*/er-launcher/Käse\ mit\ Löchern.zip")"
  assert_equals "the deleted file too" gone "$(in_client "cat $DELETED/${today}T*/er-launcher/deleted.zip")"

  in_client "sleep 1; echo third-version | rclone rcat 'S3:er-launcher/Käse mit Löchern.zip'"
  run_script offsite_sync.sh >/dev/null || true
  assert_equals "both old versions of one day are kept" "first second-version" "$(in_client "cat $DELETED/${today}T*/er-launcher/Käse\ mit\ Löchern.zip | paste -sd ' '")"
}

# A killed job leaves its lock in the repository
leave_lock() {
  in_client "export RESTIC_PASSWORD=databases-test; (sleep 7 | restic -q -r s3:http://$RUSTFS:9000/databases/restic backup --stdin) & sleep 4; kill -9 \$(pidof restic)" >/dev/null 2>&1 || true
}

check_leftover_lock() {
  local status=0
  leave_lock
  assert_contains "there is a leftover lock" "databases/restic/locks/" "$(in_client "rclone lsf -R --files-only S3: ")"
  run_script offsite_sync.sh >/dev/null || true
  assert_equals "the sync leaves it out" "" "$(in_client "find $TARGET -path '*/locks/*' -type f")"
  in_client "timeout 60 $WORK_DIR/scripts/storage/check_repositories.sh" >/dev/null 2>&1 || status=$?
  assert_equals "the check is not blocked by it" 0 "$status"
}

check_repositories() {
  local output status=0
  output=$(run_script check_repositories.sh) || status=$?
  assert_equals "intact repositories pass" 0 "$status"
  assert_contains "the one of the dev database is checked too" "ok: databases/restic-dev" "$output"
  ((status == 0)) || log "$output"
  in_client "rclone lsf -R --files-only S3:vault/raft/data | head -1 | while read -r pack; do rclone deletefile S3:vault/raft/data/\$pack; done"
  status=0
  output=$(run_script check_repositories.sh) || status=$?
  assert_equals "a damaged repository fails the run" 1 "$status"
  assert_contains "it is named" "failed: vault/raft" "$output"
  assert_contains "the ones after it are checked anyway" "ok: forgejo/restic" "$output"
}

# expect_refusal <case>: the sync fails and the copy stays as it is
expect_refusal() {
  local before status=0
  before=$(target_state)
  run_script offsite_sync.sh >/dev/null || status=$?
  assert_equals "$1: the sync is refused" 1 "$status"
  assert_equals "$1: the copy is unchanged" "$before" "$(target_state)"
}

check_lost_s3() {
  in_client "rclone purge S3:er-launcher"
  expect_refusal "a missing bucket"
  in_client "rclone mkdir S3:er-launcher"
  expect_refusal "a bucket that was created again, empty"
  in_client "echo new | rclone rcat S3:er-launcher/new.zip; rclone delete S3:vault"
  expect_refusal "one lost repository"
  in_client "rclone copy $TARGET/vault S3:vault; rclone purge S3:databases/restic-dev"
  expect_refusal "the lost repository of the dev database"
  in_client "rclone copy $TARGET/databases S3:databases; echo restore | rclone rcat S3:forgejo/.restore-in-progress"
  expect_refusal "a restore that is not finished"
  in_client "rclone deletefile S3:forgejo/.restore-in-progress; rclone delete S3:databases"
  expect_refusal "an empty S3"
  docker stop "$RUSTFS" >/dev/null
  expect_refusal "an S3 that does not answer"
}

main() {
  start_services
  fill_s3
  check_sync
  check_leftover_lock
  check_repositories
  check_lost_s3
  finish_tests
}

main "$@"
