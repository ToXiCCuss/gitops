# Concept: Own PostgreSQL for dev

Status: decided (2026-12-31). The server, its jobs, alerts and access are live since 2027-01-01. The dev databases start empty there under their new names. The old ones on the server of prod are removed, `dev` has no network access to it any more. The running servers: [databases.md](../databases.md#the-server-of-dev).

## Context

One CloudNativePG cluster holds the databases of `prod`, `dev` and the platform (Keycloak, Forgejo, Developer Portal). An upgrade of PostgreSQL therefore hits everything at once and cannot be tried before. Renovate already offers PostgreSQL 19.

## Goal

- A new PostgreSQL version runs with the dev apps before `prod` and the platform get it
- The dev server is provisioned like the one of `prod`, so the test also covers the failover, the rebuild of the replicas, backup and restore
- `dev` can no longer disturb `prod`: own connections and limits, no network access to the other server

## Non-goals

- A third server for the platform: `prod` and the platform need the same availability and the same backups
- Protection against the loss of a node: both servers share the three nodes
- Testing an upgrade of the CloudNativePG operator: there is one operator for both servers

## Approaches

| Approach | Trade-off | Result |
|---|---|---|
| Permanent second server, set up like `prod` | apps use the new version every day; costs memory, CPU and more writes on the disks | chosen (operator, 2026-12-31) |
| Permanent second server, one instance, no backup | cheaper, but failover, replicas and backup stay untested | rejected |
| Temporary server from the backup, per upgrade | real data and no permanent load, but no app runs against it | rejected |

## Decisions

| Decision | Proposal | Reason |
|---|---|---|
| Name | Cluster `postgresql` in the new namespace `postgresql-dev`, address `postgresql-rw.postgresql-dev.svc.cluster.local:5432` | the manifests differ from `prod` in little more than the namespace |
| Size | as `prod`: 3 instances, 4 CPU and 4 GiB each, same parameters | a test on another setup proves less. Together 8 of 16 vCPU and 8 of 62 GB per node are reserved |
| Databases | `er_launcher`, `edgerunner`, `rt_games_launcher`, declared in the new `databases/postgresql-dev.yaml` | one file per server, `apply_declared.sh` already has `--file` |
| Names | the same as in prod, without `_dev` (operator, 2027-01-01, before that they ended with it) | the server already says that it is dev. The Developer Portal needs a field for the server |
| Manifests | copies in `kubernetes/databases/kubectl/kube-postgresql-dev*.yaml` | plain manifests like everywhere here; Kustomize for two copies is not worth it |
| Passwords in Vault | own path `databases/postgresql-dev/<login>` | with a shared path, the deletion of the old databases would also delete the passwords of the new ones |
| Backup | own repository `databases/restic-dev`, same password as `databases/restic` | a restore loads the newest snapshot of its repository, the two servers must not mix |
| Renovate | an own pull request for the image of dev | otherwise one merge raises both servers |

## Design

### Parts

| Part | Change |
|---|---|
| Server, metrics, NetworkPolicy, jobs | copies for `postgresql-dev`. The jobs run at other times than those of `prod` |
| NetworkPolicy | the dev server lets in `dev`, `netbird`, the operator and Prometheus. `dev` leaves the list of the `prod` server after the move. RustFS lets in `postgresql-dev` |
| Scripts | the declared file of `restore_databases.sh` and the Vault folder become settings, the defaults stay as today |
| Vault | the role `database_apply` also accepts the ServiceAccount of `postgresql-dev` |
| Storage | `databases/restic-dev` in `storage/identities.json` and in the nightly check |
| Access from devices | `postgresql-dev-rw.pcloud.rjst.de`, same NetBird group `kubernetes-databases` |
| Monitoring | PodMonitor, alerts and dashboard know both namespaces. Alerts of dev are warnings, never critical |
| Developer Portal | its two templates and its catalog use the file and the Vault folder of the server (repository `developer-portal`) |
| PostgreSQL client | the jobs install `postgresql18-client`. `pg_dump` refuses a newer server, so the client is raised together with the server of its namespace |

### Move

Each merge to `master` is live, so these are separate steps:

1. Prepare: create the repository `databases/restic-dev` by hand (`restic init`)
2. Merge the empty dev server, still without jobs and alerts: a backup of an empty server would only fail
3. Stop the three dev apps. Copy the three databases and their roles with the password hashes, so no app needs a new password. Copy their Vault entries to the new path
4. Merge the jobs, the alerts and the access. The first apply run sets the privileges of the databases. Then change the three addresses in `dev-shared.yaml` of the repository `kubernetes-values` and deploy
5. Check: apps work, the apply job reports nothing as `created`, one backup and one restore test passed
6. **Only after an explicit confirmation:** take the three databases out of `databases/postgresql.yaml` and list them under `removed:`. This deletes the old copies for good

### Upgrade from then on

1. Merge the pull request for dev. A major version stops the dev server while its data is converted
2. Check apps, apply job, backup, restore, failover and alerts, then let it run for at least one week
3. Merge the pull request for `prod`, outside the backup times

The pull request for PostgreSQL 19 that is open now stays unmerged until dev has run on 19.

## Risks

- **Disks:** three more instances write to disks that already stall at times. Watch the fsync times of etcd for a week after step 2. Before the merge on 2026-12-31, over 24 h: p99 of 30, 29 and 29 ms on `nodecw01` to `03`, and 12, 17 and 15 writes that took longer than 1 s. If they get clearly worse, dev goes down to one instance
- **Major version:** after a successful conversion there is no way back to the old version except the backup from before. So one backup run belongs directly before every major upgrade

## Verify

Before the first merge:

- Every node has 4 CPU and 4 GiB of requests free

Proven locally (`tests/postgresql/major-upgrade-test.sh`): the operator converts three instances from 18 to 19 with all data, logins and the locale, 54 s without an answer with a tiny database. With the old image the server comes back on 18 when the new image is missing or `pg_upgrade` refuses the server. Not tested: `pg_upgrade` breaks off in the middle. Afterwards `update_extensions.sql` has to be run. `tests/postgresql/dev-manifests-test.sh` keeps both servers the same.

## Rollback

Until step 6 the old databases are still there: change the addresses in `kubernetes-values` back. What dev wrote since the move is lost then. The dev server and its volumes survive a `git revert` (`Prune=false`), but without their NetworkPolicy, so every namespace reaches it: delete the Cluster by hand.
