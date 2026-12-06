#!/usr/bin/env bash
# Sourced by scripts/mariadb/apply_declared.sh for lib/user_delete.sh: views, routines, triggers and events run with the
# privileges of their DEFINER (SQL SECURITY DEFINER is the default), and the DEFINER is the login that created them.
# MariaDB has no owners of tables, so the privileges of the roles cover every table; only these objects depend on a
# login. Dropping the login breaks them ("The user specified as a definer does not exist"; a trigger fails every
# write on its table), taking its role away leaves them without the privileges they need.
#
# The sourcing script defines mariadb_admin (mariadb as root with --batch --skip-column-names) and die(). The login
# is validated against NAME_PATTERN, so it can be put into the SQL directly.

# definer_objects <login> <host>: one line "<type> <schema>.<name>" per object the login is the DEFINER of
definer_objects() {
  mariadb_admin -e "
    SELECT CONCAT(object_type, ' ', object_schema, '.', object_name)
    FROM (
      SELECT 'view' AS object_type, TABLE_SCHEMA AS object_schema, TABLE_NAME AS object_name, DEFINER AS definer
      FROM information_schema.VIEWS
      UNION ALL SELECT 'routine', ROUTINE_SCHEMA, ROUTINE_NAME, DEFINER FROM information_schema.ROUTINES
      UNION ALL SELECT 'trigger', TRIGGER_SCHEMA, TRIGGER_NAME, DEFINER FROM information_schema.TRIGGERS
      UNION ALL SELECT 'event', EVENT_SCHEMA, EVENT_NAME, DEFINER FROM information_schema.EVENTS
    ) AS objects
    WHERE definer = '$1@$2'
    ORDER BY 1"
}

# require_no_definer_objects <login> <host> <action>: stops before <action> while the login is the DEFINER of
# objects, also with --dry-run (the real run would stop as well)
require_no_definer_objects() {
  local objects
  objects=$(definer_objects "$1" "$2")
  if [[ -n $objects ]]; then
    die "$1@$2 is the DEFINER of these objects, $3 would break them:
$objects
Recreate them with DEFINER = CURRENT_ROLE (as a login with the role owner) or drop them, then run again"
  fi
}
