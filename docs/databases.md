# Databases

PostgreSQL 18 runs in the cluster as two servers, see [PostgreSQL in the cluster](#postgresql-in-the-cluster) and [The server of dev](#the-server-of-dev). The scripts in `scripts/postgresql/` run in its CronJobs: with `PGHOST` set they connect over the network (`scripts/lib/postgresql-connection.sh`), and with `VAULT_KUBERNETES_ROLE` they log in to Vault as a ServiceAccount. Tests: `tests/postgresql/*-test.sh`, need only Docker.

## Script rules

- Databases and logins are only created through GitOps (`databases/postgresql.yaml`, for dev `databases/postgresql-dev.yaml`), never by hand with `CREATE DATABASE` or `CREATE USER`: only then do the roles and the passwords in Vault get set up
- Idempotent: second run reports `unchanged`; aborted runs are finished by running again
- Everything that changes something has `--dry-run` (read-only `list_user_roles.sh`, `audit_list.sh` have none)
- Errors stop the script; no password is ever printed
- Needs the PostgreSQL client and `openssl`; password-storing scripts also `curl`, `jq`
- Names match `^[a-z][a-z0-9_]*$` (max 52 characters)

## From your device

Any database client over NetBird (`infra/kubectl/kube-netbird-postgresql.yaml`, `kube-netbird-postgresql-dev.yaml`), nothing is public:

| Field | Value |
|---|---|
| Host, port | `postgresql-rw.pcloud.rjst.de`, for dev `postgresql-dev-rw.pcloud.rjst.de`, 5432. Always the primary |
| Login | your personal login ([personal logins](#personal-logins)), or `<db>_owner`, which may change and delete everything in its database |
| Password | Vault `databases/postgresql/<login>`, for dev `databases/postgresql-dev/<login>` |
| SSL | `require`. The certificate comes from the operator's own CA, so not `verify-full` |

Needs the policy `k8s-users` -> `kubernetes-databases` ([netbird.md](netbird.md#configuration-for-kubernetes)). A failover ends the connection, connect again.

## Passwords in Vault

`db_create.sh` and `user_create.sh` store the password of a **new** user in Vault (`databases/<dbms>/<user>`, keys `username`, `password`); existing users keep theirs. Vault is written first: unreachable Vault stops the script before anything is created.

| Item | Detail |
|---|---|
| Policy / login | `databases-write` (create/update `databases/data/*`, delete `databases/metadata/*`, **no read**) / Kubernetes role `database_apply` (token 5 min), in `infra/kubectl/kube-vault-config.yaml` |
| Read a password | `vault kv get -field=password databases/postgresql/keycloak_owner` |
| Rotate | `user_password.sh <login>` (or `<database> <username>`); old values stay as Vault versions |
| CIDR binding | none (Vault sees a pod address) |

- The job can write and delete but not read: it exposes no existing password, but could overwrite one

### Script overview

Databases, application logins and people are declared in `databases/postgresql.yaml` ([Declared access](#declared-access)). `db_create`, `user_create`, `person_grant`, `person_revoke`, `db_delete`, `user_delete` and `schema_create` are a library in `scripts/postgresql/lib/` that only `apply_declared.sh` runs (sourced functions, no scripts of their own); the table below names them by their file. Its options, pull and metrics are in `scripts/lib/declared-apply.sh`.

| Script | Purpose |
|---|---|
| `db_create.sh <name>` | database with roles `owner`/`rw`/`ro`, owner login |
| `user_create.sh <db> <user> <role>` | application login `<db>_<user>` |
| `user_password.sh` | rotate password |
| `schema_create.sh <db> <schema>` | PostgreSQL: `schemas:` of the file (`lib/schema_create.sh`), a schema with the privileges of the three roles |
| `list_user_roles.sh` | read only |
| `db_delete.sh`, `user_delete.sh` | **delete for good**, only through `removed:` of the file (refuses system databases) |

- `db_delete.sh` finds logins by membership in the database's three roles, not by name (`shop` does not take `shop_dev`'s logins); personal logins stay, they only lose the access to the deleted database (they may have others)
- Vault entry is deleted (all versions) **before** the login is dropped; if Vault refuses, the script stops with the login intact and can be repeated
- `user_delete.sh` also cleans up when the login is already gone; it refuses `<db>_owner` (goes with `db_delete.sh`) and personal logins (`person_revoke.sh`)
- `db_create.sh` and `user_create.sh` refuse a name that belongs to a personal login, so a person never gets owner or application access. `db_create.sh` (PostgreSQL) gives an existing `<db>_owner` the membership in `<db>_role_owner` it is missing
- A login name (application login `<db>_<user>` or person) must not end with `_owner`, `_role_ro`, `_role_rw`, `_role_owner` or `_role_person`: it would be taken for the owner login of a database or one of its roles (`user_create.sh`, `person_grant.sh`, `apply_declared.sh` refuse it before any change)
- The full login name `<db>_<user>` has at most 63 characters (PostgreSQL would cut a longer role name without an error); `apply_declared.sh` and `user_create.sh` refuse a longer one before any change
- Every role and login the file leads to needs a name of its own: the roles and the owner login of each database, the application logins, the people, the removed logins, and the logins that the backup leaves out (`postgres`, `prometheus`, `backup`). Two databases can lead to the same name (login `b_c` of `a` and login `c` of `a_b` are both `a_b_c`; the owner login of a database `x_role` is the role `x_role_owner` of `x`), `apply_declared.sh` stops before any change. It also refuses the system databases (`postgres`, `template0`, `template1` and names starting with `pg_`, also for people)
- Deleting does not race with a pool that connects again: `db_delete` uses `DROP DATABASE … WITH (FORCE)`, `user_delete` and `person_revoke` set the login `NOLOGIN` before they terminate its sessions; `user_delete` hands over the objects with a `lock_timeout` of 5 s (a lock of the running app fails the run, the next one tries again). A delete that stops after the lock and is then reverted in the file leaves no locked login behind: `db_create`, `user_create` and `person_grant` unlock (`LOGIN`) a declared login on every run

### Role model (PostgreSQL)

Privileges belong to the three roles of a database, never to a login; a login only gets one role.

| Role | Privileges | Who gets it |
|---|---|---|
| `<db>_role_owner` | owns schema `public` and every object in it: all privileges incl. DDL. `CREATE`/`TEMPORARY` on the database only via `ownerPrivileges`; the database itself stays with `postgres` | only `<db>_owner`; applications that roll out DDL (Liquibase, apps that migrate at start) use it |
| `<db>_role_rw` | `SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables, `USAGE`, `SELECT` on sequences | applications without own DDL, people |
| `<db>_role_ro` | `SELECT` on tables and sequences | readers, people |

- `<db>_owner` works in its database **as** `<db>_role_owner` (`ALTER ROLE <login> IN DATABASE <db> SET role`, `session_user` is the login, `current_user` the role). Everything it creates belongs to the role, and the default privileges `FOR ROLE <db>_role_owner` give `rw` and `ro` their privileges on it
- `db_create.sh` keeps it that way on every run: objects a login still owns go to `<db>_role_owner` (`REASSIGN OWNED`, `lock_timeout` 5 s: a lock of the running app fails the run, the next one tries again), and default privileges `FOR ROLE <login>` from before are removed. `user_create.sh` makes `ro`/`rw` logins only
- People get `ro` or `rw` only. DDL by hand (exception): as `postgres` ([psql on the primary](#postgresql-in-the-cluster)) with `SET ROLE <db>_role_owner;` first, otherwise the objects belong to `postgres`; there are no personal superusers
- Dumps for a restore by the owner login leave owners and privileges out (`pg_dump --no-owner --no-privileges`): the restore runs as `<db>_role_owner`, so the model recreates them. A dump restored by `postgres` keeps them

### Personal logins

People are declared under `people:` of `databases/<dbms>.yaml`; `apply_declared.sh` runs `person_grant`/`person_revoke` of `scripts/<dbms>/lib/` and drops logins made by hand. The behavior is the same in both:

- One login per person for all databases (no db prefix), `ro` or `rw` per database (`ro` in `shop`, `rw` in `billing`)
- Without database (`anna: {}`): the login without access
- Changing the role type moves the login; `owner` is not possible (that is `<db>_owner`)
- Password goes to Vault (`databases/<dbms>/<username>`)
- Only touches logins it created (marker: role comment)
- A person taken out of `people:`: the login can no longer log in (`NOLOGIN`), its sessions end, the Vault entry is deleted and the login dropped

## Declared access

`databases/postgresql.yaml` declares databases, application logins and personal logins. `scripts/postgresql/apply_declared.sh` makes the server match it (via the scripts above). Needs `yq` and `jq`.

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
| Apply | the CronJob applies it after a merge to `master` ([Automatic apply](#automatic-apply)); each part reported as created/updated/unchanged |
| Removing access | automatic **only with the key `people:`** (unlisted personal logins dropped, unlisted databases revoked); without the key personal logins stay. `databases/postgresql.yaml` has the key: personal logins are made through the file only, one made by hand is dropped by the next run |
| `ownerPrivileges` | `create` (schemas) and/or `temporary` on the database; unlisted privileges are revoked. With `create`, default privileges give `ro`/`rw` `USAGE` on schemas the owner creates later (existing schemas stay closed) |
| `schemas` | further schemas besides `public` (refused: `public`, `pg_*`, `information_schema`, and `audit` of `audit_setup.sh`, which stays closed for the roles): created owned by `<db>_role_owner`, the grants and default privileges of `ro`, `rw` and owner are applied on every run, also to an existing schema. One taken out of the list is kept with its data (there is no delete); drop it by hand as `postgres` if needed |
| Deleting | only what the key `removed:` lists (below); undeclared databases/logins are only reported. `--prune` deletes undeclared databases (`db_delete.sh`), asks for each name and needs a terminal |
| `removed:` | `databases: [shop]` and `logins: {forgejo: [app]}` (`<database>: [<name>]`) are deleted for good by the CronJob: databases with all data, roles and logins (`db_delete.sh`), logins with their password in Vault (`user_delete.sh`, objects go to `<db>_role_owner`). A name that is declared **and** removed stops the run before anything changes; `<db>_owner` is removed only with its database; `postgres` and the templates are refused. The entries are idempotent and can be deleted once the job ran |
| Backstage | reads the file to show databases and never writes to `master`; the templates "Request database access" and "Remove database access" open a pull request for an application login (`logins:`), a new database or a deletion (`removed:`), never for `people:`. Merge = live, as for every change of this file |

### Automatic apply

CronJob `postgresql-apply` in the namespace `postgresql`, every 30 minutes from 08:00 to 20:30. A merge to `master` that changes `databases/postgresql.yaml` is live with the next run, **including every revoke** (`ownerPrivileges`, `people:`) **and every deletion** that `removed:` lists. **Rollback = `git revert` on `master`** (deleted data is only in the backup).

| Topic | Detail |
|---|---|
| Never automatic | `--prune`. Undeclared databases and logins are only reported in the log, only `removed:` deletes |
| Pause | `suspend: true` in `kube-postgresql-apply.yaml` with a commit |
| Not covered | audit setup |

## PostgreSQL in the cluster

`kubernetes/databases/` ([concept](concepts/k3s-three-nodes.md)): three instances, one per node.

| Topic | Detail |
|---|---|
| Operator | CloudNativePG, `helm/cloudnative-pg.yaml` |
| Server | Cluster `postgresql` in the namespace `postgresql`, `kubectl/kube-postgresql.yaml`. PostgreSQL 18, official image, no extra extensions |
| Address | `postgresql-rw.postgresql.svc.cluster.local:5432`, always the primary |
| Access | NetworkPolicy `kube-postgresql-network-policy.yaml`: only the listed namespaces connect, a new app needs its namespace there. Without it the connection runs into a timeout |
| Superuser | `postgres`, password in the Secret `postgresql-superuser`. The operator creates it |
| Database `unused` | the operator insists on a first database. `apply_declared.sh` reports it as undeclared, that is fine |
| Databases and logins | CronJob `postgresql-apply`, see [Automatic apply](#automatic-apply). It refuses an empty server (`REQUIRE_EXISTING_LOGINS`): new logins would get new passwords. A second run at the same time waits for the first one, at most 5 minutes |
| Passwords | Vault as before, the CronJob logs in with its ServiceAccount (Vault role `database_apply`, policy `databases-write`) |

```bash
kubectl -n postgresql create job --from=cronjob/postgresql-apply postgresql-apply-now   # apply now
kubectl -n postgresql logs -f job/postgresql-apply-now
kubectl -n postgresql exec -it postgresql-1 -c postgres -- psql                         # superuser, on the primary
```

### The server of dev

A second server with the same setup holds the databases of the `dev` apps and gets every new version of PostgreSQL first ([updates.md](updates.md#major-version-of-postgresql), [concept](concepts/postgresql-dev.md)). Everything on this page applies to both. The differences:

| | prod and platform | dev |
|---|---|---|
| Namespace | `postgresql` | `postgresql-dev` |
| Manifests in `databases/kubectl/` | `kube-postgresql*.yaml` | `kube-postgresql-dev*.yaml` |
| Address in the cluster | `postgresql-rw.postgresql.svc.cluster.local` | `postgresql-rw.postgresql-dev.svc.cluster.local` |
| Declared in | `databases/postgresql.yaml` | `databases/postgresql-dev.yaml` |
| Names of the databases | | the same as in prod. In a database client only the address tells them apart: name the connections clearly |
| Passwords in Vault | `databases/postgresql/` | `databases/postgresql-dev/` |
| Backup repository | `databases/restic` | `databases/restic-dev` |
| Alerts | critical | the same ones as warnings |

- The Cluster is called `postgresql` in both namespaces, so every command of this page works for dev with `-n postgresql-dev`
- The scripts choose the file and the folder in Vault with `POSTGRESQL_SERVER` (`postgresql` if it is not set, or `postgresql-dev`)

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

### Monitoring

- **Metrics:** exporter of CloudNativePG in every instance (`PodMonitor` `postgresql` for both servers), two queries of our own for locks and `pg_stat_statements` (`kube-postgresql-metrics.yaml`)
- **Dashboard:** `dashboard-postgresql.yaml`, the variable "Server" switches between prod and dev. The backup panels show every CronJob in the namespace of the server with `backup` in its name
- **Alerts:** `PostgresNoPrimary`, `PostgresInstanceMissing`, `PostgresInstanceFenced`, `PostgresReplicaNotStreaming`, `PostgresReplicaLagging`, `DatabasesApplyStale`, `DatabasesApplyNeverSucceeded`. Test: `tests/monitoring/alerts-test.sh`

### Restore into the cluster

After a new cluster or when all instances are lost. Tested by `tests/postgresql/restore-test.sh`. The roles come back with the hashes of their passwords, so no app needs a new one. Needs Vault and RustFS with the bucket `databases` ([backup-services.md](backup-services.md#restore-from-pcloud)).

```bash
kubectl -n postgresql create job --from=cronjob/postgresql-restore postgresql-restore-now
kubectl -n postgresql logs -f job/postgresql-restore-now        # ends with "restore finished"
kubectl -n postgresql create job --from=cronjob/postgresql-apply postgresql-apply-now
```

- The run of `postgresql-apply` afterwards must report nothing as `created` or `stored`
- What exists is left alone and reported as `unchanged`. An aborted run can be started again: an unfinished database is called `<name>_restoring` and is dropped by the next run. As long as one exists, `postgresql-apply` and `postgresql-backup` refuse to run
- It ends with an error when `databases/postgresql.yaml` declares a database that the backup does not have. Everything else is restored then. A database newer than the backup: fine, `postgresql-apply` creates it. Otherwise look for an older snapshot first (`restic --no-lock snapshots`)
- One database only: drop it (`DROP DATABASE`) and run the job. The roles stay
- The server uses `C.UTF-8`: umlauts work in `lower()` and `ILIKE`, but texts are sorted by code point, so upper case comes before lower case and umlauts come after `z`

## PostgreSQL

Audit log without extensions.

| Script | Purpose |
|---|---|
| `audit_setup.sh [--dry-run] <db> [months]` | schema `audit` with `audit.audit_log` (monthly partitions in UTC + default partition), trigger function, `audit.settings` (retention, default 6 months) and `audit.maintain_partitions()`. Re-run to change retention |
| `audit_enable.sh [--dry-run] <db> <table> ...` | triggers write old/new row as JSON. Tables: `name` (schema `public`) or `schema.name`. Re-run after a primary key change |
| `audit_disable.sh [--dry-run] <db> <table> ...` | removes triggers |
| `audit_list.sh <db>` | audited tables, retention, partitions with size and rows |
| `export_roles.sh` | roles with their password hashes for [the backup](#restore-into-the-cluster), read only |

- Application roles of `db_create.sh` cannot read or change `audit.audit_log`; the trigger function runs as its owner. `postgres` and the backup role can read it
- The audit log lives in the database (`db_delete.sh` takes it along) and holds personal data in clear text. It costs one extra INSERT per audited write: enable it only where history is needed
- `apply_declared.sh` runs `audit.maintain_partitions()` at the end of every run in each declared database that has it (`lib/audit_maintain.sh`): this month and three ahead are created, months older than the retention dropped. If it does not run for months, the default partition keeps logging, and the next run moves the rows into their months
- The function runs as the superuser, so it is skipped if the schema `audit` or the function belongs to anybody else (`skipped: audit partitions of <db>`)
- **Dashboard:** own build in `kubernetes/monitoring/kubectl/dashboard-postgresql.yaml` (folder Databases, uid `postgresql`): sessions and locks, throughput, storage and transaction ID age, checkpoints, `pg_stat_statements` top 10, exporter health. Replaces the import 9628. The SQL text of a statement is not exported (only the Query ID), look it up in `pg_stat_statements`
