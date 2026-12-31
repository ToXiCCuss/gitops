# PostgreSQL for dev Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A second PostgreSQL in the namespace `postgresql-dev`, provisioned like the one of `prod`, that gets every PostgreSQL upgrade first.

**Architecture:** The manifests of `kubernetes/databases/kubectl/` are copied with another namespace, and a test keeps both copies equal. The scripts stay shared, one new variable tells them which server they work for. Three merges to `master`: the empty server, then its jobs and the move, then the removal of the old databases.

**Tech Stack:** CloudNativePG 1.31.0, PostgreSQL 18.7, Argo CD, Bash, restic, Prometheus rules, k3d for the tests.

**Spec:** [docs/concepts/postgresql-dev.md](../../concepts/postgresql-dev.md)

## Global Constraints

- Cluster `postgresql`, namespace `postgresql-dev`, address `postgresql-rw.postgresql-dev.svc.cluster.local:5432`
- 3 instances, 4 CPU and 4 GiB each, same parameters as `prod`
- Databases: `er_launcher_dev`, `edgerunner_dev`, `rt_games_launcher_dev`, declared in `databases/postgresql-dev.yaml`
- Passwords: `databases/postgresql-dev/<login>` in Vault. Backup: `databases/restic-dev`, same password as `databases/restic`
- Alerts of dev have the severity `warning`, never `critical`
- Without the new variable every script behaves as before
- A merge to `master` is a live deployment: only the user merges, pushes and runs commands on the cluster. Commit only after the user has allowed it
- Every changed manifest passes `yamllint` and `kubeconform -strict -ignore-missing-schemas`, every script `shellcheck` and `shfmt -d -i 2` (`shfmt` is not installed here: use the image `mvdan/shfmt`)
- The pull request for PostgreSQL 19 in `kube-postgresql.yaml` stays unmerged

## Review Focus

1. A typo in the server name must stop a script before any change, not create `databases/<typo>/...` in Vault (Task 1)
2. The conversion fails: with the old image in Git again, the server comes back on 18 with all data (Task 2)
3. The server is newer than the client of its jobs, so every backup fails: a test must fail before the merge (Task 3)
4. A dev job that points to the repository of `prod` would restore or overwrite the wrong data (Task 5)
5. Both servers have a pod `postgresql-1`: an alert or a panel must not mix them (Task 6)

## Already checked

- CloudNativePG 1.31 supports PostgreSQL 15 to 19, the conversion runs offline with `pg_upgrade --link`, afterwards the replicas are built again
- Alpine 3.25 offers `postgresql18-client` and `postgresql19-client`

---

## Stage 1: the empty server (branch `feature/postgresql-dev`)

### Task 1: The scripts know which server they work for

**Files:**
- Create: `databases/postgresql-dev.yaml`
- Modify: `scripts/lib/postgresql-connection.sh`, `scripts/postgresql/apply_declared.sh:99`, `scripts/postgresql/restore_databases.sh` (`DECLARED_FILE`), `scripts/postgresql/user_password.sh:55`, `scripts/postgresql/lib/{db_create,db_delete,person_grant,person_revoke,user_create,user_delete}.sh` (the seven calls with `"postgresql/..."`)
- Test: `tests/postgresql/connection-test.sh`

**Interfaces:**
- Produces: environment variable `POSTGRESQL_SERVER`, `postgresql` (default) or `postgresql-dev`. It selects `databases/$POSTGRESQL_SERVER.yaml` and the Vault folder `databases/$POSTGRESQL_SERVER/`. `--file` of `apply_declared.sh` still wins

- [x] **Step 1: Write the failing test** `check_server_name` in `connection-test.sh`, called at the end of `main`, against a fresh server container:
  - with `-e POSTGRESQL_SERVER=postgresql-dev`: the run succeeds, prints `created: database er_launcher_dev`, does not print `keycloak`
  - `/tmp/vault-calls` has exactly `store postgresql-dev/er_launcher_dev_owner`, `store postgresql-dev/edgerunner_dev_owner`, `store postgresql-dev/rt_games_launcher_dev_owner`
  - a second run prints no `created` and no `updated`
  - with `-e POSTGRESQL_SERVER=postgresql-dve`: exit status not 0, the output contains `POSTGRESQL_SERVER`, `/tmp/vault-calls` stays empty
- [x] **Step 2:** Run `tests/postgresql/connection-test.sh`. Expected: the new checks fail, `keycloak` is created
- [x] **Step 3: Implement.** In `postgresql-connection.sh`: `readonly POSTGRESQL_SERVER="${POSTGRESQL_SERVER:-postgresql}"` and a check in `require_postgres_client` that refuses everything but the two names with `die "POSTGRESQL_SERVER has to be postgresql or postgresql-dev, not ..."`. Replace the fixed folder and the fixed file in the listed places. `databases/postgresql-dev.yaml` has the three databases as `{}`, `people: {}` and a header that points to `postgresql.yaml` for the format
- [x] **Step 4:** Run `connection-test.sh`, `apply-test.sh`, `restore-test.sh`. Expected: `all checks passed` three times
- [x] **Step 5: Commit** `feat(databases): let the scripts work for a second server`

### Task 2: Prove the conversion from 18 to 19

First, because a failure here changes the whole plan.

**Files:**
- Create: `tests/postgresql/major-upgrade-test.sh`

**Interfaces:**
- Consumes: `create_test_cluster`, `deploy_postgresql`, `apply_manifest`, `wait_until_ready`, `cluster_sql` of `tests/postgresql/lib/cluster.sh`
- Produces: the measured downtime and the steps after a conversion, for the docs in Task 7

- [x] **Step 1: Write the test.** Start the three instances with `kube-postgresql.yaml`. Create a database with 500 rows with umlauts and an owner login. Images: from 18.7 to `ghcr.io/cloudnative-pg/postgresql:19.0-minimal-trixie`. Checks:
  - a conversion that cannot work (tag `19.0-does-not-exist`), then the image 18.7 again: the cluster is `Ready` on 18 and the md5 of all rows is unchanged
  - with 19.0: `server_version_num` starts with `19`, the md5 is unchanged, the owner logs in with the old password, three instances are ready, `lower('ÄÖÜ')` returns `äöü`
  - all pods have new volumes for the replicas and `pg_stat_replication` shows two rows
  - `pg_dump` of client 18 against the server fails with `server version mismatch`, `pg_dump` of client 19 succeeds
  - log the seconds without a successful `SELECT 1`, and whether `update_extensions.sql` exists in the data folder
- [x] **Step 2:** Run `tests/postgresql/major-upgrade-test.sh`. Expected: `all checks passed`. If the conversion itself fails: stop, report to the user, build nothing else
- [x] **Step 3: Commit** `test(databases): convert PostgreSQL 18 to 19 in a local cluster`

### Task 3: The dev server

**Files:**
- Create: `kubernetes/databases/kubectl/kube-postgresql-dev.yaml`, `kube-postgresql-dev-metrics.yaml`, `kube-postgresql-dev-network-policy.yaml` (same folder)
- Create: `tests/postgresql/dev-manifests-test.sh`
- Modify: `kubernetes/secrets/namespaces.yaml` (namespace `postgresql-dev`, same annotations as `postgresql`), `renovate.json`, `tests/network/policies-test.sh`

**Interfaces:**
- Produces: `dev-manifests-test.sh`, which Task 5 extends by the jobs

- [x] **Step 1: Write the failing tests**
  - `dev-manifests-test.sh` (python with PyYAML): each object of `kube-postgresql-dev<suffix>.yaml` equals its counterpart in `kube-postgresql<suffix>.yaml` after `namespace` is replaced. Allowed to differ: `imageName`, and the namespaces of the NetworkPolicy, which must be exactly `[dev, netbird]` for 5432
  - same test: for each server, the major version of every `postgresql<N>-client` in its jobs is not lower than the one of `imageName`
  - `policies-test.sh`: a server `server.postgresql-dev` with the ports 5432, 8000, 9187. `dev` and `netbird` reach 5432, `cnpg-system` 8000, `prometheus` 9187, `postgresql-dev` all three. `prod`, `keycloak`, `forgejo`, `developer-portal`, `postgresql`, `forgejo-runner` and `testcontainers` reach nothing of it. `dev` still reaches the old server
- [x] **Step 2:** Run both. Expected: missing files, missing policy
- [x] **Step 3: Write the three manifests.** The Cluster keeps `Delete=false,Prune=false`
- [x] **Step 4: Renovate.** A rule like the one of `valheim`: `matchFileNames: ["kubernetes/databases/kubectl/kube-postgresql-dev.yaml"]`, `matchPackageNames: ["ghcr.io/cloudnative-pg/postgresql"]`, `groupName: "postgresql-dev"`. Digests stay a manual merge through the existing rule. Check: `npx --yes --package renovate renovate-config-validator renovate.json`
- [x] **Step 5:** Run both tests, `yamllint` and `kubeconform`. Expected: all pass
- [x] **Step 6: Commit** `feat(databases): add the PostgreSQL server for dev`

### Rollout 1 (user)

- [x] Every node has 4 CPU and 4 GiB of requests free: `kubectl describe nodes | grep -A 8 'Allocated resources'`. If not, stop
- [x] Merge. Then `kubectl -n postgresql-dev get cluster` shows 3 ready instances
- [ ] Note the fsync p99 of etcd before the merge and look at it for a week. Clearly worse: `instances: 1`, as in the concept

---

## Stage 2: jobs and move (branch `feature/postgresql-dev-jobs`)

### Task 4: The backup repository of dev

**Files:**
- Modify: `storage/identities.json` (`repositories`), `scripts/storage/check_repositories.sh`, `kubernetes/storage/kubectl/kube-network-policy.yaml:19`, `tests/storage/offsite-test.sh`, `tests/storage/rustfs-test.sh`, `tests/network/policies-test.sh`

- [x] **Step 1: Extend the tests:** `postgresql-dev` reaches `server.storage:9000`; the offsite sync refuses to run while `databases/restic-dev` is missing; the check reads `databases/restic-dev`
- [x] **Step 2:** Run the three tests. Expected: the new checks fail
- [x] **Step 3: Implement.** The check uses `RESTIC_PASSWORD_DATABASES` for both repositories
- [x] **Step 4:** Run the three tests. Expected: `all checks passed`
- [x] **Step 5: Commit** `feat(storage): add the backup repository of the dev database`

### Task 5: Apply, backup and restore for dev

**Files:**
- Create: `kubernetes/databases/kubectl/kube-postgresql-dev-apply.yaml`, `kube-postgresql-dev-backup.yaml`, `kube-postgresql-dev-restore.yaml`
- Modify: `kubernetes/secrets/postgresql-backup.yaml` (same Secret for `postgresql-dev`), `kube-postgresql-apply.yaml` (`targetNamespaces: [postgresql, postgresql-dev]`)
- Test: `tests/postgresql/dev-manifests-test.sh`, `tests/postgresql/vault-login-test.sh`

**Interfaces:**
- Consumes: `POSTGRESQL_SERVER` (Task 1), `databases/restic-dev` (Task 4)

- [x] **Step 1: Extend the tests**
  - the jobs equal those of `prod` except: `PGHOST=postgresql-rw.postgresql-dev.svc.cluster.local`, `POSTGRESQL_SERVER=postgresql-dev`, `RESTIC_REPOSITORY=s3:http://rustfs.storage.svc.cluster.local:9000/databases/restic-dev`, the client version, and the schedules `15,45 8-20 * * *` (apply) and `15 4,10,16,22 * * *` (backup, before the offsite sync at 5, 11, 17, 23). These values are checked exactly. The `KubernetesAuthEngineRole` exists only once, in the file of `prod`
  - the ServiceAccount `postgresql-apply` of `postgresql-dev` logs in to Vault, the one of another namespace does not
- [x] **Step 2:** Run both. Expected: missing files, refused login
- [x] **Step 3: Write the manifests**
- [x] **Step 4:** Run both tests, `tests/jobs/network-test.sh`, `yamllint`, `kubeconform`. Expected: all pass
- [x] **Step 5: Commit** `feat(databases): add apply, backup and restore of the dev server`

### Task 6: Monitoring for both servers

**Files:**
- Modify in `kubernetes/monitoring/kubectl/`: `postgresql-metrics.yaml`, `alert-rules.yaml` (`ArgoAppUnhealthy` and `PodCrashLooping` are critical for dev as well), `alert-rules-postgresql.yaml`, `alert-rules-backups.yaml`, `dashboard-postgresql.yaml`, `dashboard-backups.yaml`, `dashboard-status.yaml`
- Test: `tests/monitoring/postgresql-alerts.yaml`, `tests/monitoring/backups-alerts.yaml`

- [x] **Step 1: Write the failing cases**
  - dev has no primary for 5 minutes: `PostgresNoPrimary` with `severity: warning, namespace: postgresql-dev`, nothing for `postgresql`; the other way round `critical`
  - `postgresql-1` of dev is a replica without a WAL receiver, `postgresql-1` of prod is healthy: exactly one alert, `warning`, for `postgresql-dev`
  - one instance of dev is missing: one `PostgresInstanceMissing` with `warning`
  - the apply job of dev is stale: `warning`. Its backup failed, is too old or its CronJob is missing: `warning` each. The same for prod stays `critical`
- [x] **Step 2:** Run `tests/monitoring/alerts-test.sh`. Expected: the new cases fail
- [x] **Step 3: Implement**
  - selectors `namespace=~"postgresql|postgresql-dev"`, joins `on(namespace, pod)` instead of `on(pod)`, counts `by (namespace)`
  - `severity: '{{ if eq $labels.namespace "postgresql-dev" }}warning{{ else }}critical{{ end }}'`
  - `absent()` loses its labels behind a comparison: `PostgresNoPrimary` becomes two rules with the same name, one per namespace with fixed labels. `BackupCronJobMissing` gets an `absent()` for dev
  - the summaries name the namespace
  - PodMonitor: `matchNames: [postgresql, postgresql-dev]`
  - dashboard PostgreSQL: a variable `namespace` before `pod`, and in all queries with `pod="$pod"` or `namespace="postgresql"` the filter `namespace="$namespace"`. The two other dashboards show `{{namespace}}/{{cronjob}}` and group by both
- [x] **Step 4:** Run `alerts-test.sh` and `tests/monitoring/stack-test.sh`. Expected: both pass. `grep -c 'namespace=\\"postgresql\\"' dashboard-postgresql.yaml` prints `0`
- [x] **Step 5: Commit** `feat(monitoring): watch the PostgreSQL server of dev`

### Task 7: Access from devices and docs

**Files:**
- Create: `kubernetes/infra/kubectl/kube-netbird-postgresql-dev.yaml` (NetworkResource `postgresql-dev-rw` in `postgresql-dev`, Service `postgresql-rw`, group `kubernetes-databases`)
- Modify: `kubernetes/infra/kubectl/kube-coredns-custom.yaml` (rewrite of `postgresql-dev-rw.pcloud.rjst.de.` before the general rule), `AGENTS.md`, `README.md`, `docs/databases.md`, `docs/backup-services.md`, `docs/updates.md`, `docs/concepts/postgresql-dev.md` (status)

- [x] **Step 1: Write the manifests**, check them with `yamllint` and `kubeconform`
- [x] **Step 2: Docs.** `databases.md`: both servers, which file and address belongs to which. `updates.md`: the order dev, one week, prod; the client in the three jobs is raised in the same pull request; a backup run directly before; afterwards `ANALYZE` in every database, `update_extensions.sql` if it exists, and a backup run; the downtime measured in Task 2
- [x] **Step 3: Commit** `feat(infra): reach the dev database over NetBird` and `docs: describe the PostgreSQL server of dev`

### Task 7b: Developer Portal (repository `developer-portal`, branch `feature/postgresql-dev`)

- [x] The action `rjst:databases:find-server` gives the server and the file of a database: `_dev` at the end is `postgresql-dev`, everything else `postgresql`. The templates *Request database access* and *Remove database access* use it for the file, the Vault folder and the texts
- [x] The catalog reads both files. While both declare a database (until stage 3), only the file of its server counts
- [x] Tests, `tsc` and lint of the portal pass
- [x] In `gitops`, `dev-manifests-test.sh` refuses a database of dev without `_dev`
- [ ] Changed on 2027-01-01: the databases of dev lose `_dev` and start empty. The check is gone, and the portal needs a field for the server instead of the name

### Rollout 2 (user): move

Commands run in Bash on a node, not in PowerShell, whose pipes change the encoding.

- [ ] Create the repository before the merge, otherwise the offsite sync stops for every service. On a node:

```sh
secret() { kubectl -n storage get secret check-backup -o jsonpath="{.data.$1}" | base64 -d; }
export AWS_ACCESS_KEY_ID=$(secret AWS_ACCESS_KEY_ID) AWS_SECRET_ACCESS_KEY=$(secret AWS_SECRET_ACCESS_KEY)
export RESTIC_PASSWORD=$(secret RESTIC_PASSWORD_DATABASES)
export RESTIC_REPOSITORY=s3:http://$(kubectl -n storage get service rustfs -o jsonpath='{.spec.clusterIP}'):9000/databases/restic-dev
restic init
```

- [ ] Prepare the three addresses in `dev-shared.yaml` of `kubernetes-values`: `postgresql-rw.postgresql-dev.svc.cluster.local`
- [ ] Stop the three dev apps (scale to 0). Copy roles with their hashes, then the databases. Save the block as `copy.sh` and run `bash copy.sh`: pasted into the shell, `set -e` closes the session at the first error. Only go on when it ends with `copy finished`: an aborted copy leaves an empty database, which `postgresql-apply` does not report. A second run stops at what exists. After an error drop the copied databases and roles on the **dev** server first, or delete its Cluster and let Argo CD create it again:

```bash
set -euo pipefail
primary() { kubectl -n "$1" get cluster postgresql -o jsonpath='{.status.currentPrimary}'; }
old() { kubectl -n postgresql exec "$OLD" -c postgres -- "$@"; }
new() { kubectl -n postgresql-dev exec -i "$NEW" -c postgres -- "$@"; }
OLD=$(primary postgresql) NEW=$(primary postgresql-dev)
ROLES='(er_launcher_dev|edgerunner_dev|rt_games_launcher_dev)_(owner|role_owner|role_rw|role_ro)'
old pg_dumpall --roles-only | grep -E "^(CREATE|ALTER) ROLE $ROLES[ ;]|^GRANT $ROLES TO " |
  sed -E 's/ GRANTED BY [^ ;]+;$/;/' | new psql -q -v ON_ERROR_STOP=1 --single-transaction
for database in er_launcher_dev edgerunner_dev rt_games_launcher_dev; do
  new createdb "$database"
  old pg_dump "$database" | new psql -q -v ON_ERROR_STOP=1 --single-transaction -d "$database" >/dev/null
  new psql -d "$database" -c ANALYZE
done
echo "copy finished"
```

- [ ] Copy the three Vault entries (needs a login that may read them): `vault kv get -format=json databases/postgresql/<login> | jq .data.data | vault kv put databases/postgresql-dev/<login> -` for `er_launcher_dev_owner`, `edgerunner_dev_owner`, `rt_games_launcher_dev_owner`
- [ ] Merge stage 2. `kubectl -n postgresql-dev create job --from=cronjob/postgresql-apply postgresql-apply-now`: the log has no `created` and no `stored`. This run also sets the privileges of the databases, so it comes before the apps
- [ ] Deploy the new addresses, start the apps, check each one
- [ ] Push the branch of the Developer Portal to its `master` (this deploys it), only after the merge of stage 2: before that no job applies `postgresql-dev.yaml`. Until then do not request or remove a `_dev` database in the portal
- [ ] Run `postgresql-backup` by hand: `backup finished`. Restore test: stop one app, run the backup, drop its database on the **dev** server with `DROP DATABASE <name> WITH (FORCE)`, run `postgresql-restore`, then `postgresql-apply` (it sets the privileges again), compare the row counts, start the app

The copy commands are rehearsed once before, in the kept test cluster of Task 2 with a second Cluster in `postgresql-dev`.

---

## Stage 3: remove the old databases (branch `feature/postgresql-dev-cleanup`)

### Task 8: Only after an explicit confirmation of the user

**Files:**
- Modify: `databases/postgresql.yaml` (the three databases out of `databases:`, into `removed: {databases: [...]}`), `kube-postgresql-network-policy.yaml` (without `dev`), `tests/network/policies-test.sh`, `docs/concepts/postgresql-dev.md` (status)

- [ ] **Step 1:** No app uses the old copies: `SELECT datname, count(*) FROM pg_stat_activity WHERE datname LIKE '%\_dev' GROUP BY 1` on the old server returns nothing
- [ ] **Step 2: Extend the test:** `dev` reaches nothing of `server.postgresql`. Run it, expected: fails
- [ ] **Step 3: Implement**, run `policies-test.sh` and `apply-test.sh`. Expected: both pass
- [ ] **Step 4: Commit** `feat(databases): remove the dev databases from the prod server`
- [ ] **Step 5 (user):** merge. Within 30 minutes the databases and their entries in `databases/postgresql/` are gone for good, those in `databases/postgresql-dev/` stay

## Afterwards

Renovate offers PostgreSQL 19 for dev in its own pull request. The three dev jobs get `postgresql19-client` in the same pull request, `dev-manifests-test.sh` fails without it.

## Rollback

Until stage 3: the old addresses in `kubernetes-values` again. After stage 3 only from the backup in `databases/restic`.
