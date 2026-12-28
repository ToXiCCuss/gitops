# Three-Node Cluster, Part 4: Forgejo and Runners Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** Forgejo runs in the new cluster with its old repositories and packages, is backed up every night, and Forgejo Actions builds and publishes again.

**Architecture:** The parked manifests move back to `kubernetes/cicd/` with the new addresses. Forgejo starts with an empty volume, then the job `forgejo-restore` replaces volume and database with one snapshot from RustFS. NetworkPolicies close the database and the storage before the first runner starts, KEDA and the runners come last.

**Tech Stack:** Forgejo chart 17.3.5 (Forgejo 15 LTS), KEDA 2.21.2, restic, CloudNativePG, RustFS, Istio, NetworkPolicies (kube-router of k3s), Ansible

**Spec:** [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md), [forgejo-actions.md](../../concepts/forgejo-actions.md), [roadmap](2026-12-24-k3s-three-nodes-roadmap.md), row 4

## Global Constraints

- The operator runs every command that changes a cluster, a host or Vault, and types all secrets. Every push to `master` needs an explicit yes
- `pCloud:/Backups/before-wipe` is never written to or deleted
- `security.secret_key` of `argocd/forgejo` never changes: it encrypts secrets in the restored database
- Versions stay as parked, Renovate raises them
- Docs that a change makes wrong are updated in the same commit

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Node of Forgejo | `nodecw01` by `nodeSelector` | not `nodecw03`, where RustFS holds its backup, and not `nodecw02`, so that one lost node does not take the VPN server and Git together |
| Runner caches | no fixed node, the first job decides | they fill up again |
| Image pulls of the nodes | `gw-forgejo` gets the ClusterIP `10.43.0.53`, the nodes get `10.43.0.53 forgejo.pcloud.rjst.de` in `/etc/hosts` | the nodes take no DNS from NetBird. The address is in the range that Kubernetes keeps for fixed ones, and free (checked 2026-12-28) |
| `/etc/hosts` | the role writes the line also into `/etc/cloud/templates/hosts.debian.tmpl` | cloud-init rewrites `/etc/hosts` at every boot (`manage_etc_hosts: True` on all three nodes). A setting in `cloud.cfg.d` does not help, the user data of ZAP wins over it |
| NetworkPolicies | allow list for incoming connections in `postgresql` and `storage` | a build runs foreign code. It needs neither the database nor the S3 |
| Order | policies and hosts, then Forgejo with restore, then KEDA with runners: three pushes | a build must not start before the images and `cicd-library` are back |
| Renovate, `helm-deployer` in `dev`/`prod` | part 5 | Renovate merges by itself, and every merge would deploy into namespaces that do not exist yet |

Not part of this plan: Spring apps, Developer Portal, Valkey, the repo `gitops-prod` (its policy still reads `jenkins/data/*`), the Keycloak login of the RustFS console (waits for the next RustFS release).

## Review Focus

- A backup or `postgresql-apply` connects seconds after its pod started, before kube-router knows its address: it must retry and not fail → Task 1 Step 1
- The repository `forgejo/restic` is missing or not reachable: the backup ends with an error and Forgejo keeps running. It never creates a new repository → Task 3 Step 1
- The backup fails halfway or is stopped by its deadline: Forgejo starts again → Task 3 Step 1
- The restore fails halfway: Forgejo stays at 0, a second run repairs it → Task 3 Step 1
- A node restarts: the line in `/etc/hosts` is still there and an image of Forgejo can be pulled → Task 2 Step 5

---

### Task 1: NetworkPolicies for the database and the storage

**Files:** Create `kubernetes/databases/kubectl/kube-postgresql-network-policy.yaml`, `kubernetes/storage/kubectl/kube-network-policy.yaml`, `tests/network/policies-test.sh`. Modify `docs/{databases,kubernetes}.md`, the roadmap (part 5 adds `dev`, `prod` and `developer-portal`)

**Interfaces:** Produces the NetworkPolicies `postgresql` (namespace `postgresql`) and `storage` (namespace `storage`), both `podSelector: {}`, `policyTypes: [Ingress]`. Namespaces are selected by `kubernetes.io/metadata.name`.

| Policy | Port | From |
|---|---|---|
| `postgresql` | all | pods of the namespace itself (replication, jobs) |
| | 5432 | `keycloak`, `forgejo`, `netbird` (access from the devices) |
| | 8000 | `cnpg-system` (the operator, otherwise no failover) |
| | 9187 | `prometheus` |
| `storage` | all | pods of the namespace itself |
| | 9000 | `postgresql`, `vault`, `netbird-server`, `forgejo` |
| | 9001 | `istio-internal` (console) |

- [x] **Step 1:** Write `policies-test.sh` with a k3d cluster (k3s brings the controller) and plain listeners on the ports above, with the labels of the real namespaces. Assert: every row connects; `forgejo-runner` and `testcontainers` reach none of the ports; a new pod in `forgejo` that connects at once succeeds within 10 s of retries. Run it. Expected: FAIL, `forgejo-runner` still connects
- [x] **Step 2:** Write both policies, run the test again. Expected: PASS
- [x] **Step 3:** `kubeconform`, `yamllint`, docs. Commit `feat(security): let only known apps reach the database and the storage`
- [x] **Step 4 [operator]:** Push. Expected: within 10 minutes all targets of the job `postgresql` are up, the login at Keycloak works, `postgresql-rw.pcloud.rjst.de:5432` answers on the PC, `https://s3-admin.pcloud.rjst.de/rustfs/console/` opens
- [x] **Step 5 [operator]:** Run each backup once with `kubectl create job --from`: `postgresql-backup`, `vault-backup`, `netbird-backup`, `check-backup`, `offsite-sync-backup`, `rustfs-setup`. Expected: all `Complete`. Otherwise revert the commit

### Task 2: Nodes find the registry

**Files:** Modify `ansible/roles/k3s/tasks/main.yml`, `ansible/group_vars/all/main.yml`, `ansible/tests/k3s_nodes.yml`, `docs/ansible.md`

**Interfaces:** Produces `k3s_registry_address: 10.43.0.53` and `k3s_registry_host: forgejo.pcloud.rjst.de`. Task 3 gives `gw-forgejo` the same address.

- [x] **Step 1:** Extend `tests/k3s_nodes.yml`: the address is inside `10.43.0.16`–`10.43.0.255` and equals `clusterIP` of `gw-forgejo` in the manifest (path as a variable: parked now, `cicd` after Task 3). Run it for the three hosts. Expected: FAIL
- [x] **Step 2:** Add the task to the role: `lineinfile` for `/etc/hosts` and `/etc/cloud/templates/hosts.debian.tmpl`, `regexp` on the host name, tag `k3s_registry`, no restart of k3s. Set `clusterIP: 10.43.0.53` in the manifest. Run the test. Expected: PASS
- [x] **Step 3:** `ansible-playbook --syntax-check`, docs. Commit `feat(ansible): let the nodes find the registry of Forgejo`
- [x] **Step 4 [operator]:** On each node dry run (`--check --diff --tags k3s_registry`), then apply. Expected: only the two files change, k3s keeps running
- [x] **Step 5 [operator]:** Restart `nodecw01`, wait until all its pods run. Expected: `getent hosts forgejo.pcloud.rjst.de` answers `10.43.0.53` on it

### Task 3: Forgejo with restore, backup and alerts

**Files:**
- Move to `kubernetes/cicd/`: `helm/forgejo.yaml`, `kubectl/{forgejo,forgejo-backup}.yaml`. To `kubernetes/secrets/`: `forgejo-backup.yaml` and the namespace `forgejo`. To `kubernetes/monitoring/kubectl/`: `alert-rules-forgejo.yaml`, `dashboard-forgejo.yaml`
- Create `tests/cicd/forgejo-backup-test.sh`
- Modify `tests/jobs/network-test.sh`, `kubernetes/monitoring/kubectl/alert-rules-backups.yaml`, `tests/monitoring/{backups-alerts.yaml,stack-test.sh}`, `docs/{apps,backups,backup-services,kubernetes,netbird}.md`

**Interfaces:** Consumes the policies of Task 1 and the address of Task 2. Produces Forgejo at `https://forgejo.pcloud.rjst.de` for Task 4.

Changes to the moved files:
- `helm/forgejo.yaml`: `HOST: postgresql-rw.postgresql.svc.cluster.local:5432`, `nodeSelector: {kubernetes.io/hostname: nodecw01}`
- `forgejo-backup.yaml`: `PGHOST` the same host, `RESTIC_REPOSITORY: s3:http://rustfs.storage.svc.cluster.local:9000/forgejo/restic` in both CronJobs; `installPackages` with `INSTALL_TIMEOUT_SECONDS=60` and three attempts like `kube-netbird-backup.yaml`; `restic unlock` instead of `restic init`, before Forgejo is stopped; comments without `docker01`
- `alert-rules-backups.yaml`: `forgejo-backup` in every rule of the group, 26 h in `BackupTooOld`

- [x] **Step 1:** Write `forgejo-backup-test.sh` after the pattern of `tests/netbird/backup-test.sh`: the scripts of the ConfigMap, a local RustFS, PostgreSQL 18, a `kubectl` that only records its calls. Cases: backup and restore bring back a file and a table row changed in between; a missing repository ends with an error, creates none and never calls `scale --replicas=0`; a failing `pg_dump` and a TERM during the backup both end with `scale --replicas=1`; a failing `psql` leaves Forgejo at 0, a second restore succeeds. Run it. Expected: FAIL at the missing repository
- [x] **Step 2:** Add the missing cases: `network-test.sh` reads `common.sh` together with `backup.sh`; `backups-alerts.yaml` gets a failed, an old and a missing `forgejo-backup`, and `ForgejoStopped` after 15 minutes but not during a backup. Run both. Expected: FAIL
- [x] **Step 3:** Move and change the files. Run the three tests, `stack-test.sh`, `helm template`, `kubeconform`, `istioctl analyze`, `yamllint`, and `git grep -n "docker01\|server\.lan" kubernetes/cicd`. Expected: tests pass, no match
- [x] **Step 4:** Docs: restore steps, the backup in the table and no longer under "Not covered", listeners 8453 and 8455 as deployed, `forgejo/` instead of `jenkins/`. Commit `feat(cicd): run Forgejo in the new cluster`
- [x] **Step 5 [operator]:** Check the keys in Vault, names only. Expected in `argocd/forgejo`: `admin.password`, `oidc.client_secret`, `security.secret_key`, `security.internal_token`, `database.username`, `database.password`, `backup.restic_password`, `backup.s3_access_key`, `backup.s3_secret_key`, `runner.registration_token`; in `forgejo/pipeline`: `FORGEJO_USERNAME`, `FORGEJO_TOKEN`
- [x] **Step 6 [operator]:** Push, wait until the Secret `forgejo-backup` exists, then apply `kubernetes/kube-app-cicd.yaml` once in the context `nodecw`. Expected: `forgejo` is `Healthy` with an empty volume. Go on with Step 7 at once, in any case before 02:00 UTC: a backup now would make the empty volume the newest snapshot
- [x] **Step 7 [operator]:** Start the restore: `kubectl --context nodecw -n forgejo create job forgejo-restore-now --from=cronjob/forgejo-restore`. Expected: the list in the log ends with a snapshot from 2026-12-27, made before this push (the last change of a repository was on 2026-12-26), and the log ends with `Restore of latest finished`; the database counts 12 repositories, 19 packages, 7 users
- [x] **Step 8 [operator]:** Expected: login through Keycloak; `git fetch` over SSH in `E:\Projects\cicd-library-forgejo` without a changed host key and `git status` equal to `origin/master`; on every node `crictl pull forgejo.pcloud.rjst.de/rjst/ci-helm:1.0.0` works
- [x] **Step 9 [operator]:** Run `forgejo-backup`, then `check-backup`. Expected: both `Complete`, Forgejo is back after 1 to 2 minutes, no alert

### Task 4: Runners

**Files:** Move to `kubernetes/cicd/`: `helm/keda.yaml`, `kubectl/{forgejo-runner,testcontainers,helm-deployer}.yaml`. To `kubernetes/secrets/`: `forgejo-runner.yaml`, the namespaces `forgejo-runner` and `developer-portal` (`helm-deployer.yaml` has a Role in it). Modify `docs/{apps,kubernetes,updates}.md`, the roadmap (Renovate in part 5). In the repo `cicd-library`: `actions/vault-secrets/action.yml`, `README.md`

**Interfaces:** Consumes Forgejo and its images from Task 3, the Vault role `ci` with `forgejo/data/*` (live).

- [x] **Step 1:** Move the files, `kubeconform`, `helm template`, `yamllint`, `policies-test.sh`. Expected: pass. Commit `feat(cicd): run the runners of Forgejo Actions in the new cluster`
- [x] **Step 2 [approval, other repo]:** In `cicd-library` change the default of `path` from `jenkins/data/jenkins` to `forgejo/data/pipeline`, also in the README. Commit `fix: read the pipeline secrets from the new Vault path`
- [x] **Step 3 [operator]:** Push `cicd-library`. Its workflow `verify` waits for a runner, that is expected
- [x] **Step 4 [operator]:** Push this repo. Expected: `keda` is `Healthy`, `kubectl -n forgejo-runner get scaledjob` shows six times `READY True` (`cicd-kubectl` may fail at first, it is tried again until the CRDs and namespaces exist), the waiting `verify` turns green
- [x] **Step 5 [operator]:** Start a build of `spring-boot-chart` (`master`): labels `maven` and `helm`, Vault login, push to the registry. Expected: green, the package `spring-boot-chart` has a new date
- [x] **Step 6 [operator]:** (done with `edgerunner-service` instead, `forgejo-example` no longer exists) Push an empty commit to a new branch `feature/new-cluster` of `forgejo-example`: labels `maven`, `buildpacks`, `helm`, no deploy. Expected: green, `deploy-dev` skipped
- [x] **Step 7 [operator]:** Start the build of `rt-games-launcher`. Expected: green. It binds `tauri-cache`, until then `cicd-kubectl` stays `Progressing` and `ArgoAppProgressingTooLong` may fire
- [x] **Step 8:** Check from a pod with the labels of a runner that `postgresql-rw.postgresql:5432` and `rustfs.storage:9000` do not answer

## Gate

- All Applications `Synced` and `Healthy`, every target up, no alert open
- Builds with the labels `maven`, `buildpacks`, `helm` and `tauri` are green. `buildkit` and `deploy` follow in part 5 with the first app
- The next morning `forgejo-backup` ran by itself at 02:00 UTC and `offsite-sync-backup` copied it to pCloud

## Rollback

`git revert` of the push. The plain manifests are pruned. The Applications `forgejo` and `keda` have no finalizer, so only the Application itself goes: the pods keep running and the operator removes them by hand. The volume of Forgejo stays (`helm.sh/resource-policy: keep`), and the data can be restored from `forgejo/restic` at any time.
