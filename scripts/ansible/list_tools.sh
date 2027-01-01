#!/usr/bin/env bash
# Show the tools for working on a node (installed by the role base) and the commands that roll Ansible out. Read-only.
#
# Usage: list_tools.sh

set -euo pipefail

readonly EXIT_USAGE=2

usage() {
  echo "Usage: ${0##*/}   (shows the tools on the node and the Ansible commands)" >&2
  exit "$EXIT_USAGE"
}

print_tools() {
  cat <<'TEXT'
Tools
  btop         CPU, memory, disks, network and processes
  iotop-c      disk reads and writes per process (as root)
  iptraf-ng    network traffic per interface and connection (as root)
  ncdu <path>  what takes the space on the disk
TEXT
}

print_rollout_commands() {
  cat <<'TEXT'
Roll out Ansible (as root)
  cd /root/gitops/ansible && git pull
  ansible-playbook -i inventory.ini site.yml --check --diff    dry run
  ansible-playbook -i inventory.ini site.yml                   apply
TEXT
}

main() {
  (($# == 0)) || usage
  print_tools
  echo
  print_rollout_commands
}

main "$@"
