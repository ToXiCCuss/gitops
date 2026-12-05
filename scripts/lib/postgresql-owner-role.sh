#!/usr/bin/env bash
# Sourced by db_create.sh and user_create.sh: the objects of a database belong to <db>_role_owner, never to a login.
# A login with the role owner (<db>_owner, or an application login of user_create.sh) works in its database as
# <db>_role_owner (ALTER ROLE ... IN DATABASE ... SET role), so everything it creates belongs to the role, and the
# default privileges FOR ROLE <db>_role_owner of db_create.sh give ro and rw their privileges on it.
#
# The sourcing script defines psql_admin (psql as the user postgres with ON_ERROR_STOP) and log(), and sets DRY_RUN.
# The names reach the SQL as psql variables (:"x" is an identifier, :'x' a literal), never by string concatenation.

# Waiting this long for a lock of a running application is enough; the run fails and the next one tries again
readonly OWNER_ROLE_LOCK_TIMEOUT=5s

# owner_role_psql <connect to> <database> <login> [psql option]...: psql_admin connected to <connect to>, with the
# names of <database> and the login as psql variables
owner_role_psql() {
  local connect_to=$1 database=$2 login=$3
  shift 3
  psql_admin -d "$connect_to" -v target_database="$database" -v login="$login" \
    -v role_ro="${database}_role_ro" -v role_rw="${database}_role_rw" -v owner_role="${database}_role_owner" \
    -v lock_timeout="$OWNER_ROLE_LOCK_TIMEOUT" "$@"
}

# owner_role_query <connect to> <database> <login> <sql>: the first column of the result, empty if there is no row
owner_role_query() {
  owner_role_psql "$1" "$2" "$3" --no-align --tuples-only <<<"$4"
}

# owner_role_apply <connect to> <database> <login> <outcome> <resource>: runs the SQL from stdin, or only reports
# it with --dry-run
owner_role_apply() {
  if [[ $DRY_RUN == true ]]; then
    log "[dry-run] $4: $5 (not executed)"
  else
    owner_role_psql "$1" "$2" "$3"
    log "$4: $5"
  fi
}

# A dry run for a database that does not exist yet has nothing to look at in it
owner_role_database_exists() {
  [[ -n "$(owner_role_query postgres "$1" "" "SELECT 1 FROM pg_database WHERE datname = :'target_database'")" ]]
}

# ensure_session_role <database> <login> <owner|none>: with owner the login works as <db>_role_owner in the
# database, with none as itself. The setting is stored per login and database (pg_db_role_setting).
ensure_session_role() {
  local database=$1 login=$2 wanted="" current
  if [[ $3 == owner ]]; then
    wanted="${database}_role_owner"
  fi
  current=$(owner_role_query postgres "$database" "$login" "
    SELECT substring(c FROM length('role=') + 1)
    FROM pg_db_role_setting s
    JOIN pg_roles r ON r.oid = s.setrole
    JOIN pg_database d ON d.oid = s.setdatabase
    CROSS JOIN unnest(s.setconfig) AS c
    WHERE r.rolname = :'login' AND d.datname = :'target_database' AND c LIKE 'role=%'")

  if [[ $current == "$wanted" ]]; then
    log "unchanged: $login works in $database as ${wanted:-itself}"
  elif [[ -n $wanted ]]; then
    owner_role_apply postgres "$database" "$login" updated "$login works in $database as $wanted (was: ${current:-itself})" \
      <<<"ALTER ROLE :\"login\" IN DATABASE :\"target_database\" SET role = :'owner_role';"
  else
    owner_role_apply postgres "$database" "$login" updated "$login works in $database as itself (was: $current)" \
      <<<"ALTER ROLE :\"login\" IN DATABASE :\"target_database\" RESET role;"
  fi
}

# ensure_objects_owned_by_role <database> <login>: what the login owns in the database goes to <db>_role_owner
# (objects it created before it worked as the role, or in a session that was already open then). Ownership is read
# from pg_shdepend like REASSIGN OWNED does; default privileges are no ownership (ensure_no_login_default_privileges).
ensure_objects_owned_by_role() {
  local database=$1 login=$2 owned
  if [[ $DRY_RUN == true ]] && ! owner_role_database_exists "$database"; then
    log "[dry-run] unchanged: $login owns nothing in $database (the database does not exist yet)"
    return
  fi
  owned=$(owner_role_query "$database" "$database" "$login" "
    SELECT count(*)
    FROM pg_shdepend s
    JOIN pg_roles r ON r.oid = s.refobjid AND s.refclassid = 'pg_authid'::regclass
    WHERE r.rolname = :'login' AND s.deptype = 'o' AND s.classid <> 'pg_default_acl'::regclass
      AND s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database())")

  if [[ ${owned:-0} == 0 ]]; then
    log "unchanged: $login owns nothing in $database"
  else
    owner_role_apply "$database" "$database" "$login" updated \
      "owner of $owned objects of $login in $database is now ${database}_role_owner" <<'SQL'
BEGIN;
SET LOCAL lock_timeout = :'lock_timeout';
REASSIGN OWNED BY :"login" TO :"owner_role";
COMMIT;
SQL
  fi
}

# ensure_no_login_default_privileges <database> <login>: removes the default privileges FOR ROLE <login> that the
# scripts gave the roles of the database before the login worked as <db>_role_owner. The login creates nothing any
# more, so they never apply; they only make a restore fail that does not run as postgres.
ensure_no_login_default_privileges() {
  local database=$1 login=$2 entries
  if [[ $DRY_RUN == true ]] && ! owner_role_database_exists "$database"; then
    log "[dry-run] unchanged: no default privileges of $login in $database (the database does not exist yet)"
    return
  fi
  entries=$(owner_role_query "$database" "$database" "$login" "
    SELECT count(*)
    FROM pg_default_acl a
    JOIN pg_roles r ON r.oid = a.defaclrole
    CROSS JOIN LATERAL aclexplode(a.defaclacl) e
    JOIN pg_roles g ON g.oid = e.grantee
    WHERE r.rolname = :'login' AND g.rolname IN (:'role_ro', :'role_rw', :'owner_role')")

  if [[ ${entries:-0} == 0 ]]; then
    log "unchanged: no default privileges of $login in $database"
  else
    # REVOKE ALL per grantee and object type; an entry that equals the default afterwards is dropped by PostgreSQL
    owner_role_apply "$database" "$database" "$login" updated "default privileges of $login in $database removed" <<'SQL'
SELECT DISTINCT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I%s REVOKE ALL ON %s FROM %I',
  r.rolname,
  CASE WHEN a.defaclnamespace = 0 THEN '' ELSE format(' IN SCHEMA %I', n.nspname) END,
  CASE a.defaclobjtype
    WHEN 'r' THEN 'TABLES' WHEN 'S' THEN 'SEQUENCES' WHEN 'f' THEN 'FUNCTIONS'
    WHEN 'T' THEN 'TYPES' WHEN 'n' THEN 'SCHEMAS' WHEN 'L' THEN 'LARGE OBJECTS'
  END,
  g.rolname)
FROM pg_default_acl a
JOIN pg_roles r ON r.oid = a.defaclrole
LEFT JOIN pg_namespace n ON n.oid = a.defaclnamespace
CROSS JOIN LATERAL aclexplode(a.defaclacl) e
JOIN pg_roles g ON g.oid = e.grantee
WHERE r.rolname = :'login' AND g.rolname IN (:'role_ro', :'role_rw', :'owner_role')
\gexec
SQL
  fi
}

# ensure_login_works_as_owner_role <database> <login>: the complete model for a login with the role owner
ensure_login_works_as_owner_role() {
  ensure_session_role "$1" "$2" owner
  ensure_objects_owned_by_role "$1" "$2"
  ensure_no_login_default_privileges "$1" "$2"
}
