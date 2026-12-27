# Three-Node Cluster Part 4: Keycloak - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The login through Keycloak works again for Vault and Argo CD.

**Architecture:** The manifests from before the rebuild move out of `parked/`. The restored database already holds the realm `rjst`, its users and clients, so Keycloak starts with them.

**Tech Stack:** Keycloak 26.8.4, chart `keycloakx` 7.4.1, keycloak-config-cli 6.6.0-26, PostgreSQL 18 (CloudNativePG)

**Spec:** `docs/concepts/k3s-three-nodes.md`

## Global Constraints

- The operator runs every command that changes something. Every push to `master` needs their yes
- The version of Keycloak stays that of the restored database (26.8.4): a downgrade is not supported
- Every key of the three new Secrets exists in Vault before the push, a missing one stops the rendering of **all** Secrets
- Monitoring and Forgejo get their own plans

## Review Focus

- Vault reads the discovery document of Keycloak when its login is configured, and Keycloak starts later than the operator: the operator must try again until it answers
- The Job `keycloak-config` starts before Keycloak: it waits 180 s and is retried twice
- The node of Keycloak is lost: no login, only the emergency logins (open for part 7)

### Task 1: Keycloak

**Files:** Move out of `parked/`: `infra/helm/keycloak.yaml`, `infra/kubectl/kube-gw-keycloak.yaml`, `infra/kubectl/kube-keycloak-config.yaml`, `infra/kubectl/kube-vault-config-oidc.yaml`, `secrets/{keycloak,argocd-oidc,vault-oidc}.yaml` and the namespace `keycloak`. Modify `docs/keycloak.md`, `docs/netbird.md`, `README.md`, concept, roadmap

- Database host: `postgresql-rw.postgresql.svc.cluster.local`
- The client `rustfs` keeps its old address until Task 2

- [x] **Step 1:** Move and change the files, `helm template`, `kubeconform`, `istioctl analyze`, `yamllint`. Expected: no error
- [x] **Step 2:** Run the image with PostgreSQL 18 and import the realm file twice. Expected: both imports succeed, the issuer is `https://auth.pcloud.rjst.de/realms/rjst`
- [x] **Step 3:** Commit `feat(infra): run Keycloak in the new cluster`
- [x] **Step 4 [operator]:** Check the keys in Vault, names only. Expected: `argocd/keycloak` has `database.username`, `database.password`, `bootstrap_admin_password`, `config.username`, `config.password`, `rustfs.client_secret`, `rt_games_admin_frontend.client_secret`; `argocd/developer-portal` has `oidc.client_secret` and `keycloak_sync.client_secret`; `argocd/{argocd,vault,prometheus,forgejo}` have `oidc.client_secret`
- [x] **Step 5 [operator]:** Push. Expected: all Applications `Healthy`, `keycloak-0` ready, Job `keycloak-config` complete
- [x] **Step 6 [operator]:** Log in at `https://auth.pcloud.rjst.de/admin/`, at Vault (method OIDC, role `default`) and at Argo CD. Expected: all three work with the users from before the rebuild

### Task 2: Console of RustFS

**Files:** Modify `kubernetes/storage/kubectl/kube-rustfs.yaml`, the client `rustfs` in `kube-keycloak-config.yaml`, `docs/backup-services.md`, `docs/netbird.md`. Create the gateway next to RustFS, internal port 8447

- `https://s3-admin.pcloud.rjst.de` with the login of Keycloak, only through NetBird. Old settings: `git show 4d8b6c7:docker/rustfs/default.env`
- Found while testing: the login with Keycloak is broken in RustFS 1.1.0 and fixed in no release yet ([issue](https://github.com/rustfs/rustfs/issues/10666)). The settings go in now, until the update the key login works. No downgrade and no unreleased image: RustFS holds the backups
- The push restarts RustFS: not during a backup or the offsite sync

- [x] **Step 1:** Extend `tests/storage/rustfs-test.sh`: with the OIDC settings RustFS starts while Keycloak does not answer. Expected: FAIL without the settings
- [x] **Step 2:** Implement, run the tests in `tests/storage/`, `kubeconform`, `istioctl analyze`. Expected: pass
- [x] **Step 3:** Commit `feat(storage): open the console of RustFS`
- [ ] **Step 4 [operator]:** Push. Expected: the key login works, the next backup job is `Complete`. After the update of RustFS: login with the role `consoleAdmin`
