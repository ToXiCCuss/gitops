# GitOps

Infrastructure as code for a k3s cluster of three nodes (`nodecw01` to `nodecw03`). Only **third-party apps**; own Spring apps are deployed by Forgejo Actions (Helm), not from here.

> **A merge to `master` is a live deployment.** Prepare changes on a branch. Agent rules: [AGENTS.md](AGENTS.md).

## Contents

| Folder | Content | Docs |
|---|---|---|
| `kubernetes/` | Argo CD app-of-apps, one folder per domain | [kubernetes.md](docs/kubernetes.md) |
| `ansible/` | host setup: base, firewall, WireGuard between the nodes, k3s, NetBird client, node exporter | [ansible.md](docs/ansible.md) |
| `databases/` | declared PostgreSQL databases and logins | [databases.md](docs/databases.md) |
| `storage/` | declared buckets and S3 users | [backup-services.md](docs/backup-services.md#rustfs) |
| `scripts/` | `postgresql`, `storage`, `vault`, `lib` | per topic |
| `istio/` | `IstioOperator` for the manual `istioctl install` (not synced by Argo CD) | [kubernetes.md](docs/kubernetes.md#istio-installation) |
| `docs/concepts/` | concepts for larger changes before they are built | [k3s-three-nodes.md](docs/concepts/k3s-three-nodes.md), [forgejo-actions.md](docs/concepts/forgejo-actions.md), [valheim-server.md](docs/concepts/valheim-server.md), [postgresql-dev.md](docs/concepts/postgresql-dev.md) |

## Architecture

```mermaid
flowchart TB
  you["You / Renovate"] -->|"PR, merge"| git[("GitHub: gitops, branch master")]
  devices["Your devices"] -->|"VPN: internal apps, kubectl, SSH"| netbird
  subgraph cluster["k3s: nodecw01, nodecw02, nodecw03"]
    argocd["Argo CD"]
    vault[("Vault, 3 members")]
    db[("PostgreSQL for prod and for dev, 3 instances each")]
    s3[("RustFS, 1 replica")]
    netbird["NetBird, 1 server"]
    jobs["CronJobs: databases, S3 users, backups"]
  end
  git --> argocd
  git --> jobs
  argocd -->|"AVP reads secrets"| vault
  argocd -->|"sync"| db
  argocd -->|"sync"| s3
  jobs --> db
  jobs --> s3
  s3 -->|"offsite sync"| pcloud(["pCloud"])
```

- One node may fail: Vault and PostgreSQL go on with the other two. RustFS lives on `nodecw03`, the NetBird server on `nodecw02`; each is gone until its node is back
- `kubectl` reaches the cluster through NetBird, see [netbird.md](docs/netbird.md#kubectl-through-netbird)

## How a change goes live

```mermaid
flowchart LR
  pr["PR (you, Renovate)"] --> master[("master")]
  master -->|"automated sync, prune, selfHeal"| argo["Argo CD: Kubernetes"]
  master -->|"git clone in every run"| jobs["CronJobs: databases, S3 users, backups"]
  master -.->|"by hand: git pull + ansible-playbook"| hosts["Hosts: Ansible roles"]
  actions["Forgejo Actions (own Spring apps)"] -->|"helm upgrade"| spring["Namespaces dev and prod"]
```

| Target | Trigger | Rollback | Details |
|---|---|---|---|
| Kubernetes (`kubernetes/`) | merge to `master`, Argo CD syncs at once | `git revert` | [kubernetes.md](docs/kubernetes.md) |
| Hosts (`ansible/`) | by hand: dry run (`--check --diff`), then apply, on explicit request | `git revert` + re-run | [ansible.md](docs/ansible.md) |
| Databases (`databases/`) | CronJob `postgresql-apply` of each server (prod, dev), every 30 minutes 08:00-20:30 (no `--prune`) | `git revert` | [databases.md](docs/databases.md#declared-access) |
| Buckets, S3 users (`storage/`) | CronJob `rustfs-setup`, hourly | `git revert` | [backup-services.md](docs/backup-services.md#rustfs) |
| Scripts of the CronJobs (`scripts/`) | live with the next run | `git revert` | |
| Versions | Renovate PRs; image digests auto-merge except PostgreSQL, RustFS and the Valheim server | `git revert` | [updates.md](docs/updates.md) |

## Secrets

Nothing secret in Git (not even base64). Everything lives in Vault.

```mermaid
flowchart LR
  vault[("Vault")]
  vault -->|"AVP at sync time"| ksecrets["Kubernetes Secrets"]
  dbjob["CronJob postgresql-apply"] -->|"write only"| vault
  s3job["CronJob rustfs-setup"] -->|"S3 keys"| vault
  gitres[("Git: Vault Config Operator resources")] -->|"policies, roles"| vault
  vault -->|"Raft snapshot"| vbackup["CronJob vault-backup"]
```

| Where | Secrets | Docs |
|---|---|---|
| Vault `argocd/` | Kubernetes app secrets (rendered by the AVP plugin), restic passwords, root key of RustFS, S3 keys | [vault.md](docs/vault.md) |
| Vault `databases/` | DB passwords (the job can write, not read) | [databases.md](docs/databases.md#passwords-in-vault) |
| Ansible | none; the join token of k3s and the NetBird join are manual steps | [ansible.md](docs/ansible.md#join-token) |
| Password manager | restic passwords, pCloud `rclone.conf`, Vault unseal keys + root token | [backups.md](docs/backups.md#restore) |

## Backups

```mermaid
flowchart LR
  src["PostgreSQL (every 6 h), Vault, NetBird, Forgejo and Valheim (nightly)"] -->|restic| s3[("RustFS")]
  s3 -->|"rclone sync, every 6 h"| pcloud(["pCloud"])
```

Schedule, retention, restore and per-service setup: [backups.md](docs/backups.md), [backup-services.md](docs/backup-services.md).

## Docs

| Topic | File |
|---|---|
| Kubernetes, deployment guide, Istio, tracing, logs | [docs/kubernetes.md](docs/kubernetes.md) |
| Vault: init, secrets, operator, OIDC | [docs/vault.md](docs/vault.md) |
| Backups: overview, restore | [docs/backups.md](docs/backups.md) |
| Backup services: dumps, offsite sync, RustFS, Vault, NetBird, Valheim | [docs/backup-services.md](docs/backup-services.md) |
| Ansible roles, firewall, network between the nodes, k3s | [docs/ansible.md](docs/ansible.md) |
| Databases: scripts, audit log, declared access | [docs/databases.md](docs/databases.md) |
| NetBird: server, access, internal apps, `kubectl` | [docs/netbird.md](docs/netbird.md) |
| Keycloak and OIDC logins | [docs/keycloak.md](docs/keycloak.md) |
| Forgejo, Developer Portal | [docs/apps.md](docs/apps.md) |
| Valheim server: setup, copy a world in, restore | [docs/valheim.md](docs/valheim.md) |
| Renovate | [docs/updates.md](docs/updates.md) |
| DNS failover of the public records | [docs/dns-failover.md](docs/dns-failover.md) |

## Quick commands

| Task | Command |
|---|---|
| Ansible dry run | `cd ansible && ansible-playbook -i inventory.ini site.yml --check --diff` |
| Databases backup now | `kubectl -n postgresql create job --from=cronjob/postgresql-backup postgresql-backup-now` (dev: `-n postgresql-dev`) |
| Apply declared databases now | `kubectl -n postgresql create job --from=cronjob/postgresql-apply postgresql-apply-now` (dev: `-n postgresql-dev`) |
| State of the backups | `kubectl get jobs -A \| grep backup` |
| Argo CD apps | `kubectl get applications -n argocd` |

## Rules

- Git is the source of truth; no `kubectl apply/edit/patch/delete` or `helm install/upgrade` against the cluster (fix drift in Git)
- Pin versions exactly; Renovate raises them
- Deleting a file deletes the resource (`prune`): take care with PVCs, namespaces, operators, CRDs, Vault
- No plaintext secrets in Git; found one: report it and rotate it
