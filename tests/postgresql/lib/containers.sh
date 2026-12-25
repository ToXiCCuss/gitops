#!/usr/bin/env bash
# Sourced by the tests of this folder: local containers and assertions. Needs Docker, nothing else is touched.

# Git Bash would turn /tmp/... in the arguments of docker into a Windows path
export MSYS_NO_PATHCONV=1

REPOSITORY_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
readonly REPOSITORY_ROOT
readonly HOST_IMAGE="gitops-test-db-host"
readonly CLIENT_IMAGE="gitops-test-db-client"
readonly WORK_DIR="/work"
readonly START_ATTEMPTS=60

FAILURES=0
CONTAINERS=()
TEST_NETWORK=""

log() { echo "$*" >&2; }

# pass_or_fail <description> <exit status>
pass_or_fail() {
  if (($2 == 0)); then
    log "ok: $1"
  else
    log "FAILED: $1"
    FAILURES=$((FAILURES + 1))
  fi
}

# assert_equals <description> <expected> <actual>
assert_equals() {
  local status=0
  [[ $2 == "$3" ]] || status=1
  pass_or_fail "$1" "$status"
  ((status == 0)) || log "  expected: $2"$'\n'"  actual:   $3"
}

# assert_contains <description> <part> <text>, assert_not_contains the same
assert_contains() {
  local status=0
  [[ $3 == *"$2"* ]] || status=1
  pass_or_fail "$1" "$status"
  ((status == 0)) || log "  '$2' is missing in: ${3: -600}"
}

assert_not_contains() {
  local status=0
  [[ $3 != *"$2"* ]] || status=1
  pass_or_fail "$1" "$status"
}

finish_tests() {
  if ((FAILURES > 0)); then
    log "$FAILURES checks failed"
    exit 1
  fi
  log "all checks passed"
}

build_test_images() {
  docker build -q -t "$HOST_IMAGE" - <"$REPOSITORY_ROOT/tests/postgresql/images/host.Dockerfile" >/dev/null &
  local host_build=$!
  docker build -q -t "$CLIENT_IMAGE" - <"$REPOSITORY_ROOT/tests/postgresql/images/client.Dockerfile" >/dev/null
  wait "$host_build"
}

remove_containers() {
  ((${#CONTAINERS[@]} == 0)) || docker rm -f -v "${CONTAINERS[@]}" >/dev/null 2>&1 || true
  [[ -z $TEST_NETWORK ]] || docker network rm "$TEST_NETWORK" >/dev/null 2>&1 || true
}

# start_network <name>: also makes sure that everything is removed when the test ends
start_network() {
  TEST_NETWORK=$1
  trap remove_containers EXIT
  docker network create "$TEST_NETWORK" >/dev/null
}

# start_container <name> <image> [docker option]...: joins the network of the test and gets the repository
start_container() {
  local name=$1 image=$2
  shift 2
  CONTAINERS+=("$name")
  docker run -d --name "$name" --network "$TEST_NETWORK" "$@" "$image" >/dev/null
  copy_repository "$name"
}

# The checkout on Windows may have CRLF, the hosts have LF
copy_repository() {
  docker exec "$1" mkdir -p "$WORK_DIR"
  tar -C "$REPOSITORY_ROOT" -cf - scripts databases | docker exec -i "$1" tar -C "$WORK_DIR" -xf -
  docker exec "$1" bash -c "find $WORK_DIR -type f -exec sed -i 's/\r\$//' {} +"
}

wait_for_postgres() {
  local attempt=0
  # -h: the temporary server of the first start only listens on the socket
  until docker exec "$1" pg_isready -q -h 127.0.0.1 -U postgres; do
    attempt=$((attempt + 1))
    ((attempt < START_ATTEMPTS)) || { log "PostgreSQL in $1 does not start"; exit 1; }
    sleep 1
  done
}

# stub_vault <container>: the scripts then only note their Vault calls in /tmp/vault-calls
stub_vault() {
  docker exec -i "$1" bash -c "cat >$WORK_DIR/scripts/lib/vault-store-password.sh; : >/tmp/vault-calls" <<'STUB'
require_vault_access() { :; }
vault_store_password() { echo "store $1" >>/tmp/vault-calls; }
ensure_vault_entry_absent() { [[ $DRY_RUN == true ]] || echo "delete $1" >>/tmp/vault-calls; }
STUB
}
