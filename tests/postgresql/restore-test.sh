#!/usr/bin/env bash
# The restore of docs/databases.md, section "Restore into the cluster": data and logins of another server arrive from its
# restic backup, every login keeps its password. Needs what lib/cluster.sh names.
# Usage: restore-test.sh (KEEP_TEST_CLUSTER=1 keeps the cluster for the next test)
set -euo pipefail

# shellcheck source=lib/containers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/containers.sh"
# shellcheck source=lib/cluster.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster.sh"
# shellcheck source=lib/vault-and-git.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/vault-and-git.sh"
# shellcheck source=lib/apply-job.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/apply-job.sh"

readonly SOURCE="gitops-test-move-source"
readonly BACKUP="gitops-test-restic"
readonly RESTIC_TEST_PASSWORD="only-for-this-test"
readonly OLD_PASSWORD="old-password-of-this-test"
mapfile -t DATABASES < <(python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
print("\n".join(yaml.safe_load(open(sys.argv[1], encoding="utf-8"))["databases"]))' "$(native_path "$REPOSITORY_ROOT/databases/postgresql.yaml")")
readonly DATABASES
readonly AUDITED_DATABASE="edgerunner"

source_sql() { docker exec "$SOURCE" psql -h 127.0.0.1 -U postgres -qAt -v ON_ERROR_STOP=1 -d "$1" -c "$2" 2>&1; }

# as_login <login> <database> <statement>: on the target, with the password the login had on the source
as_login() {
  kube exec "$CLIENT_POD" -- env PGPASSWORD="$OLD_PASSWORD" psql -qAt -v ON_ERROR_STOP=1 -U "$1" -d "$2" -c "$3" 2>&1
}

# A server like the one before the cluster, whose locale the image of the cluster does not have
fill_source() {
  local database
  docker run -d --name "$SOURCE" -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_PASSWORD=source -e LANG=en_US.utf8 "$HOST_IMAGE" >/dev/null
  copy_repository "$SOURCE"
  stub_vault "$SOURCE"
  wait_for_postgres "$SOURCE"
  docker exec "$SOURCE" sh -c "sed -i 's/^people: {}/people: {anna: {forgejo: ro}}/' $WORK_DIR/databases/postgresql.yaml && $WORK_DIR/scripts/postgresql/apply_declared.sh" >/dev/null 2>&1
  source_sql postgres "ALTER ROLE anna PASSWORD '$OLD_PASSWORD'" >/dev/null
  for database in "${DATABASES[@]}"; do
    source_sql postgres "ALTER ROLE ${database}_owner PASSWORD '$OLD_PASSWORD'" >/dev/null
    docker exec "$SOURCE" psql -h 127.0.0.1 -qAt -U "${database}_owner" -d "$database" \
      -c "CREATE TABLE thing (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name text)" \
      -c "INSERT INTO thing (name) SELECT 'Käse ' || n FROM generate_series(1, 500) n" >/dev/null
  done
  docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/audit_setup.sh" "$AUDITED_DATABASE" >/dev/null 2>&1
  docker exec "$SOURCE" "$WORK_DIR/scripts/postgresql/audit_enable.sh" "$AUDITED_DATABASE" thing >/dev/null 2>&1
  source_sql "$AUDITED_DATABASE" "UPDATE thing SET name = 'changed' WHERE id = 1" >/dev/null
}

# The backup of the old server: the dumps, and the roles in a snapshot of their own. On the disk of a node, the test has no S3
make_backup() {
  local database
  docker exec "$SOURCE" sh -c "mkdir -p /backup/roles /backup/dump/postgresql && $WORK_DIR/scripts/postgresql/export_roles.sh | cat >/backup/roles/roles.sql
    sudo -u postgres pg_dumpall --globals-only --no-role-passwords >/backup/dump/postgresql/globals.sql"
  for database in postgres "${DATABASES[@]}"; do
    docker exec "$SOURCE" sh -c "sudo -u postgres pg_dump $database >/backup/dump/postgresql/$database.sql"
  done
  docker run -d --name "$BACKUP" -e RESTIC_REPOSITORY=/repository -e RESTIC_PASSWORD="$RESTIC_TEST_PASSWORD" alpine:3.25 sleep infinity >/dev/null
  docker exec "$BACKUP" apk add --no-cache -q restic
  docker exec "$SOURCE" tar -C /backup -cf - . | docker exec -i "$BACKUP" tar -C / -xf -
  docker exec "$BACKUP" sh -c 'restic init -q && restic backup -q --tag postgresql /dump/postgresql && restic backup -q --tag postgresql-roles /roles'
  docker exec "$BACKUP" tar -C / -cf - repository | docker exec -i "${CLUSTER_NODES[0]}" sh -c 'rm -rf /tmp/repository && tar -C /tmp -xf -'
}

# deploy_job_with_repository <manifest>: as it is, with the repository on the disk of the node
deploy_job_with_repository() {
  kube create secret generic postgresql-backup --from-literal=RESTIC_PASSWORD="$RESTIC_TEST_PASSWORD" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  python -I -c 'import sys, yaml
sys.stdout.reconfigure(newline="\n")
job = next(o for o in yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")) if o["kind"] == "CronJob")
job["spec"]["suspend"] = True
pod = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]
pod["nodeName"] = sys.argv[2]
pod["volumes"].append({"name": "repository", "hostPath": {"path": "/tmp/repository"}})
container = pod["containers"][0]
container["volumeMounts"].append({"name": "repository", "mountPath": "/repository"})
for variable in container["env"]:
    if variable["name"] == "RESTIC_REPOSITORY": variable["value"] = "/repository"
print(yaml.safe_dump(job))' "$(native_path "$MANIFESTS/kubectl/$1")" "${CLUSTER_NODES[0]}" | kubectl apply -f - >/dev/null
}

check_guard() {
  assert_equals "before the restore the CronJob refuses" Failed "$(run_apply_job before-the-restore)"
  assert_contains "with the reason" "restore the backup first" "$(kube logs job/before-the-restore 2>&1)"
  assert_equals "and creates no login" 0 "$(cluster_sql postgres "SELECT count(*) FROM pg_roles WHERE rolcanlogin AND rolname LIKE '%\_owner'")"
  assert_equals "and stores no password" "" "$(vault_password keycloak_owner || true)"
}

# A run that was killed in the middle leaves an unfinished database
check_restore() {
  local output
  cluster_sql postgres "CREATE DATABASE keycloak_restoring" >/dev/null
  assert_equals "the restore succeeds" Complete "$(run_job restore-now postgresql-restore)"
  output=$(kube logs job/restore-now 2>&1)
  assert_equals "every database is restored" "${#DATABASES[@]}" "$(grep -c '^restored: database' <<<"$output")"
  assert_equals "nothing unfinished is left" 0 "$(cluster_sql postgres "SELECT count(*) FROM pg_database WHERE datname LIKE '%\_restoring'")"
  assert_not_contains "no password hash in the log" "SCRAM-SHA-256" "$output"
}

check_second_restore() {
  local output
  cluster_sql forgejo "DELETE FROM thing WHERE id = 1" >/dev/null
  assert_equals "a second restore succeeds" Complete "$(run_job restore-again postgresql-restore)"
  output=$(kube logs job/restore-again 2>&1)
  assert_equals "and restores nothing" 0 "$(grep -c '^restored:' <<<"$output" || true)"
  assert_equals "and leaves the data alone" 499 "$(cluster_sql forgejo "SELECT count(*) FROM thing")"
}

check_data_and_logins() {
  local database
  for database in "${DATABASES[@]}"; do
    assert_equals "$database: its owner logs in with the old password and reads all rows" "$(source_sql "$database" "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")" \
      "$(as_login "${database}_owner" "$database" "SELECT md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")"
    assert_equals "$database: the table belongs to the role" "${database}_role_owner" \
      "$(cluster_sql "$database" "SELECT tableowner FROM pg_tables WHERE tablename = 'thing'")"
  done
  assert_equals "a new row gets the next id" 501 "$(as_login keycloak_owner keycloak "INSERT INTO thing (name) VALUES ('new') RETURNING id")"
  assert_equals "the owner works as the role" "keycloak_role_owner" "$(as_login keycloak_owner keycloak "SELECT current_user")"
  assert_equals "the personal login reads" 500 "$(as_login anna forgejo "SELECT count(*) FROM thing")"
  assert_contains "the personal login does not write" "permission denied" "$(as_login anna forgejo "DELETE FROM thing" || true)"
  assert_contains "the personal login stays out of other databases" "permission denied" "$(as_login anna keycloak "SELECT 1" || true)"
}

check_audit_log() {
  as_login edgerunner_owner "$AUDITED_DATABASE" "UPDATE thing SET name = 'again' WHERE id = 1" >/dev/null
  assert_equals "the audit log has the old and the new entry" "changed again" \
    "$(cluster_sql "$AUDITED_DATABASE" "SELECT string_agg(new_data ->> 'name', ' ' ORDER BY id) FROM audit.audit_log")"
}

check_apply_run() {
  local result output
  commit_to_git "sed -i 's/^people: {}/people: {anna: {forgejo: ro}}/' databases/postgresql.yaml"
  result=$(run_apply_job after-the-restore)
  output=$(kube logs job/after-the-restore 2>&1)
  assert_equals "the CronJob succeeds" Complete "$result"
  assert_equals "the CronJob creates nothing and sets no password" "" "$(grep -E '^(created|stored)' <<<"$output" || true)"
}

all_data() {
  local database
  for database in "${DATABASES[@]}"; do
    echo "$database $(cluster_sql "$database" "SELECT count(*), md5(string_agg(id || name, ',' ORDER BY id)) FROM thing")"
  done
}

# What happens after a total loss: the backup comes from a server of the operator and goes into a new one
check_backup_of_this_cluster() {
  local before
  before=$(all_data)
  assert_equals "a run of postgresql-apply is refused while a restore is not finished" Failed "$(
    cluster_sql postgres "CREATE DATABASE news_restoring" >/dev/null
    run_apply_job during-a-restore)"
  assert_contains "with the reason" "restore is not finished" "$(kube logs job/during-a-restore 2>&1)"
  cluster_sql postgres "DROP DATABASE news_restoring" >/dev/null

  assert_equals "the backup of this cluster succeeds" Complete "$(run_job backup-now postgresql-backup)"
  delete_databases_of_earlier_test
  apply_manifest "$MANIFESTS/kubectl/kube-postgresql.yaml"
  wait_until_ready
  start_client_pod
  assert_equals "a new cluster is empty" 0 "$(cluster_sql postgres "SELECT count(*) FROM pg_database WHERE datname = 'forgejo'")"
  assert_equals "its backup can be restored into a new cluster" Complete "$(run_job restore-new-cluster postgresql-restore)"
  assert_equals "with all data" "$before" "$(all_data)"
  assert_equals "postgresql-apply runs afterwards" Complete "$(run_apply_job after-the-new-cluster)"
  assert_equals "and creates nothing and sets no password" "" "$(kube logs job/after-the-new-cluster 2>&1 | grep -E '^(created|stored)' || true)"
  assert_equals "a login works with its password, as the role" keycloak_role_owner "$(as_login keycloak_owner keycloak "SELECT current_user")"
}

main() {
  CONTAINERS+=("$SOURCE" "$BACKUP")
  build_test_images
  create_test_cluster
  trap 'remove_containers; clean_up_cluster_test' EXIT
  delete_databases_of_earlier_test
  fill_source &
  local filling=$!
  REQUIRE_EXISTING_LOGINS=true deploy_apply_job
  wait "$filling" || { log "the source does not start"; exit 1; }
  make_backup
  deploy_job_with_repository kube-postgresql-restore.yaml
  deploy_job_with_repository kube-postgresql-backup.yaml

  check_guard
  check_restore
  assert_equals "the superuser still logs in with the Secret of the operator" postgres "$(cluster_sql postgres "SELECT current_user")"
  check_apply_run
  check_data_and_logins
  check_audit_log
  check_second_restore
  check_backup_of_this_cluster
  finish_tests
}

main "$@"
