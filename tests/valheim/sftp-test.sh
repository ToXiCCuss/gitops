#!/usr/bin/env bash
# The SFTP access of kubernetes/games/kubectl/kube-valheim-sftp.yaml with its image, script and rights: login only with a key, only the
# folder of the game, no shell and no forwarding, files belong to the user of the game, a removed user is out.
# Needs Docker and python with PyYAML. Usage: sftp-test.sh
set -euo pipefail

# shellcheck source=../postgresql/lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/../postgresql/lib/containers.sh"

readonly SERVER="gitops-test-valheim-sftp"
readonly CLIENT="gitops-test-valheim-sftp-client"
readonly CLIENT_IMAGE_NAME="gitops-test-ssh-client"
readonly CONFIG_VOLUME="gitops-test-valheim-sftp-config"
readonly HOST_KEY_VOLUME="gitops-test-valheim-sftp-key"
readonly MANIFEST="$REPOSITORY_ROOT/kubernetes/games/kubectl/kube-valheim-sftp.yaml"
readonly OPTIONS="-P 2222 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5"

SCRIPT_DIRECTORY=$(mktemp -d)
IMAGE=$(sed -n 's#^ *image: ##p' "$MANIFEST")
readonly IMAGE

native_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

clean_up() {
  remove_containers
  docker volume rm "$CONFIG_VOLUME" "$HOST_KEY_VOLUME" >/dev/null 2>&1 || true
  rm -rf "$SCRIPT_DIRECTORY"
}

extract_scripts() {
  python -I -c 'import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")):
    if d["kind"] == "ConfigMap":
        for name, text in d["data"].items():
            open(sys.argv[2] + "/" + name, "w", encoding="utf-8", newline="\n").write(text)' \
    "$(native_path "$MANIFEST")" "$(native_path "$SCRIPT_DIRECTORY")"
}

in_client() { docker exec -i "$CLIENT" sh -euc "$1"; }

# start_server <users>: with the rights of the Deployment
start_server() {
  docker rm -f "$SERVER" >/dev/null 2>&1 || true
  docker run -d --name "$SERVER" --network "$TEST_NETWORK" --security-opt no-new-privileges --cap-drop ALL --cap-add SETGID --cap-add SETUID \
    --cap-add SYS_CHROOT -e SFTP_USERS="$1" -v "$(native_path "$SCRIPT_DIRECTORY"):/scripts:ro" -v "$HOST_KEY_VOLUME:/host-key" \
    -v "$CONFIG_VOLUME:/srv/valheim/config" --entrypoint /bin/sh "$IMAGE" /scripts/start.sh >/dev/null
  in_client "for attempt in \$(seq 1 20); do nc -z -w 1 $SERVER 2222 && exit 0; sleep 0.5; done" || true
}

start_containers() {
  printf 'FROM alpine:3.25\nRUN apk add --no-cache openssh-client openssh-keygen\n' | docker build -q -t "$CLIENT_IMAGE_NAME" - >/dev/null
  start_network gitops-test-valheim-sftp
  trap clean_up EXIT
  CONTAINERS+=("$SERVER" "$CLIENT")
  docker volume create "$CONFIG_VOLUME" >/dev/null
  docker volume create "$HOST_KEY_VOLUME" >/dev/null
  docker run -d --init --name "$CLIENT" --network "$TEST_NETWORK" -v "$CONFIG_VOLUME:/config" "$CLIENT_IMAGE_NAME" sleep infinity >/dev/null
  in_client "ssh-keygen -q -t ed25519 -N '' -f /tmp/anna; ssh-keygen -q -t ed25519 -N '' -f /tmp/ben
    echo SteamID >/config/adminlist.txt; chown -R 1000:1000 /config; chmod 644 /config/adminlist.txt"
}

# sftp_as <name> <commands>
sftp_as() { in_client "printf '$2\n' | sftp $OPTIONS -i /tmp/$1 -b - $1@$SERVER 2>&1" || true; }

test_login() {
  local output
  output=$(sftp_as anna 'pwd\nls -l\nget adminlist.txt /tmp/list\nput /tmp/anna.pub upload.txt\nrename upload.txt renamed.txt')
  assert_contains "a session starts in the folder of the game" "Remote working directory: /config" "$output"
  assert_equals "a file can be read" SteamID "$(in_client 'cat /tmp/list')"
  assert_equals "and written, it belongs to the user of the game" "1000 1000 644" "$(in_client "stat -c '%u %g %a' /config/renamed.txt")"
  sftp_as ben 'rm renamed.txt' >/dev/null
  assert_equals "a second user changes the same files" adminlist.txt "$(in_client 'ls /config')"
}

test_limits() {
  local output
  output=$(sftp_as anna 'cd /\nls -1')
  assert_contains "the root of a session is the locked folder" "config" "$output"
  assert_not_contains "nothing outside is visible" "etc" "$output"
  output=$(in_client "ssh -p 2222 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i /tmp/anna anna@$SERVER id 2>&1 </dev/null | head -c 200" || true)
  assert_contains "there is no shell" "allows sftp connections only" "$output"
  output=$(in_client "timeout 5 ssh -p 2222 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i /tmp/anna -W 127.0.0.1:2222 anna@$SERVER 2>&1 </dev/null" || true)
  assert_contains "and no forwarding" "administratively prohibited" "$output"
  output=$(in_client "sftp $OPTIONS -i /tmp/ben -b /dev/null anna@$SERVER 2>&1" || true)
  assert_contains "the key of someone else is refused, a password is not offered" "Permission denied (publickey)" "$output"
}

test_restart() {
  local before
  before=$(in_client "ssh-keyscan -t ed25519 -p 2222 $SERVER 2>/dev/null | grep -o 'AAAA.*'")
  start_server "anna $(in_client 'cat /tmp/anna.pub')"
  assert_equals "the host key stays" "$before" "$(in_client "ssh-keyscan -t ed25519 -p 2222 $SERVER 2>/dev/null | grep -o 'AAAA.*'")"
  assert_contains "a removed user is out" "Permission denied" "$(sftp_as ben pwd)"
  start_server ""
  assert_equals "it runs without users" true "$(docker inspect -f '{{.State.Running}}' "$SERVER")"
  start_server "anna not-a-key" 2>/dev/null
  assert_contains "a broken key is named" "the key of anna is not a public key" "$(docker logs "$SERVER" 2>&1)"
}

main() {
  extract_scripts
  start_containers
  start_server "anna $(in_client 'cat /tmp/anna.pub')
ben $(in_client 'cat /tmp/ben.pub')"
  test_login
  test_limits
  test_restart
  finish_tests
}

main "$@"
