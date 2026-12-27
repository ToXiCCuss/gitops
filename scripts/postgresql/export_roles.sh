#!/usr/bin/env bash
# Prints the roles of this PostgreSQL as SQL, with the hashes of their passwords, to take them over into another server
# (docs/databases.md, section "Restore into the cluster"). Every login keeps its password, no app needs a new one. Read only.
#
# The hashes are secrets: pipe the output straight into the other server, never into a file. A terminal is refused.
# Left out: postgres (the other server has its own superuser) and prometheus (the login of postgres_exporter, which the
# other server does not have).
#
# Usage: export_roles.sh | <psql of the other server>
set -euo pipefail

# shellcheck source=../lib/database-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/database-common.sh"
# shellcheck source=../lib/postgresql-connection.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/postgresql-connection.sh"

readonly LEFT_OUT="(postgres|prometheus)"

usage() {
  log "Usage: $0 | <psql of the other server>"
  exit "$EXIT_USAGE"
}

main() {
  local roles
  handle_help_request "$@"
  (($# == 0)) || usage
  [[ ! -t 1 ]] || die "the output holds password hashes, pipe it into the other server"
  require_postgres_client
  # GRANTED BY names the superuser of this server, the other one fills in its own
  roles=$(postgres_command pg_dumpall --roles-only)
  sed -E \
    -e "/^(CREATE|ALTER) ROLE $LEFT_OUT( |;)/d" \
    -e "/^COMMENT ON ROLE $LEFT_OUT /d" \
    -e "/^GRANT .* TO $LEFT_OUT( |;)/d" \
    -e 's/ GRANTED BY [^ ;]+;$/;/' <<<"$roles"
}

main "$@"
