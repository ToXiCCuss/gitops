# Databases

PostgreSQL 18 runs on `docker01` (Ansible role `postgresql`). MariaDB is **not deployed** on any host since 2026-12-09 (it was never used): its roles, scripts (`scripts/mariadb/`) and `databases/mariadb.yaml` stay in the repository and the sections below describe them for a later deployment (host lists in `ansible/group_vars/all/main.yml`). Scripts in `scripts/postgresql/`, run on the host with `sudo`. With `PGHOST` set they connect over the network instead of the local socket (`scripts/lib/postgresql-connection.sh`), and with `VAULT_KUBERNETES_ROLE` they log in to Vault as a ServiceAccount: that is how they run in the new cluster. Tests: `tests/postgresql/*-test.sh`, need only Docker

## Script rules

- Databases and logins are only created through GitOps (`databases/postgresql.yaml`, `databases/mariadb.yaml`), never by hand with `CREATE DATABASE` or `CREATE USER`: only then do the roles, the passwords in Vault and the access of the backup login get set up
- Idempotent: second run reports `unchanged`; aborted runs are finished by running again
- Everything that changes something has `--dry-run` (read-only `list_user_roles.sh`, `audit_list.sh` have none)
- Errors stop the script; no password is ever printed
- Needs `sudo`, DB client, `openssl`; password-storing scripts also `curl`, `jq`
- Names match `^[a-z][a-z0-9_]*$` (max 52 characters)

## Passwords in Vault

`db_create.sh` and `user_create.sh` store the password of a **new** user in Vault (`databases/<dbms>/<user>`, keys `username`, `password`); existing users keep theirs. Vault is written first: unreachable Vault stops the script before anything is created.

| Item | Detail |
|---|---|
| Policy / AppRole | `databases-write` (create/update `databases/data/*`, delete `databases/metadata/*`, **no read**) / `dbadmin` (token 5 min), in `infra/kubectl/kube-vault-config.yaml` |
| Host files | `/etc/gitops/databases_role_id`, `databases_secret_id` ([setup](vault.md#approle-logins-of-the-hosts)) |
| Read a password | `vault kv get -field=password databases/postgresql/keycloak_owner` |
| Rotate | `user_password.sh <login>` (or `<database> <username>`); old values stay as Vault versions |
| CIDR binding | none (Vault sees a pod address) |

- Host can write/delete but not read: a leaked `secret_id` exposes no existing password, but can overwrite one. New `secret_id` cuts a leaked file off
- Backup login `backup`: after `reset` or a new password copy it into `docker/restic-backup` (`POSTGRES_PASSWORD`, `MARIADB_PASSWORD`) and redeploy `restic-backup`

### Script overview

Databases, application logins and people are declared in `databases/postgresql.yaml` and `databases/mariadb.yaml` ([Declared access](#declared-access)). `db_create`, `user_create`, `person_grant`, `person_revoke`, `db_delete`, `user_delete` (and for PostgreSQL `schema_create`) are a library in `scripts/<dbms>/lib/` that only `apply_declared.sh` runs (sourced functions, no scripts of their own); the table below names them by their file. Both `apply_declared.sh` share `scripts/lib/declared-apply.sh` (options, pull, metrics).

| Script | Purpose |
|---|---|
| `db_create.sh <name>` | database with roles `owner`/`rw`/`ro`, owner login |
| `user_create.sh <db> <user> <role>` | application login `<db>_<user>`; MariaDB: `ro`/`rw` only, owner access is `<db>_owner` |
| `user_password.sh` | rotate password |
| `schema_create.sh <db> <schema>` | PostgreSQL: `schemas:` of the file (`lib/schema_create.sh`), a schema with the privileges of the three roles |
| `list_user_roles.sh` | read only |
| `db_delete.sh`, `user_delete.sh` | **delete for good**, only through `removed:` of the file (refuses system databases) |

- `db_delete.sh` finds logins by membership in the database's three roles, not by name (`shop` does not take `shop_dev`'s logins); personal logins stay, they only lose the access to the deleted database (they may have others)
- Vault entry is deleted (all versions) **before** the login is dropped; if Vault refuses, the script stops with the login intact and can be repeated
- `user_delete.sh` also cleans up when the login is already gone; it refuses `<db>_owner` (goes with `db_delete.sh`) and personal logins (`person_revoke.sh`)
- `db_create.sh` and `user_create.sh` refuse a name that belongs to a personal login, so a person never gets owner or application access. `db_create.sh` (PostgreSQL) gives an existing `<db>_owner` the membership in `<db>_role_owner` it is missing
- A login name (application login `<db>_<user>` or person) must not end with `_owner`, `_role_ro`, `_role_rw`, `_role_owner` or `_role_person`: it would be taken for the owner login of a database or one of its roles (`user_create.sh`, `person_grant.sh`, `apply_declared.sh` refuse it before any change)
- The full login name `<db>_<user>` has at most 63 characters in PostgreSQL (longer role names would be cut without an error) and 80 in MariaDB; `apply_declared.sh` and `user_create.sh` refuse a longer one before any change
- Every role and login the file leads to needs a name of its own: the roles and the owner login of each database, the application logins, the people (MariaDB: with their role `<name>_role_person`), the removed logins, and the logins that exist without the file (PostgreSQL `postgres`, `backup`, `prometheus`; MariaDB `root`, `mysql`, `backup`, `prometheus`). Two databases can lead to the same name (login `b_c` of `a` and login `c` of `a_b` are both `a_b_c`; the owner login of a database `x_role` is the role `x_role_owner` of `x`), `apply_declared.sh` stops before any change. It also refuses the system databases (PostgreSQL `postgres`, `template0`, `template1` and names starting with `pg_`, also for people; MariaDB `mysql`, `sys`, `information_schema`, `performance_schema`)
- Deleting does not race with a pool that connects again: `db_delete` uses `DROP DATABASE … WITH (FORCE)`, `user_delete` and `person_revoke` set the login `NOLOGIN` before they terminate its sessions; `user_delete` hands over the objects with a `lock_timeout` of 5 s (a lock of the running app fails the run, the next one tries again). MariaDB: `user_delete`, `person_revoke` and `db_delete` lock the logins (`ACCOUNT LOCK`) and kill their sessions before the drop (`DROP USER` alone leaves them open with all their privileges, a pool keeps them for hours); `db_delete` also kills every session in the database and waits at most 5 s for a lock (`lock_wait_timeout`). A delete that stops after the lock and is then reverted in the file leaves no locked login behind: `db_create`, `user_create` and `person_grant` unlock (`ACCOUNT UNLOCK`, PostgreSQL `LOGIN`) a declared login on every run

### Role model (PostgreSQL)

Privileges belong to the three roles of a database, never to a login; a login only gets one role.

| Role | Privileges | Who gets it |
|---|---|---|
| `<db>_role_owner` | owns schema `public` and every object in it: all privileges incl. DDL. `CREATE`/`TEMPORARY` on the database only via `ownerPrivileges`; the database itself stays with `postgres` | only `<db>_owner`; applications that roll out DDL (Liquibase, apps that migrate at start) use it |
| `<db>_role_rw` | `SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables, `USAGE`, `SELECT` on sequences | applications without own DDL, people |
| `<db>_role_ro` | `SELECT` on tables and sequences | readers, people |

- `<db>_owner` works in its database **as** `<db>_role_owner` (`ALTER ROLE <login> IN DATABASE <db> SET role`, `session_user` is the login, `current_user` the role). Everything it creates belongs to the role, and the default privileges `FOR ROLE <db>_role_owner` give `rw` and `ro` their privileges on it
- `db_create.sh` keeps it that way on every run: objects a login still owns go to `<db>_role_owner` (`REASSIGN OWNED`, `lock_timeout` 5 s: a lock of the running app fails the run, the next one tries again), and default privileges `FOR ROLE <login>` from before are removed. `user_create.sh` makes `ro`/`rw` logins only
- People get `ro` or `rw` only. DDL by hand (exception): on `docker01` as `postgres` (`sudo -u postgres psql`) with `SET ROLE <db>_role_owner;` first, otherwise the objects belong to `postgres`; there are no personal superusers
- Dumps for a restore by the owner login leave owners and privileges out (`pg_dump --no-owner --no-privileges`): the restore runs as `<db>_role_owner`, so the model recreates them. A dump restored by `postgres` may keep them (restic-backup)

### Personal logins

People are declared under `people:` of `databases/<dbms>.yaml`; `apply_declared.sh` runs `person_grant`/`person_revoke` of `scripts/<dbms>/lib/` and drops logins made by hand. The behavior is the same in both:

- One login per person for all databases (no db prefix), `ro` or `rw` per database (`ro` in `shop`, `rw` in `billing`)
- Without database (`anna: {}`): the login without access
- Changing the role type moves the login; `owner` is not possible (that is `<db>_owner`)
- Password goes to Vault (`databases/<dbms>/<username>`)
- Only touches logins it created (marker: role comment; MariaDB: role `<username>_role_person` as default role, since MariaDB enables one default role per connection)
- A person taken out of `people:`: the login can no longer log in (PostgreSQL `NOLOGIN`, MariaDB `ACCOUNT LOCK`), its sessions end, the Vault entry is deleted and the login dropped

## Declared access

`databases/postgresql.yaml` declares databases, application logins and personal logins of `docker01`. `scripts/postgresql/apply_declared.sh` makes the server match it (via the scripts above). Needs `yq` and `jq` (installed by role `base`).

`databases/mariadb.yaml` does the same for MariaDB with `scripts/mariadb/apply_declared.sh`: the same keys (`databases:` with `logins:`, `people:`, `removed:`) without `ownerPrivileges` and `schemas` (a MariaDB database is its own schema). `databases: {}` is allowed, then the run only reports. The file comes from `sudo scripts/mariadb/export_declared.sh` on `docker01` (comments for databases without the roles of `db_create` and for logins not named `<db>_<name>`); the export of 2026-12-06 had no databases and no people. It has the key `people:`, so personal logins are made through the file only.

```yaml
databases:
  forgejo: {}
  developer_portal:
    ownerPrivileges: [create, temporary]   # database privileges of <db>_role_owner beyond db_create.sh
    schemas: [billing] # further schemas besides public, owned by <db>_role_owner
    logins:            # application logins <db>_<name>, role ro or rw (owner access: <db>_owner)
      reader: ro
people:                # personal logins, ro or rw per database
  robert:
    forgejo: rw
```

| Topic | Behavior |
|---|---|
| First time | `sudo scripts/<dbms>/export_declared.sh > databases/<dbms>.yaml` prints the real state (read only); databases without the `db_create.sh` roles get a comment, check before applying; `schemas:` lists only schemas of `schema_create` (default privileges `IN SCHEMA`), a schema the application made (`ownerPrivileges: [create]`) or one of another owner only gets a comment; commit the file. Also a check: the export of a server that matches the file has the same content |
| Apply | the timer applies it after a merge to `master` ([Automatic apply](#automatic-apply)); by hand `sudo scripts/<dbms>/apply_declared.sh --dry-run`, then without; each part reported as created/updated/unchanged |
| Removing access | automatic **only with the key `people:`** (unlisted personal logins dropped, unlisted databases revoked); without the key personal logins stay. `databases/postgresql.yaml` has the key: personal logins are made through the file only, one made by hand is dropped by the next run |
| `ownerPrivileges` | `create` (schemas) and/or `temporary` on the database; unlisted privileges are revoked. With `create`, default privileges give `ro`/`rw` `USAGE` on schemas the owner creates later (existing schemas stay closed) |
| `schemas` | further schemas besides `public` (refused: `public`, `pg_*`, `information_schema`, and `audit` of `audit_setup.sh`, which stays closed for the roles): created owned by `<db>_role_owner`, the grants and default privileges of `ro`, `rw` and owner are applied on every run, also to an existing schema. One taken out of the list is kept with its data (there is no delete); drop it by hand as `postgres` if needed |
| Deleting | only what the key `removed:` lists (below); undeclared databases/logins are only reported. `--prune` deletes undeclared databases (`db_delete.sh`), asks for each name and needs a terminal |
| `removed:` | `databases: [shop]` and `logins: {forgejo: [app]}` (`<database>: [<name>]`) are deleted for good by the timer: databases with all data, roles and logins (`db_delete.sh`), logins with their password in Vault (`user_delete.sh`, objects go to `<db>_role_owner`). A name that is declared **and** removed stops the run before anything changes; `<db>_owner` is removed only with its database; `postgres` and the templates are refused. The entries are idempotent and can be deleted once the timer ran |
| Backstage | reads the file to show databases and never writes to `master`; the templates "Request database access" and "Remove database access" open a pull request for an application login (`logins:`), a new database or a deletion (`removed:`), never for `people:`. Merge = live, as for every change of this file |

### Automatic apply

Timer `postgresql-apply.timer` (role `postgresql_apply`, `docker01`) runs `apply_declared.sh --pull --metrics-file ...` in `/root/gitops` every 3 hours 08:30-20:30 (`postgresql_apply_calendar`), half an hour after `gitops-deploy.timer`; `mariadb-apply.timer` (role `mariadb_apply`) does the same for `databases/mariadb.yaml` at 08:45-20:45 (`mariadb_apply_calendar`), so the two never pull the checkout at the same moment. A merge to `master` that changes `databases/<dbms>.yaml` is live on the server within 3 hours, **including every revoke** (`ownerPrivileges`, `people:`) **and every deletion** that `removed:` lists. **Rollback = `git revert` on `master`** (deleted data is only in the backup). A failed `git pull` (e.g. DNS) is tried 4 times, 30 seconds apart, before the run counts as failed. After the pull the script starts again, so the pulled file is applied with the pulled `apply_declared.sh` and `lib/`.

```bash
sudo ansible-playbook -i inventory.ini site.yml --tags postgresql_apply --check --diff   # in /root/gitops/ansible
sudo ansible-playbook -i inventory.ini site.yml --tags postgresql_apply
systemctl list-timers postgresql-apply.timer
journalctl -u postgresql-apply -n 100
sudo systemctl stop postgresql-apply.timer     # pause, e.g. while editing /root/gitops by hand
# MariaDB the same with --tags mariadb_apply, mariadb-apply.timer, journalctl -u mariadb-apply
```

| Topic | Detail |
|---|---|
| Never automatic | `--prune`: undeclared databases are only deleted by hand at a terminal. Undeclared databases and logins are only reported in the journal; only `removed:` deletes |
| Preconditions | AppRole files `/etc/gitops/databases_role_id`, `databases_secret_id`; without them the run is skipped |
| Pull fails | local changes or a commit not on `master` stop the run |
| Metrics | `/var/lib/prometheus/node-exporter/postgresql-apply.prom` and `mariadb-apply.prom`: `gitops_databases_apply_success`, `gitops_databases_last_run_timestamp_seconds`, `gitops_databases_last_success_timestamp_seconds`, `gitops_databases_revision_info{revision}`, each with the label `dbms` (`postgresql`, `mariadb`; the same metric from two files without it is an error of the collector) |
| Alerts | `kubernetes/monitoring/kubectl/alert-rules.yaml` (`databases-apply`, per `dbms`): `DatabasesApplyFailed` after 30 min, `DatabasesApplyStale`, `DatabasesApplyNeverReported` after 2 h, via Alertmanager to Discord |
| First rollout | merge to `master`, `git pull` on the host, run the Ansible command; `--dry-run` of `apply_declared.sh` first must report only `unchanged`. MariaDB: after the merge `sudo scripts/mariadb/export_declared.sh` on the host, commit its output as `databases/mariadb.yaml` (check the comments), then `--tags mariadb_apply`; until the Ansible run `DatabasesApplyNeverReported` fires for `mariadb` |
| Manual run | still allowed (`apply_declared.sh --dry-run`, then without); without `--metrics-file` it does not touch the metrics |
| Not covered | audit setup, the `backup` login (`backup_user_create.sh`) |

## PostgreSQL in the cluster

**Not deployed yet.** The manifests are in `kubernetes/parked/databases/`, which no Application reads, and belong to the new cluster ([concept](concepts/k3s-three-nodes.md)). Until the move PostgreSQL runs on `docker01`, and everything above applies there.

| Topic | Detail |
|---|---|
| Operator | CloudNativePG, `helm/cloudnative-pg.yaml` |
| Server | Cluster `postgresql` in the namespace `postgresql`, `kubectl/kube-postgresql.yaml`. PostgreSQL 18, official image, no extra extensions |
| Address | `postgresql-rw.postgresql.svc.cluster.local:5432`, always the primary |
| Superuser | `postgres`, password in the Secret `postgresql-superuser`. The operator creates it |
| Database `unused` | the operator insists on a first database. `apply_declared.sh` reports it as undeclared, that is fine |
| Databases and logins | CronJob `postgresql-apply`, every 30 minutes from 08:00 to 20:30, instead of the timer. Same file, same scripts, same rules: `removed:` deletes, never `--prune`. Suspended in Git until the move. A second run at the same time waits for the first one, at most 5 minutes |
| Passwords | Vault as before, the CronJob logs in with its ServiceAccount (Vault role `database_apply`, policy `databases-write`) |

```bash
kubectl -n postgresql create job --from=cronjob/postgresql-apply postgresql-apply-now   # apply now
kubectl -n postgresql logs -f job/postgresql-apply-now
kubectl -n postgresql exec -it postgresql-1 -c postgres -- psql                         # superuser, on the primary
```

### Loss of a node

With three instances, measured on 2026-12-26 in a local cluster (`tests/postgresql/failover-test.sh`):

| Case | What happens | What to do |
|---|---|---|
| Server is off | no writes for 70 to 80 s, 50 s of it until Kubernetes notices. About 2.5 minutes if that server also ran the active `kube-controller-manager`: another server takes over only after its lease (119 s until the lost node is noticed, `k3s_leader_election`). No confirmed row is lost. The old instance joins again when the server is back | nothing |
| Server is frozen: its processes stand still, its network still answers | a new primary is chosen as above, but the replica that is left hangs while it connects to the frozen server, PostgreSQL has no time limit for that. The new primary waits for its confirmation until the readiness probe gives the replica up: **no writes for about 3 minutes** | switch the frozen server off in the ZAP console. Deleting the pod of the replica shortens the wait to a few seconds |

```bash
kubectl -n postgresql get cluster postgresql                         # PRIMARY is the new one
kubectl -n postgresql get pods -o wide                               # the replica that is not on the frozen node
kubectl -n postgresql delete pod <replica>
```

When the frozen server comes back, the replica that hung on it may receive a last piece of data that the new primary does not know. The operator then fences it (event `ReplicaDiverged`), it stays `0/1` and the other two go on. Build it again, this deletes only the copy of this instance. Check first that it is not the primary:

```bash
kubectl -n postgresql get cluster postgresql -o jsonpath='{.status.currentPrimary}{"\n"}{.metadata.annotations}{"\n"}'
kubectl -n postgresql delete pvc <instance> --wait=false
kubectl -n postgresql delete pod <instance>
kubectl -n postgresql annotate cluster postgresql cnpg.io/fencedInstances-
```

The readiness probe asks for a replica that receives data (`streaming`) for 180 s. Do not shorten it below the time until a lost node is noticed: without a ready replica the operator chooses no new primary, and with the default of 30 s the writes did not come back at all. The same happens if Kubernetes itself is down for longer than that and the server of the primary does not return.

The operator does the failover, so it runs with two pods on different nodes. With one pod, a node that carried both the operator and the primary stopped the writes for more than 150 s, because Kubernetes replaces a pod of a lost node only after five minutes. The test puts both on one node on purpose.

A new instance copies the data only after the next checkpoint, that can take five minutes. `CHECKPOINT;` as the superuser starts it at once.

### Monitoring in the cluster

The manifests are in `kubernetes/parked/monitoring/kubectl/`. They move to `kubernetes/monitoring/kubectl/` together with the rest of the monitoring (part 4), not earlier: without the CRDs of Prometheus their sync fails.

- **Metrics:** exporter of CloudNativePG in every instance (`PodMonitor` `postgresql`), two queries of our own for locks and `pg_stat_statements` (`kube-postgresql-metrics.yaml`)
- **Dashboard:** same name and uid as the one for `docker01`, which it replaces. New are the rows "Primary and replicas" and "Jobs". The backup panels show every CronJob in the namespace `postgresql` with `backup` in its name, so the dump has to be named and placed like that
- **Alerts:** `PostgresNoPrimary`, `PostgresInstanceMissing`, `PostgresInstanceFenced`, `PostgresReplicaNotStreaming`, `PostgresReplicaLagging`, `DatabasesApplyStale`, `DatabasesApplyNeverSucceeded`. Test: `tests/monitoring/postgresql-alerts-test.sh`

At the same time remove what reads `docker01`: `dashboard-postgresql.yaml`, the rules `postgresql` and `databases-apply` in `alert-rules.yaml`, the scrape job `postgres-exporter` in `helm/prometheus.yaml`. In `dashboard-status.yaml` `pg_up` becomes `cnpg_collector_up`.

### Move to the cluster

Tested by `tests/postgresql/move-test.sh`. The roles come over with the hashes of their passwords, so no app needs a new one. The nightly dumps do not have them.

Before: the apps are stopped, Vault is restored, the CronJob `postgresql-apply` is suspended (`suspend: true` in Git) and never ran in this PostgreSQL (it would create the logins with new passwords), and the operator has started PostgreSQL. On the PC, with the context of the new cluster (check it first):

```bash
target() { kubectl -n postgresql exec -i postgresql-1 -c postgres -- psql --no-psqlrc -q -v ON_ERROR_STOP=1 "$@"; }
set -o pipefail

ssh root@docker01 /root/gitops/scripts/postgresql/export_roles.sh | target --single-transaction
for database in er_launcher er_launcher_dev developer_portal forgejo keycloak edgerunner edgerunner_dev; do
  target -c "CREATE DATABASE \"$database\"" </dev/null || break
  ssh -n root@docker01 "sudo -u postgres pg_dump $database" | target --single-transaction -d "$database" || break
done
```

- Then run the CronJob once: it must succeed and report nothing as `created` or `stored`. Only then switch it on: remove `suspend: true` from `kube-postgresql-apply.yaml` with a commit
- **After a rehearsal, or when the import of the roles failed,** start with an empty PostgreSQL: `suspend: true` is back in Git, `kubectl -n postgresql delete cluster postgresql` (**deletes all databases of the new cluster**, Argo CD creates an empty one; check the context first), and restore Vault again, because the rehearsal may have stored new passwords
- The hashes are secrets: they go through the pipe only, never into a file. `export_roles.sh` refuses a terminal
- No `pg_dump --create`: the locale of `docker01` may be missing in the image. The new server uses `C.UTF-8`: umlauts work in `lower()` and `ILIKE`, but texts are sorted by code point, so upper case comes before lower case and umlauts come after `z`
- A step failed: delete the database (`DROP DATABASE`) and repeat it from there. The roles stay

## MariaDB

Role sets `bind-address` and `event_scheduler = ON` (`/etc/mysql/mariadb.conf.d/60-gitops.cnf`). Port 3306 open for `172.16.0.0/12` only.

| Script | Purpose |
|---|---|
| `audit_setup.sh [--dry-run] <db> [months]` | `audit_log` (monthly partitions) + helper procedures + daily event that adds months and drops partitions older than retention (default 6). Re-run to change retention; data is kept |
| `audit_enable.sh [--dry-run] <db> <table> ...` | triggers log old/new values of INSERT/UPDATE/DELETE; re-run after a column change. Record id = primary key (`-` joined), `NULL` without. No-op UPDATEs not logged |
| `audit_disable.sh [--dry-run] <db> <table> ...` | removes triggers; logged rows stay until retention drops them |
| `audit_list.sh <db>` | audited tables, retention, partitions with row counts |
| `backup_user_create.sh [reset]` | read-only backup login (always `backup`, host `%`): `SELECT`, `SHOW VIEW`, `TRIGGER`, `EVENT`, `LOCK TABLES` per database (not on `*.*`: that would open `mysql` with the password hashes) and `SELECT` on `mysql.proc` for the routines; `db_create.sh` grants a new database, `db_delete.sh` revokes; a grant on `*.*` from before is revoked; password to Vault `databases/mariadb/backup` |

- Role model: MariaDB has no owners of tables. `db_create.sh` grants the privileges of `<db>_role_ro`, `_rw` and `_owner` on `` `<db>`.* ``, so they cover every table, also those a login creates later; nothing to hand over as in [PostgreSQL](#role-model-postgresql)
- `<db>_role_ro` has `SELECT` and `SHOW VIEW` only: `TRIGGER` would let a reader drop the triggers of the application (also the audit triggers) and `LOCK TABLES` block every write. `db_create.sh` revokes both from roles that still have them. Readers dump with `mariadb-dump --single-transaction` (without it the dump needs `LOCK TABLES`), the dump has no triggers; the `backup` login dumps everything
- Views, routines, triggers and events run with the privileges of their `DEFINER`, the login that created them (`SQL SECURITY DEFINER`). In that context MariaDB does not enable the default role of the login (tested with 11.4): views and events of a login whose privileges come from `<db>_role_owner` fail ("definer/invoker of view lack rights", event "Access denied"), even for the login itself; procedures and triggers worked. So `db_create.sh` grants `<db>_owner` the privileges of `<db>_role_owner` also directly (`ALL PRIVILEGES ON <db>.*`): its views and events work without `DEFINER = CURRENT_ROLE`, the application need not know it. It is the only login with owner access, `user_create.sh` makes `ro`/`rw` logins only
- `user_delete.sh` refuses to drop a login that is the `DEFINER` of objects and lists them: recreate them with `DEFINER = CURRENT_ROLE` or another `DEFINER`, or drop them first. Objects of `audit_setup.sh`/`audit_enable.sh` belong to `root@localhost`
- Audit log lives in the database (`db_delete.sh` takes it along), holds personal data in clear text; roles of `db_create.sh` can change it
- Costs one extra INSERT (all columns as JSON) per audited write: enable only where history is needed
- Partition `p_future` catches rows without a monthly partition; a stopped event scheduler only leaves partitions unmaintained
- **Monitoring:** removed on 2026-12-09 (scrape job `mysqld-exporter`, alert `MariaDBDown`). The role `mariadb_exporter` stays (`prometheus-mysqld-exporter`, port 9104, user `prometheus@localhost` via socket); to monitor MariaDB again restore the scrape job in `kubernetes/monitoring/helm/prometheus.yaml` and the alert from git history
- **Dashboard:** `dashboard-mariadb.yaml` was removed on 2026-12-09 and restored the same day (folder Databases). It shows no data while MariaDB is not deployed and the scrape job `mysqld-exporter` is gone: its panels read `mysqld_*` metrics of that job. The tile "MariaDB" of the Status dashboard stays removed (restore it from git history together with the scrape job)
- **Backups:** `restic-backup` dumps with `mariadb-dump` once `MARIADB_PASSWORD` is in `docker/restic-backup`, see [backup-services.md](backup-services.md#database-dumps). `mariabackup` (physical) is for later

## PostgreSQL

Audit log as for MariaDB, without extensions (since 2026-12-25). The role `postgresql` still installs `pg_cron` and `pg_partman` on `docker01`, nothing here uses them any more; they go with the server.

| Script | Purpose |
|---|---|
| `audit_setup.sh [--dry-run] <db> [months]` | schema `audit` with `audit.audit_log` (monthly partitions in UTC + default partition), trigger function, `audit.settings` (retention, default 6 months) and `audit.maintain_partitions()`. Re-run to change retention |
| `audit_enable.sh [--dry-run] <db> <table> ...` | triggers write old/new row as JSON. Tables: `name` (schema `public`) or `schema.name`. Re-run after a primary key change |
| `audit_disable.sh [--dry-run] <db> <table> ...` | removes triggers |
| `audit_list.sh <db>` | audited tables, retention, partitions with size and rows |
| `export_roles.sh` | roles with their password hashes for [the move](#move-to-the-cluster), read only |
| `backup_user_create.sh [reset]` | login `backup` (fixed name, `db_create.sh` grants it `CONNECT` on new databases) with `pg_read_all_data` + `CONNECT` on all databases; password to Vault `databases/postgresql/backup` |

- Application roles of `db_create.sh` cannot read or change `audit.audit_log`; the trigger function runs as its owner. `postgres` and the backup role can read it
- `apply_declared.sh` runs `audit.maintain_partitions()` at the end of every run in each declared database that has it (`lib/audit_maintain.sh`): this month and three ahead are created, months older than the retention dropped. If it does not run for months, the default partition keeps logging, and the next run moves the rows into their months
- The function runs as the superuser, so it is skipped if the schema `audit` or the function belongs to anybody else (`skipped: audit partitions of <db>`)
- PostgreSQL accepts connections from every address (`pg_hba.conf` `0.0.0.0/0`, `listen_addresses = '*'`): the firewall allows only the Docker network for 5432
- **Monitoring:** role `postgres_exporter` (port 9187, peer login as DB role `prometheus` with `pg_monitor`, extension `pg_stat_statements`, extra collectors in `postgres_exporter_collectors`), `pg_up` for alerts
- **Dashboard:** own build in `kubernetes/monitoring/kubectl/dashboard-postgresql.yaml` (folder Databases, uid `postgresql`): sessions and locks, throughput, storage and transaction ID age, checkpoints, `pg_stat_statements` top 10, exporter health. Replaces the import 9628. The SQL text of a statement is not exported (only the Query ID), look it up in `pg_stat_statements`
