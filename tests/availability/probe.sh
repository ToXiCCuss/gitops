#!/usr/bin/env bash
# How long is an address gone while a node is switched off? Asks every URL once per second from this computer and prints the
# failures and the longest time without an answer. Changes nothing.
# Two ways: "any" tries all addresses of the name like a browser, "first" only the first one like a simple client.
# Usage: probe.sh <seconds> <url>...
set -euo pipefail

readonly REQUEST_SECONDS=5
readonly EXIT_USAGE=2

usage() {
  echo "Usage: probe.sh <seconds> <url>..." >&2
  exit "$EXIT_USAGE"
}

# Every answer below 500 counts: a login page or a 401 comes from the app as well
is_answered() { [[ $1 =~ ^[1-4][0-9][0-9]$ ]]; }

# ask <way> <url>: prints the HTTP status, 000 without an answer
ask() {
  local options=(-s -o /dev/null -w '%{http_code}' --max-time "$REQUEST_SECONDS") host address
  if [[ $1 == first ]]; then
    host=$(sed -E 's#^https?://([^/:]+).*#\1#' <<<"$2")
    address=$(first_address "$host")
    options+=(--connect-to "$host::$address:")
  fi
  curl "${options[@]}" "$2" || true
}

# From a public resolver, so no cache of this computer hides a change. Names of the VPN only exist in its own DNS
first_address() {
  local answer
  answer=$(curl -s --max-time "$REQUEST_SECONDS" "https://dns.google/resolve?name=$1&type=A" | grep -oE '"data":"[0-9.]+"' | head -1 | grep -oE '[0-9.]+' || true)
  echo "${answer:-$1}"
}

# request <way> <url> <file>: one line with the second of the start and the status
request() {
  local started status
  started=$(date +%s)
  status=$(ask "$1" "$2")
  echo "$started $status" >>"$3"
}

# summarize <file>: requests, failures and the longest time from the last answer before a failure to the next one
summarize() {
  local started status requests=0 failures=0 longest=0 last_answer="" last_request=0
  while read -r started status; do
    requests=$((requests + 1))
    last_request=$started
    last_answer=${last_answer:-$started}
    if is_answered "$status"; then
      ((started - last_answer <= longest)) || longest=$((started - last_answer))
      last_answer=$started
    else
      failures=$((failures + 1))
    fi
  done < <(sort -n "$1")
  # Still without an answer at the end. read empties its variables after the last line, so the time is kept in last_request
  ((last_request - last_answer <= longest)) || longest=$((last_request - last_answer))
  echo "$requests requests, $failures failed, longest time without an answer: $longest s"
}

main() {
  local seconds url way index end
  (($# >= 2)) && [[ $1 =~ ^[1-9][0-9]*$ ]] || usage
  command -v curl >/dev/null || {
    echo "curl is missing" >&2
    exit 1
  }
  seconds=$1
  shift
  WORK_DIRECTORY=$(mktemp -d)
  trap 'rm -rf "$WORK_DIRECTORY"' EXIT
  end=$((SECONDS + seconds))
  while ((SECONDS < end)); do
    index=0
    for url in "$@"; do
      index=$((index + 1))
      for way in any first; do request "$way" "$url" "$WORK_DIRECTORY/$index-$way" & done
    done
    sleep 1
  done
  wait
  index=0
  for url in "$@"; do
    index=$((index + 1))
    for way in any first; do echo "$url ($way): $(summarize "$WORK_DIRECTORY/$index-$way")"; done
  done
}

main "$@"
