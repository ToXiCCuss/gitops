# AGENTS.md – GitOps (external apps via Argo CD and Ansible)

Extends the global instructions (`~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md`). Fill in project-specific details at the bottom.

## Scope
- This repo is only for **external (third-party) apps**, deployed via Argo CD (Kubernetes: Vault, Forgejo, Prometheus, cert-manager, NetBird, Argo itself) or Ansible (hosts).
- **Own Spring applications** are never deployed from here: Forgejo Actions deploys them with Helm (Forgejo organization `RJST`, repos `cicd-library`, `kubernetes-values`, `spring-boot-chart`). Only the deployer's permissions live here (`kubernetes/spring/kubectl/helm-deployer.yaml`).
- The **Developer Portal** (Backstage) is our own build and is deployed by Forgejo Actions the same way. Only its frame lives here: Gateway/VirtualService/NetBird (`kubernetes/management/kubectl/developer-portal.yaml`), Secret, namespace, Keycloak client and the Role of the deployer in the namespace `developer-portal`.
- Layout: `kubernetes/` (Argo CD), `ansible/` (hosts, roles), `docker/netbird` (the former NetBird server, goes with its move into the cluster), `databases/` (declared PostgreSQL access), `storage/` (declared buckets and S3 users), `scripts/`, `docs/` (documentation per topic, entry point `README.md`), `istio/` (input for a manual `istioctl install`, not synced by Argo CD).

## Core principle
- Git is the source of truth. All Applications run with `automated` (`prune` and `selfHeal`) on `targetRevision: master`: **a merge to `master` is a live deployment.** Prepare changes on a branch; never commit, push or merge without a request.
- Never run `kubectl apply`, `edit`, `patch`, `delete` or `helm install/upgrade` against the cluster. Any cluster access needs your approval first, even read-only (`get`, `describe`, `logs`), and only with a verified context (`kubectl config current-context`); access goes through the NetBird API proxy.
- Do not repair drift in the cluster (`selfHeal` would revert it anyway); fix it in Git or report it.

## Structure (app of apps)
- `kubernetes/kube-app-<domain>.yaml`: one Argo Application per domain (`cicd`, `databases`, `infra`, `management`, `monitoring`, `secrets`, `spring`, `storage`); it points to `kubernetes/<domain>/apps.yaml`.
- `kubernetes/<domain>/apps.yaml`: two Applications, `<domain>-helm` (sync wave 0) and `<domain>-kubectl` (sync wave 1). Helm charts come before the plain manifests.
- `<domain>/helm/<app>.yaml`: one Application per third-party chart (`repoURL` = chart repo, `targetRevision` = chart version, values inline via `plugin.env: HELM_VALUES`). `<domain>/kubectl/*.yaml`: plain manifests (CRDs, gateways, RBAC, network rules).
- The cluster is being rebuilt: `kubernetes/parked/` holds what is not deployed yet, no Application reads it. A file moves to `kubernetes/<domain>/` when its part is built (`docs/kubernetes.md`, "Parked manifests").
- Naming: file and Application names in lowercase `kebab-case`; Helm apps are named after the chart (`cert-manager.yaml`). Follow the neighboring files in the folder (e.g. `infra/kubectl` uses `kube-<topic>.yaml`).
- New domain = new `kube-app-<domain>.yaml` plus a folder with `apps.yaml`, `helm/`, `kubectl/`. Order of commissioning: section "Deployment guide" in `docs/kubernetes.md`.
- Internal gateway ports 8443–8455 belong to the platform apps here; 9000–9999 are Spring apps (`kubernetes-values/PORTS.md`). No overlap.

## Rules for changes
- Pin chart versions exactly (`targetRevision: v1.2.3`), never `*`, `latest` or branches. Renovate raises versions; do not guess or raise them by hand without a request.
- New Applications: `project: default`, `CreateNamespace=true`, resource requests and limits like the existing charts, explicit namespace.
- Deleting a file means deleting the resource (`prune`). For resources with data or dependencies (PVC, namespace, operators, CRDs, Vault) only after explicit confirmation.
- Never vendor huge upstream files (such as CRDs) into Git; take them from a pinned chart. Prometheus CRDs: `infra/helm/prometheus-operator-crds.yaml` (cert-manager in `infra` needs them already), bumped together with `prometheus.yaml`.
- Rights for the deployer of the pipelines (`helm-deployer`) stay namespaced and without RBAC or cluster-wide permissions. If the chart needs a new resource type, extend the role identically in `dev` and `prod` (there is no `qa` yet).

## Secrets
- No plaintext secrets in Git, not even base64. Runtime secrets live in Vault. Ansible holds no secrets (no ansible-vault): the NetBird join with its one-time setup key is a manual step.
- Never read, print or commit: `override.env` (only on the server, gitignored). Do not fill secrets manifests under `kubernetes/secrets/` with real values.
- Found a plaintext secret: report it, do not delete it silently (it is in the history, rotate the secret).

## Ansible, databases and storage
- Ansible: dry run first (see `docs/ansible.md`, section "Run"), apply only on explicit request.
- Database access is declared in `databases/postgresql.yaml`; the CronJob `postgresql-apply` applies it between 08:00 and 20:30 within 30 minutes of a merge to `master`, **including revokes and the deletions that the key `removed:` lists** (databases with all data, logins), never with `--prune`. So a change to the file is live like a merge for Argo CD. I change the files, I do not run `apply_declared.sh` against the server unless asked (`--dry-run` first).
- Buckets and S3 users are declared in `storage/identities.json`; the CronJob `rustfs-setup` applies the file every hour, **including the deletions under `removedBuckets`** (with all objects).

## Check before "done" (local, without cluster)
- YAML valid and schema-checked: `kubeconform -strict -ignore-missing-schemas` on changed `kubectl/` manifests, `yamllint` on all changed files.
- Paths and names in `apps.yaml`/`kube-app-*.yaml` match the folders, sync waves are in the right order.
- State the result of the check. What can only be verified in the cluster, name as "to be checked after the sync".
- In the PR description state: affected domains, impact (restart, downtime, data migration) and rollback (`git revert`).

## Project-specific
<!-- Cluster, hosts, specifics of this setup -->

<!-- file-type-rules:start -->
## File-type rules
Before creating or editing a file that matches a pattern, read the rule file and follow it.
- `**/*.sh`, `**/*.bash`: `.claude/rules/shell.md`
<!-- file-type-rules:end -->
