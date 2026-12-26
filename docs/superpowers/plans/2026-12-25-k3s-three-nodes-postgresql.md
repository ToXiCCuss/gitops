# Three-Node Cluster Part 2a: PostgreSQL in the Cluster - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Everything PostgreSQL needs in the new cluster is in Git and proven in a local test cluster: the server, `databases/postgresql.yaml` as the only way to databases and logins, and the way the data and logins come over from `docker01`.

**Architecture:** CloudNativePG runs PostgreSQL 18 from its official image. The audit log keeps its monthly partitions itself, so neither `pg_partman` nor `pg_cron` is needed. A CronJob replaces the timer `postgresql-apply` and runs the existing scripts, which learn to connect over the network and to log in to Vault with a ServiceAccount. All manifests stay in `kubernetes/parked/databases/` until the new cluster exists.

**Tech Stack:** CloudNativePG 1.31.0 (chart 0.30.0), PostgreSQL 18, Bash, k3d with `rancher/k3s:v1.37.4-k3s1` for tests

**Spec:** `docs/concepts/k3s-three-nodes.md`, section "PostgreSQL and the database Job". This is the PostgreSQL share of part 2 of the roadmap; Vault, RustFS and the backup CronJobs get their own plans.

## What a trial run on 2026-12-25 showed

Local k3d cluster with three nodes, chart 0.30.0, PostgreSQL 18.7. It changes the concept in the first two points:

| Finding | Consequence |
|---|---|
| There is no official image with `pg_partman`, the pull request is open. Only the audit log would use it, and no database has one today (operator, 2026-12-25) | a function of our own replaces `pg_partman` and `pg_cron` |
| Argo CD would not run a hook when only `databases/postgresql.yaml` changes: the file is outside the path of the Application | CronJob instead of a hook |
| `initdb` with `owner: postgres` breaks the superuser Secret: the operator sets the password of `<cluster>-app` on `postgres` | separate, unused owner |
| `apply_declared.sh`, `backup_user_create.sh` and the audit scripts work over the network, a second run changes nothing | only the way to connect changes |
| Node of the primary switched off: writes work again after 81 s. Lost rows were not counted in this run, Task 6 does | 50 s of it are Kubernetes noticing the dead node |
| Node of the primary **frozen** (processes stopped, network still answers): writes hang until the node is back, the replica stays connected to the frozen server | runbook entry, Task 6 |
| `io_method` is `worker` | `io_uring` of `docker01` is not taken over: containerd blocks it by default |

## Global Constraints

- `master` is live on both old servers. New manifests go to `kubernetes/parked/databases/` only, `kubernetes/parked/` is read by no Application
- The scripts keep working on `docker01` exactly as today: the timer pulls `master` every 3 hours, so a merged change is live there
- `databases/postgresql.yaml` stays where it is and keeps its format (Backstage writes to it). Never `--prune`, only `removed:` deletes
- No password in Git, in a log, in a process list or in the chat
- Image and chart versions are pinned, images by digest
- Scripts follow `.claude/rules/shell.md`; local tests use their own kubeconfig file and never the one in `~/.kube`
- **[operator]** marks steps that publish something or touch a server
- Files in English, Conventional Commits, nothing is committed, pushed or merged without a request

## Review Focus

- The changed scripts run on `docker01` without any new variable: they must still use `sudo -u postgres psql` (test in Task 1)
- `PGHOST` is set but the server is not reachable: the run fails before Vault gets a new password (test in Task 1)
- A CronJob run starts while the previous one still works, or is killed halfway: the next run finishes the work (test in Task 5)
- The roles come over with their passwords, and `apply_declared.sh` must not create new ones, otherwise no app can log in (test in Task 7)
- The export from `docker01` must not change the login of `postgres` in the new cluster (test in Task 7)
- An application that may create schemas makes its own `audit.maintain_partitions()`: the superuser must not run it (test in Task 3)

## Files

| File | Purpose |
|---|---|
| `scripts/lib/postgresql-connection.sh` | the only place that knows how `psql` reaches the server |
| `scripts/lib/vault-store-password.sh` | AppRole as today, or Kubernetes login |
| `scripts/postgresql/audit_setup.sh`, `scripts/postgresql/lib/audit_maintain.sh` | audit log with its own partition maintenance |
| `scripts/postgresql/export_roles.sh` | roles with password hashes for the move |
| `kubernetes/parked/databases/` | operator, cluster, CronJob, Vault role |
| `tests/postgresql/` | local tests, each script finishes in one to two minutes |

---

### Task 1: Scripts connect over the network

**Files:** Create `scripts/lib/postgresql-connection.sh`, `tests/postgresql/connection-test.sh`. Modify the 16 files that call `sudo -u postgres psql` (one call each): `scripts/postgresql/*.sh` and `scripts/postgresql/lib/*.sh` (find them with `grep -rn 'sudo -u postgres' scripts/postgresql`)

**Interfaces:** Produces two functions, sourced by `scripts/lib/database-common.sh` users in `scripts/postgresql`:
- `postgres_psql <psql argument>...`: with `PGHOST` set it runs `psql "$@"`, otherwise `sudo -u postgres psql "$@"`
- `require_postgres_client`: needs `psql`, and `sudo` only without `PGHOST`. With `PGHOST` it also runs `SELECT 1` and stops with `die` if that fails

The variables `PGHOST`, `PGUSER`, `PGDATABASE`, `PGPASSWORD`, `PGSSLMODE`, `PGSSLROOTCERT` are those of libpq, the scripts do not read them.

- [x] **Step 1: Write `connection-test.sh`** with the Vault functions replaced by stubs that log their calls. Cases:

| Case | Setup | Assertion |
|---|---|---|
| `local` | Debian container with PostgreSQL 18 and `sudo`, no `PGHOST` | `apply_declared.sh` ends with 0, the second run prints no line that starts with `created` or `updated` |
| `network` | `postgres:18` container, client container without `sudo` | the same |
| `same result` | after both | `export_declared.sh` prints the same in both cases |
| `unreachable` | `PGHOST` points to a closed port | exit code not 0, no call of the Vault stub |

- [x] **Step 2: Run it.** Expected: `local` passes, `network` fails with `sudo is missing`
- [x] **Step 3: Implement the library**, replace the calls, and replace `sudo psql` in every `require_commands` by `require_postgres_client`
- [x] **Step 4: Run the test and `shellcheck` on the changed files.** Expected: all four cases pass, `grep -rn 'sudo -u postgres' scripts/postgresql` finds nothing
- [x] **Step 5: Commit** `feat(postgresql): let the database scripts connect over the network`

### Task 2: Vault login with the ServiceAccount

**Files:** Modify `scripts/lib/vault-store-password.sh`. Create `tests/postgresql/vault-login-test.sh`

**Interfaces:** `vault_login` keeps its signature and prints a token. New variables: `VAULT_KUBERNETES_ROLE` (empty: AppRole as today) and `VAULT_KUBERNETES_TOKEN_FILE` (default `/var/run/secrets/kubernetes.io/serviceaccount/token`).

- [x] **Step 1: Write the test** against `hashicorp/vault` in dev mode with the AppRole of the policy `databases-write`, and a small HTTP stub for the Kubernetes login. Cases: without the variable the login goes to `/v1/auth/approle/login`; with `VAULT_KUBERNETES_ROLE=database_apply` it goes to `/v1/auth/kubernetes/login` with the body `{"role": "database_apply", "jwt": "<content of the file>"}`; a missing token file stops `require_vault_access`; the token does not show up in the process list (`ps` in the stub run)
- [x] **Step 2: Run it.** Expected: the AppRole case passes, the others fail
- [x] **Step 3: Implement.** The token file is read by `jq --rawfile`, as the `secret_id` is today
- [x] **Step 4: Run the test and `shellcheck`.** Expected: pass
- [x] **Step 5: Commit** `feat(vault): let the database scripts log in with a ServiceAccount`

### Task 3: Audit log without extensions

**Files:** Modify `scripts/postgresql/audit_setup.sh`, `scripts/postgresql/audit_list.sh`, `scripts/postgresql/apply_declared.sh`, `scripts/postgresql/lib/db_delete.sh`, `scripts/postgresql/export_declared.sh`, `docs/databases.md`. Create `scripts/postgresql/lib/audit_maintain.sh`, `tests/postgresql/audit-test.sh`

**Interfaces:**
- `audit.settings`: one row with `retention_months`
- `audit.maintain_partitions() RETURNS SETOF text`: creates the current month and the 3 after it, drops the months before the retention, prints one line per change. Partitions are named `audit_log_p<YYYY>_<MM>`, the bounds are UTC. Rows of a missing month that landed in the default partition move into the new one, rows before the retention are deleted there
- `audit_maintain <database>` in `lib/`: calls it. `apply_declared.sh` runs it at the end for every database that has the function, so the timer today and the CronJob later do the maintenance. It only calls a function that belongs to a superuser

- [x] **Step 1: Write `audit-test.sh`** against `postgres:18` without extensions. Cases: setup creates 4 monthly partitions and the default one; a second setup keeps the rows and the retention; an insert, update and delete on an audited table are logged; a partition 7 months old is dropped with the retention 6 and one 6 months old stays; a row in the default partition for a month without partition moves; `apply_declared.sh` creates a missing month; a function `audit.maintain_partitions()` made by `developer_portal_owner` is not run and the run says so; `apply_declared.sh --dry-run` changes nothing
- [x] **Step 2: Run it.** Expected: fails, `pg_partman` is not available
- [x] **Step 3: Implement.** `audit_setup.sh` stops with a message if `partman.part_config` lists `audit.audit_log`. The job code of `pg_cron` in `audit_setup.sh`, `audit_list.sh` and `lib/db_delete.sh` goes
- [x] **Step 4: Run the test and `shellcheck`.** Expected: pass
- [x] **Step 5: Update `docs/databases.md`** and commit `feat(postgresql): maintain the audit partitions without extensions`

### Task 4: Operator and database cluster

**Files:** Create in `kubernetes/parked/databases/`: `kube-app-databases.yaml`, `apps.yaml`, `helm/cloudnative-pg.yaml`, `kubectl/kube-postgresql.yaml`. Create `tests/postgresql/lib/cluster.sh`, `tests/postgresql/cluster-test.sh`

**Interfaces:** Produces the namespace `postgresql`, the Cluster `postgresql`, the Service `postgresql-rw.postgresql.svc.cluster.local:5432`, the Secrets `postgresql-superuser` (`password`) and `postgresql-ca` (`ca.crt`). `cluster.sh` offers `create_test_cluster` and `delete_test_cluster` (k3d `gitops-postgresql`, three nodes).

Values that are decided:

| Setting | Value | Reason |
|---|---|---|
| Chart | `cloudnative-pg` 0.30.0, namespace `cnpg-system`, `ServerSideApply=true` | the CRDs are too large for the normal apply |
| Image | `ghcr.io/cloudnative-pg/postgresql:18.7-minimal-trixie` with its digest | the operator reads the major version from the tag |
| `instances` | 1, part 7 of the roadmap sets 3 | one node until part 6 |
| `bootstrap.initdb` | `database: unused`, `owner: unused` | see the findings, `apply_declared.sh` only reports it |
| `enableSuperuserAccess` | `true` | the CronJob creates databases and logins |
| `storage` | `local-path`, `20Gi` | |
| `affinity` | required anti-affinity over `kubernetes.io/hostname` | |
| `parameters` | those of `postgresql_settings` in `ansible/roles/postgresql/defaults/main.yml` without `io_method`, plus `pg_stat_statements.track: top` | the parameter makes the operator load `pg_stat_statements` |
| `resources` | requests 500m and 4Gi, limit 4Gi memory | `shared_buffers` is 2 GB |
| `failoverDelay` | `0` | Kubernetes already waits about 50 s |
| Only with three instances | `synchronous: {method: any, number: 1, dataDurability: preferred}` | no confirmed write is lost; with one instance the operator refuses it. A comment in the manifest says so |

- [x] **Step 1: Write `cluster-test.sh`:** creates the test cluster, installs the chart with the values of `helm/cloudnative-pg.yaml`, applies `kube-postgresql.yaml`. Asserts: `Ready` within 150 s, login with `postgresql-superuser` and `sslmode=verify-full` works, `SHOW shared_preload_libraries` contains `pg_stat_statements`
- [x] **Step 2: Run it.** Expected: fails, the manifests do not exist
- [x] **Step 3: Write the manifests** after the pattern of `kubernetes/infra/apps.yaml` with `targetRevision: project/nodecw`
- [x] **Step 4: Run the test, `yamllint` and `kubeconform`.** Expected: pass
- [x] **Step 5: Commit** `feat(databases): add CloudNativePG for the new cluster`

### Task 5: CronJob for the declared databases

**Files:** Create `kubernetes/parked/databases/kubectl/kube-postgresql-apply.yaml` (ServiceAccount, ConfigMap, CronJob, Vault role), `tests/postgresql/apply-test.sh`

**Interfaces:** Consumes the functions of Tasks 1 and 2 and the Secrets of Task 4. Produces the CronJob `postgresql-apply`.

| Setting | Value |
|---|---|
| Schedule | `*/30 8-20 * * *`, `timeZone: Europe/Berlin`: during the day only, as the timer today |
| `concurrencyPolicy`, `backoffLimit`, `activeDeadlineSeconds` | `Forbid`, `0`, `900` |
| Image | `alpine:3.25` with the digest of `kube-vault-backup.yaml` |
| Packages at the start | `bash coreutils sed git curl jq yq-python openssl postgresql18-client`. `yq-python`, not `yq`: the other one has a different syntax |
| Run | `git clone --depth 1 --branch "$GIT_BRANCH"` of the public repository, then `scripts/postgresql/apply_declared.sh` |
| `GIT_BRANCH` | `project/nodecw`, becomes `master` with the merge in part 6 |
| Connection | `PGHOST=postgresql-rw.postgresql.svc.cluster.local`, `PGUSER=postgres`, `PGDATABASE=postgres`, `PGSSLMODE=verify-full`, CA from `postgresql-ca` |
| Vault | `VAULT_ADDR=http://vault.vault:8200`, `VAULT_KUBERNETES_ROLE=database_apply`: a `KubernetesAuthEngineRole` in the namespace `vault` for the ServiceAccount `postgresql-apply` in `postgresql` with the policy `databases-write` |

- [x] **Step 1: Write `apply-test.sh`** on the cluster of Task 4 with a Vault in dev mode as a pod that has the Kubernetes login, the policy and the role. The repository comes from a local `git daemon`. Cases:

| Case | Assertion |
|---|---|
| First run | Job succeeds, the databases of `databases/postgresql.yaml` exist, Vault holds `databases/postgresql/keycloak_owner`, and this password logs in |
| Second run | no line starts with `created` or `updated` |
| New database added to the file | exists after the next run |
| Pod deleted in the middle of the first run | the next run succeeds and every login works with the password in Vault |
| Vault not reachable | Job fails, no new role in PostgreSQL |
| Log of all runs | contains none of the passwords |

- [x] **Step 2: Run it.** Expected: fails, there is no CronJob
- [x] **Step 3: Write the manifest**
- [x] **Step 4: Run the test, `yamllint`, `kubeconform`.** Expected: pass
- [x] **Step 5: Commit** `feat(databases): apply the declared databases with a CronJob`

### Task 6: Loss of a node

**Files:** Create `tests/postgresql/failover-test.sh`. Modify `docs/databases.md`

- [x] **Step 1: Write the test:** three instances with the `synchronous` block, a client on another node writes a numbered row every 0.5 s. `docker kill` of the node of the primary. Asserts: writes work again within 150 s, every confirmed number is in the table, after `docker start` the cluster is `Ready` with three instances within 120 s
- [x] **Step 2: Add the frozen node:** `docker pause` instead of `docker kill`. When the operator has chosen the new primary, the test deletes the pod of the remaining replica. Assert: writes work again within 60 s after that. If this does not help, the runbook says "switch the frozen server off in the ZAP console" and the test asserts that instead
- [x] **Step 2a: Put the operator on the node of the primary** before each case. Found while executing: with one operator pod nobody starts the failover then. It needs two pods on different nodes
- [x] **Step 3: Run it three times.** Expected: passes each time. Note the times
- [x] **Step 4: Write the section "PostgreSQL in the cluster"** in `docs/databases.md`: access, superuser, declared databases, audit log, loss of a node with the measured times and the frozen server
- [x] **Step 5: Commit** `test(databases): prove the failover of PostgreSQL`

### Task 7: Move of the data and the logins

**Files:** Create `scripts/postgresql/export_roles.sh`, `tests/postgresql/move-test.sh`. Modify `docs/databases.md`

**Interfaces:** `export_roles.sh` prints the roles with their password hashes as SQL to stdout. It runs as root on the old server, refuses to write to a terminal, and leaves out `postgres` and `prometheus` (the operator has its own exporter).

The nightly dumps have no passwords, and the CronJob would create new ones. So the roles are taken over with their hashes, and no app needs a new password. The hashes never go to a file: the output is piped over SSH.

Order of the move: `export_roles.sh` into the new cluster, then `CREATE DATABASE` and `pg_dump` of every declared database piped into `psql` as `postgres`, then the CronJob once. Without `pg_dump --create`: the locale of `docker01` may be missing in the minimal image.

- [x] **Step 1: Write the test:** source is a `postgres:18` container, filled by `apply_declared.sh`, with rows, an audit log and a personal login. Target is the cluster of Task 4. Asserts after the move: every login of the source logs in with its **old** password; row counts are equal; a table created by `<db>_owner` belongs to `<db>_role_owner`; the login of `postgres` still works with `postgresql-superuser`; the audit log writes; the CronJob reports nothing as `created` and stores nothing in Vault
- [x] **Step 2: Run it.** Expected: fails, there is no `export_roles.sh`
- [x] **Step 3: Implement** with `pg_dumpall --roles-only`
- [x] **Step 4: Run the test and `shellcheck`.** Expected: pass
- [x] **Step 5: Write the section "Move to the cluster"** in `docs/databases.md` with the exact commands, they become part of the runbook in part 5
- [x] **Step 6: Commit** `feat(postgresql): export the roles for the move to the cluster`

## Left for later parts

| Topic | Where |
|---|---|
| Dumps every 6 hours as a CronJob with the login `backup`, all of the last two days kept (concept, "Backups"), and an alert when the last one is older than 8 hours | plan for the backups, part 2 |
| Metrics, alerts and dashboard: ready in `kubernetes/parked/monitoring/`, move and clean up as in `docs/databases.md`, "Monitoring in the cluster" | part 4 |
| New address in Keycloak, Forgejo and the Spring apps | parts 4 and 5 |
| Three instances and `synchronous`, then restart the Deployment `cloudnative-pg` once so that its two pods are on different nodes | part 7 |
| Ansible roles `postgresql`, `postgresql_apply`, `postgres_exporter` | removed in part 7 |

## Rollback

Nothing of this runs on a server before part 2 is rolled out. Only the changed scripts reach `docker01`, with a merge to `master`: `git revert` on `master`, the next run of the timer has the old version.
