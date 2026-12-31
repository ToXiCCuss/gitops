#!/usr/bin/env bash
# Sourced by the scripts of scripts/postgresql: the only place that knows how psql reaches the server as the
# superuser postgres. The sourcing script defines die() (database-common.sh).
#
#   PGHOST not set  a server on this host: the local socket, as the system user postgres (peer login, no password)
#   PGHOST set      the CronJob in the cluster: over the network, with the variables of libpq (PGUSER, PGPASSWORD,
#                   PGDATABASE, PGSSLMODE, PGSSLROOTCERT)
#
# POSTGRESQL_SERVER names the server, postgresql (default) or postgresql-dev: its declared state is
# databases/<server>.yaml, its passwords are in Vault under databases/<server>/

readonly POSTGRESQL_SERVER="${POSTGRESQL_SERVER:-postgresql}"
readonly POSTGRESQL_SERVER_PATTERN='^postgresql(-dev)?$'

# postgres_command <client program> <argument>...: for example pg_dumpall
postgres_command() {
  if [[ -n ${PGHOST:-} ]]; then
    "$@"
  else
    sudo -u postgres "$@"
  fi
}

# postgres_psql <psql argument>...
postgres_psql() { postgres_command psql "$@"; }

# Checked before the first change: a server that cannot be reached must not look like one without databases
require_postgres_client() {
  [[ $POSTGRESQL_SERVER =~ $POSTGRESQL_SERVER_PATTERN ]] ||
    die "POSTGRESQL_SERVER has to be postgresql or postgresql-dev, not $POSTGRESQL_SERVER"
  require_commands psql
  if [[ -z ${PGHOST:-} ]]; then
    require_commands sudo
  fi
  postgres_psql --no-psqlrc --quiet --no-align --tuples-only --command "SELECT 1" >/dev/null </dev/null ||
    die "PostgreSQL is not reachable (${PGHOST:-local socket})"
}
