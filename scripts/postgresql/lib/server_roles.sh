#!/usr/bin/env bash
# The roles that belong to a server and not to the databases: every new cluster has its own. In a backup they would stop
# the restore, because CREATE ROLE fails for a role that exists.
#
# Library of export_roles.sh and restore_databases.sh.

# postgres, prometheus and backup (logins of the former server, still in old backups) and what CloudNativePG creates: the owner of its first
# database (kube-postgresql.yaml), the login of the replicas and the one of the metrics
readonly SERVER_ROLES="(postgres|prometheus|backup|unused|streaming_replica|cnpg_[a-z_]+)"

# without_server_roles: reads the output of pg_dumpall --roles-only and leaves them out
without_server_roles() {
  sed -E \
    -e "/^(CREATE|ALTER) ROLE $SERVER_ROLES( |;)/d" \
    -e "/^COMMENT ON ROLE $SERVER_ROLES /d" \
    -e "/^GRANT .* TO $SERVER_ROLES( |;)/d"
}
