#!/usr/bin/env bash
# Runs the partition maintenance of the audit log (audit.maintain_partitions of audit_setup.sh) in one database, if it
# has one: adds the partitions of the next months and drops the ones older than the retention.
#
# The function runs as the superuser. An application with ownerPrivileges create could make a schema audit with a
# function of the same name, so it is only called if the schema and the function belong to a superuser.
#
# Library of apply_declared.sh, which sources it and calls the function for every declared database, so its timer or
# CronJob is also the schedule of the maintenance. The function runs in a subshell, so its helpers and variables stay
# inside the call. It uses DRY_RUN of apply_declared.sh and database-common.sh.
#
# Call: audit_maintain <database_name>

audit_maintain() (
  readonly RESOURCE="audit partitions of $1"

  psql_admin() {
    postgres_psql --no-psqlrc --quiet --no-align --tuples-only -v ON_ERROR_STOP=1 -d "$1"
  }

  # Empty: no audit log. t: made by audit_setup.sh. f: the schema or the function belongs to somebody else
  belongs_to_superuser() {
    psql_admin "$1" <<'SQL'
SELECT schema_owner.rolsuper AND function_owner.rolsuper
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  JOIN pg_roles schema_owner ON schema_owner.oid = n.nspowner
  JOIN pg_roles function_owner ON function_owner.oid = p.proowner
 WHERE n.nspname = 'audit' AND p.proname = 'maintain_partitions' AND p.pronargs = 0
SQL
  }

  maintain() {
    local changes change
    changes=$(psql_admin "$1" <<<"SELECT audit.maintain_partitions()")
    if [[ -z $changes ]]; then
      log "unchanged: $RESOURCE"
    else
      while read -r change; do
        log "$change (audit log of $1)"
      done <<<"$changes"
    fi
  }

  main() {
    local trusted
    trusted=$(belongs_to_superuser "$1")
    case $trusted in
    "") ;;
    t)
      if [[ $DRY_RUN == true ]]; then
        log "[dry-run] applied: $RESOURCE (not executed)"
      else
        maintain "$1"
      fi
      ;;
    *) log "skipped: $RESOURCE, the schema audit or its function does not belong to a superuser" ;;
    esac
  }

  main "$@"
)
