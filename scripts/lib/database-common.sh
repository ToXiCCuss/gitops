#!/usr/bin/env bash
# Sourced by the database scripts (scripts/postgresql, scripts/mariadb): logging, name checks, password
# generation and the Vault access for new passwords (vault-store-password.sh).

# shellcheck disable=SC2034 # used by the scripts that source this file
readonly EXIT_USAGE=2
readonly NAME_PATTERN='^[a-z][a-z0-9_]*$'
readonly PASSWORD_BYTES=15

DRY_RUN=false
POSITIONAL=()

log() { echo "$*" >&2; }
die() {
  log "Error: $*"
  exit 1
}

# print_help: the comment at the top of the running script (without the shebang) as help text
print_help() {
  sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[-1]}"
}

# handle_help_request "$@": -h or --help prints the help text and ends the script with 0, before anything is changed
handle_help_request() {
  local argument
  for argument in "$@"; do
    if [[ $argument == -h || $argument == --help ]]; then
      print_help
      exit 0
    fi
  done
}

# parse_options "$@": --dry-run sets DRY_RUN, any other option calls usage() of the script, the rest is POSITIONAL
parse_options() {
  while (($# > 0)); do
    case $1 in
    --dry-run) DRY_RUN=true ;;
    -*) usage ;;
    *) POSITIONAL+=("$1") ;;
    esac
    shift
  done
}

# require_commands <command>...: stops at the start if a tool is missing
require_commands() {
  local command_name
  for command_name in "$@"; do
    command -v "$command_name" >/dev/null || die "$command_name is missing"
  done
}

# validate_pattern <description> <value> <maximum length> <pattern>: the names reach the SQL, so only simple ones are allowed
validate_pattern() {
  [[ $2 =~ $4 && ${#2} -le $3 ]] ||
    die "the $1 must match $4 and have at most $3 characters"
}

# validate_name <description> <value> <maximum length>: the names of the scripts that create databases and logins
validate_name() {
  validate_pattern "$1" "$2" "$3" "$NAME_PATTERN"
}

# require_free_login_name <login>: an application or personal login must not end like the roles of db_create.sh
# (<db>_role_ro, _rw, _owner, the person role <name>_role_person) or like the owner login of a database (<db>_owner).
# The scripts would take it for that role or login: an existing owner login would get the role of the new login, and
# in MariaDB a login next to a role of the same name would be created (roles have the host '', logins '%')
require_free_login_name() {
  [[ ! $1 =~ _role_(ro|rw|owner|person)$ && ! $1 =~ _owner$ ]] ||
    die "the login name $1 ends like a role (_role_ro, _rw, _owner, _person) or an owner login (_owner) of db_create.sh, choose another name"
}

generate_password() {
  openssl rand -hex "$PASSWORD_BYTES"
}

# shellcheck source=vault-store-password.sh
source "$(dirname "${BASH_SOURCE[0]}")/vault-store-password.sh"
