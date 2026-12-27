# Three-Node Cluster Part 2: Data Services - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Vault, the object storage and PostgreSQL run in the cluster with the data of 2026-12-27, and are backed up to pCloud again.

**Architecture:** Vault comes first, because Argo CD renders no Secret without it. RustFS follows and is filled from pCloud, PostgreSQL is filled from the restic repository in RustFS. All jobs are CronJobs that run scripts of this repository, as `postgresql-apply` already does.

**Tech Stack:** k3s v1.37.4+k3s1, Argo CD with AVP, Vault 2.2.2 (chart 0.35.0), RustFS 1.1.0, CloudNativePG 1.31.0 (chart 0.30.0), restic, rclone 1.76.1; tests in k3d and Docker on the PC

**Spec:** `docs/concepts/k3s-three-nodes.md`, sections "PostgreSQL and the database Job", "Object storage" and "Backups"

## Starting point

- `nodecw01` to `nodecw03` are joined, Argo CD follows `project/nodecw`. The old servers are gone, there is no second cluster to protect and no way back
- The only copy of the data is `pCloud:/Backups/before-wipe` (506 files, 7.574 GiB). **Nothing in this plan writes to it**
- Passwords of the restic repositories, five unseal keys and the root token are in the password manager

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Branch | `project/nodecw` is merged into `master` first, Argo CD follows `master` | the reason for two branches was the old cluster |
| Kubernetes login of Vault | Vault checks tokens with its own ServiceAccount (`disable_local_ca_jwt=false`) instead of a token that is valid for ten years | the chart already grants it `system:auth-delegator`; nothing to renew after the next restore |
| Vault backup | login with a Kubernetes role instead of the periodic token | a periodic token expires while the cluster is off |
| Vault members | one for the restore, then three | a restore into one member needs no coordination |
| Secrets for the storage | the policy `argocd` may also read `docker/data/*` | no second copy of S3 keys and restic passwords |
| RustFS | domain `storage`, one replica on `nodecw03`, console login off until Keycloak runs | another node than the NetBird server, which goes to `nodecw02` in part 3 |
| Buckets | `databases`, `vault`, `forgejo`, `netbird`, `er-launcher`, `er-launcher-dev`; `backups` is dropped | it only held files of the Docker host |
| PostgreSQL | three instances with `synchronous` from the start | three nodes exist |
| Dumps | with the superuser, roles including password hashes, tag `postgresql-roles` next to `postgresql` | one restore path for today and for the next time |
| Offsite copy | new folder `/Backups/nodecw`, deleted files in `/Backups-deleted/nodecw` | the old copies stay untouched |

## Global Constraints

- The operator runs every command that changes the cluster or a server, and merges. Commands are given step by step
- No password, key or token in Git, in the chat, in a process list or in a log. Scripts read them with `read -rsp`
- Images are pinned by digest, charts by version. Memory limits on every pod
- Scripts follow `.claude/rules/shell.md`, local tests use their own kubeconfig, never the one in `~/.kube`
- Backup CronJobs have `backup` in their name: the alerts `CronJobBackup*` match on it
- S3 address: `http://rustfs.storage.svc.cluster.local:9000`; PostgreSQL: `postgresql-rw.postgresql.svc.cluster.local`
- A file leaves `kubernetes/parked/` in the task that needs it, not earlier

## Review Focus

- The offsite sync runs while RustFS is empty (lost node, fresh volume): it must stop instead of emptying the copy in pCloud (test in Task 5)
- `postgresql-apply` runs before the roles are restored: every login would get a new password (guard and test in Task 4)
- A restore is started a second time on a filled target: it must refuse and change nothing (tests in Tasks 3 and 4)
- One dump fails: no truncated file reaches a snapshot, the job fails, the other databases are still saved (test in Task 5)
- A Vault pod restarts: it is unsealed without help, also with three members (test in Task 2)

## Files

| File | Purpose |
|---|---|
| `scripts/vault/vault_restore.sh` | rewritten: restore into the cluster with `kubectl` |
| `scripts/storage/setup_rustfs.sh` | moved from `scripts/docker/setup-rustfs.sh`, runs in a pod |
| `scripts/storage/restore_buckets.sh` | fills empty buckets from pCloud |
| `scripts/storage/offsite_sync.sh` | from `docker/offsite-sync/sync.sh`, one run instead of a loop |
| `scripts/storage/check_repositories.sh` | nightly `restic check` |
| `scripts/postgresql/backup_databases.sh`, `restore_databases.sh` | dump to and load from restic |
| `storage/identities.json` | from `docker/rustfs/identities.json` |
| `kubernetes/storage/`, `kubernetes/kube-app-storage.yaml` | RustFS and its CronJobs |
| `tests/vault/`, `tests/storage/`, `tests/postgresql/` | local tests |

---

### Task 1: One branch

**Files:** Modify all files with `targetRevision: project/nodecw`, `GIT_BRANCH` in `kube-postgresql-apply.yaml`, `AGENTS.md`, `docs/kubernetes.md` (section "Two clusters, two branches")

- [x] **Step 1:** Merge `origin/master` into `project/nodecw` (no conflicts, checked with `git merge-tree`)
- [x] **Step 2:** Replace `project/nodecw` by `master` in all manifests. Run `grep -rn "project/nodecw" --include=*.yaml .` Expected: no hit
- [x] **Step 3:** Remove the branch rules from `AGENTS.md` and `docs/kubernetes.md`, keep the rule for `kubernetes/parked/`
- [x] **Step 4:** Commit `feat(kubernetes): let the new cluster follow master`
- [x] **Step 5 [operator]:** Merge into `master`, then apply `kubernetes/kube-app-infra.yaml` once: Argo CD cannot move its own root Application. Expected: `infra` and `infra-kubectl` are `Synced` and `Healthy` with `targetRevision: master`

The branch `feature/rt-games-launcher-service` of the operator changes files that move here (`identities.json`, `kube-vault-config.yaml`, `renovate.yaml`, `kube-istio-security.yaml`). It is rebased after Task 3 and checked by hand.

### Task 2: Vault

**Files:** Move `kube-vault.yaml` to `kubernetes/`; `infra/helm/{cert-manager,vault-config-operator,vault-unsealer}.yaml`, `infra/kubectl/kube-vault-config.yaml`, `monitoring/helm/prometheus-operator-crds.yaml` (to `infra/helm/`, cert-manager needs it) out of `parked/`. Modify `infra/apps.yaml` (add `infra-helm`), `scripts/vault/vault_restore.sh`, `docs/vault.md`. Create `tests/vault/restore-test.sh`

**Interfaces:** Produces the Vault roles `vault_snapshot` (`vault/vault-backup`), `rustfs_setup` (`storage/rustfs-setup`, policies `docker` and `docker-s3-keys`) and `database_apply` (exists in `kube-postgresql-apply.yaml`), and the policy `argocd` with `read` on `argocd/data/*` and `docker/data/*`.

`vault_restore.sh [--context <kube context>]` needs `kubectl`, `restic`, `rclone`, `jq` and `RESTIC_REPOSITORY`. Order of its steps:

1. Show context and node names, ask for confirmation
2. Refuse if Vault is initialised. `--finish` only repeats steps 5 to 7, for a mistyped key
3. Initialise with one throwaway key, unseal, `raft snapshot restore -force` from a pipe into the pod
4. Restart `vault-0`. Without it the status still shows the throwaway key
5. Unseal with three keys from the prompt, log in with the root token
6. Restart `vault-unsealer` if it already runs: it reads its Secret only at the start. `vault write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443 disable_local_ca_jwt=false`, and clear the old `token_reviewer_jwt` and CA
7. Create the Secret `vault-unsealer-config` from all five keys

- [x] **Step 1: Write `restore-test.sh`** (k3d, three nodes, chart 0.35.0). A source Vault with 5 keys and threshold 3 holds one KV entry, a Kubernetes login that points to a foreign cluster, and the role `argocd`. Assertions:
  - after the restore the entry is readable and the status shows 5 keys, threshold 3
  - a pod with the ServiceAccount `argocd-repo-server` logs in with the role `argocd`
  - a second run without the confirmation ends with an exit code other than 0, the entry is unchanged
  - after `replicas: 3` all members are voters, and a deleted `vault-1` is unsealed again within 2 minutes
  - no key or token shows up in the process list or in the output
- [x] **Step 2: Run it.** Expected: FAIL, the old script needs a local `vault` binary
- [x] **Step 3: Rewrite the script**, set `server.ha.raft.config` with a `retry_join` block for `vault-0` to `vault-2` (`http://vault-N.vault-internal:8200`), injector with two replicas
- [x] **Step 4: Run the test and `shellcheck`.** Expected: all assertions pass
- [x] **Step 5:** `kube-vault-config.yaml`: new roles and the extended policy as above. Remove the AppRoles `docker01` and `dbadmin`: their hosts are gone, their `secret_id`s would stay valid
- [x] **Step 6:** Commit `feat(vault): restore Vault into the cluster`
- [x] **Step 7 [operator]:** In this order, each one checked before the next:

| Step | Expected |
|---|---|
| apply `kubernetes/kube-vault.yaml` | `vault-0` runs, not initialised |
| `vault_restore.sh` on `nodecw01`, then delete the temporary `rclone.conf` there | unsealed, 5 keys, threshold 3 |
| merge the commit that adds `infra-helm` | CRDs of Prometheus, cert-manager, unsealer and operator `Healthy` |
| restart `vault-0` | unsealed without help |
| merge the commit with `kube-vault-config.yaml` and `replicas: 3`, apply `kube-vault.yaml` again | every Vault resource `ReconcileSuccessful`, three voters on three nodes |
| `vault auth disable approle` | the logins of the old hosts are gone. They came back with the snapshot, removing them from Git does not delete them |

### Task 3: Object storage

**Files:** Create `kubernetes/kube-app-storage.yaml`, `kubernetes/storage/{apps.yaml,kubectl/kube-rustfs.yaml,kubectl/kube-rustfs-setup.yaml,kubectl/kube-rustfs-restore.yaml}`, `kubernetes/secrets/storage.yaml`, `scripts/storage/{setup_rustfs,restore_buckets}.sh`, `storage/identities.json`, `tests/storage/rustfs-test.sh`. Move the needed part of `parked/secrets/namespaces.yaml` (only `storage`, the others follow with their parts)

**Interfaces:** Produces the Service `rustfs.storage:9000` (S3) and `:9001` (console), Secret `storage/rclone` with the key `rclone.conf`, and the CronJobs `rustfs-setup` (hourly) and `rustfs-restore` (suspended, started by hand).

- `kube-rustfs.yaml`: StatefulSet, image and environment of `docker/rustfs` without `RUSTFS_IDENTITY_OPENID_*`, user 10001, `nodeSelector` `nodecw03`, volume of 60 Gi with `Delete=false,Prune=false`, memory limit 1 Gi (peak before: 312 MiB)
- `setup_rustfs.sh`: `rclone` directly instead of `docker run`, Vault login with the role `rustfs_setup`. Buckets, users, rights check and the copy to the apps stay as they are
- `restore_buckets.sh`: copies each declared bucket from `RESTORE_SOURCE` (`pCloud:/Backups/before-wipe`), refuses a bucket that is not empty, and ends with `rclone check`. `netbird` is skipped: the new server starts empty
- `rclone.conf` is a new key `rclone_conf` in `docker/offsite-sync`

- [x] **Step 1: Write `rustfs-test.sh`** (Docker: RustFS, Vault in dev mode, a folder as "pCloud"). Assertions: buckets and users exist and the rights check passes; a second setup run changes no key; the restore copies all files; a second restore ends with an exit code other than 0 and changes no object; a missing source folder fails before anything is written
- [x] **Step 2: Run it.** Expected: FAIL, scripts do not exist
- [x] **Step 3: Write scripts and manifests**, check with `kubeconform -strict -ignore-missing-schemas` and `yamllint`
- [x] **Step 4: Run the test and `shellcheck`.** Expected: pass
- [x] **Step 5:** Commit `feat(storage): run RustFS in the cluster`
- [ ] **Step 6 [operator]:** Store `rclone_conf` in Vault, apply `kube-app-secrets.yaml` and `kube-app-storage.yaml`, run `rustfs-setup`, then `rustfs-restore`. Expected: `rclone check` reports 0 differences, `restic check` of `databases`, `vault` and `forgejo` finds no errors

### Task 4: PostgreSQL

**Files:** Move `parked/databases/` to `kubernetes/databases/` and `kube-app-databases.yaml` to `kubernetes/`. Modify `kube-postgresql.yaml`, `scripts/postgresql/apply_declared.sh`, `docs/databases.md`. Create `scripts/postgresql/restore_databases.sh`, `kubernetes/databases/kubectl/kube-postgresql-restore.yaml`, `kubernetes/secrets/postgresql-backup.yaml`, `tests/postgresql/restore-test.sh`

**Interfaces:** Produces the Secret `postgresql/postgresql-backup` (`RESTIC_PASSWORD`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` of the identity `restic-backup`) and the suspended CronJob `postgresql-restore`.

- `kube-postgresql.yaml`: `instances: 3`, `synchronous: {method: any, number: 1, dataDurability: preferred}`
- `restore_databases.sh`: loads `roles.sql` of the newest snapshot with the tag `postgresql-roles`, then every `<database>.sql` of the newest one with the tag `postgresql`, each in one transaction. Skips `globals.sql` and `postgres.sql`. A database that exists is left alone and reported as `unchanged`, so an aborted run can be started again
- **Guard:** `apply_declared.sh` stops with an error when `REQUIRE_EXISTING_LOGINS=true` and no role `*_owner` exists. The CronJob sets it. So an empty server never gets new passwords, even if somebody forgets to suspend the job

- [x] **Step 1: Write `restore-test.sh`** from the helpers of `move-test.sh`: dumps and roles of a source server in a restic repository, then the restore into the k3d cluster. Assertions: every login works with its old password; row counts are equal; `apply_declared.sh` afterwards reports nothing as `created` or `stored`; a second restore changes nothing; on an empty server `apply_declared.sh` with the guard ends with an exit code other than 0 and Vault gets no write
- [x] **Step 2: Run it.** Expected: FAIL, script does not exist
- [x] **Step 3: Implement**
- [x] **Step 4: Run all tests in `tests/postgresql/`** (independent ones at the same time). Expected: pass
- [x] **Step 5:** Commit `feat(databases): restore PostgreSQL from the backup`
- [ ] **Step 6 [operator]:** Apply `kube-app-databases.yaml` with `postgresql-apply` still suspended, wait for three ready instances on three nodes, run `postgresql-restore`, then `postgresql-apply` once by hand. Expected: nine databases, 11 logins, nothing `created` or `stored`. Then remove `suspend: true` with a commit

### Task 5: Backups

**Files:** Create `scripts/postgresql/backup_databases.sh`, `scripts/storage/{offsite_sync,check_repositories}.sh`, `kubernetes/databases/kubectl/kube-postgresql-backup.yaml`, `kubernetes/storage/kubectl/{kube-offsite-sync,kube-backup-check}.yaml`, `tests/storage/offsite-test.sh`, `tests/postgresql/backup-test.sh`. Move and modify `kube-vault-backup.yaml` and `secrets/vault-backup.yaml`

| CronJob (UTC) | Schedule | Content |
|---|---|---|
| `vault/vault-backup` | `30 2 * * *` | as today, login with the role `vault_snapshot` |
| `postgresql/postgresql-backup` | `30 4,10,16,22 * * *` | roles, then all databases; `--keep-last 8 --keep-daily 14 --keep-weekly 8 --keep-monthly 6`, prune |
| `storage/offsite-sync-backup` | `0 5,11,17,23 * * *` | sync to `/Backups/nodecw`, check by size, deleted files kept for 30 days |
| `storage/check-backup` | `0 3 * * *` | `restic check --read-data-subset 10%` of `databases`, `vault`, `forgejo` |

- `offsite_sync.sh` stops before the sync when `databases/restic/config` is missing in the S3 or a declared bucket does not exist
- The metrics files of the node exporter are dropped: `kube-state-metrics` reports the last success of a CronJob. Alerts and the dashboard follow with the monitoring in part 4. **Until then nobody is told about a failed backup**, so the operator looks at the jobs once a day

- [x] **Step 1: Write both tests.** `offsite-test.sh`: a changed and a deleted file land in the folder of the day; a folder older than 30 days is removed, a newer one stays; with an empty S3 the exit code is not 0 and the target is unchanged. `backup-test.sh`: the snapshot can be loaded with `restore_databases.sh`; one database that cannot be dumped makes the job fail, is not in the snapshot, all others are
- [x] **Step 2: Run them.** Expected: FAIL, scripts do not exist
- [x] **Step 3: Implement**
- [x] **Step 4: Run tests, `shellcheck`, `kubeconform`, `yamllint`.** Expected: pass
- [x] **Step 5:** Commit `feat(storage): back up the cluster to pCloud`
- [ ] **Step 6 [operator]:** Start each CronJob once by hand, in the order of the table without `check-backup`, which comes last. Expected: all succeed, `pCloud:/Backups/nodecw` equals the S3
- [ ] **Step 7 [operator]:** Restore test from `/Backups/nodecw`: load the newest dump into a throwaway PostgreSQL. Expected: row counts equal the live databases

### Task 6: Clean up

**Files:** Delete `docker/{offsite-sync,restic-backup,rustfs}`, `scripts/docker/`; `docker/netbird` stays until part 3. Modify `docs/{docker,backup-services,backups,vault,databases,kubernetes}.md`, `renovate.json` (`imageName:` of the CNPG Cluster), `ansible/` (entries `docker01` and `k8sdev01` and roles only they used)

- [ ] **Step 1:** Delete and adapt, a rebuild from pCloud and the password manager alone is described in `docs/backups.md` in the order of this plan
- [ ] **Step 2:** `grep -rn "docker01\|k8sdev01" --exclude-dir=concepts --exclude-dir=superpowers .` Expected: only `kubernetes/parked/` and `docker/netbird`
- [ ] **Step 3:** `ansible-playbook --syntax-check`, `yamllint`, all tests. Expected: pass
- [ ] **Step 4:** Commit `chore: remove what belonged to the old servers`

## Gate to part 3

- One night of backups without a failed job, offsite copy checked
- Each node restarted once, one after the other: Vault unsealed, PostgreSQL with three ready instances, etcd healthy
