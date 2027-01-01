# Updates (Renovate)

Two instances, because one run of Renovate only works with one platform: the GitHub app for this repository, which stays on GitHub, and a CronJob in the cluster for the repositories in Forgejo.

## This repository

Renovate (GitHub app, `renovate.json`) opens a pull request for every new version as soon as it is released (no minimum release age). It covers Helm charts and manifests of `kubernetes/`, images written as `image: <name>:<tag>@<digest>` in the inline Helm values of `kubernetes/*/helm/`, the PostgreSQL image (`imageName`) and `k3s_version` in `ansible/roles/k3s/defaults/main.yml`.

| What | How it is merged | Then |
|---|---|---|
| Digest updates of every pinned image (CronJobs, Alloy, Keycloak, Argo CD), except PostgreSQL, RustFS and the Valheim server | **Renovate itself**, at any time; no CI check in front | Argo CD syncs them: Keycloak restarts both pods at once, no login for 1 to 2 minutes ([keycloak.md](keycloak.md)). The Argo CD images only reach the cluster with the next manual helm upgrade. Rollback `git revert` |
| Everything else | by hand | merge to `master` is live in Argo CD within minutes |
| Argo CD | PR only raises the chart version in `kubernetes/argocd-values.yaml`, by hand | run the `helm upgrade` in the first lines of that file ([kubernetes.md](kubernetes.md#1-bootstrap-argo-cd)), `helm list -n argocd` shows the installed version. Rollback `helm rollback argocd -n argocd` and `git revert` |
| k3s | PR only raises `k3s_version` | upgrade stays manual, dry run first ([ansible.md](ansible.md#k3s)). The alert `K3sOutdated` reminds of it from the merge until every node is done; release candidates ignored |
| NetBird server and dashboard | one PR for both, by hand, soon after the release: the server is public | back up **before** the merge ([netbird.md](netbird.md#update)); the VPN is gone for about a minute |
| Istio (`istioctl`) | one PR with the chart of the internal gateway, by hand | the merge raises the version in the alert `IstioOutdated`, which reminds of `istioctl install` until it is done ([kubernetes.md](kubernetes.md#istio-installation)) |

- **PostgreSQL and RustFS, also digests:** merged by hand, not at the time of a backup. PostgreSQL restarts one instance after the other and changes the primary at the end, RustFS is gone for a moment
- **Valheim server, also digests:** merged by hand while nobody plays, the restart disconnects the players. The digests of `kube-valheim.yaml` (server and `alpine`) come in one PR "valheim"
- Digest updates are merged for everything else, patch updates are reviewed by hand, minor and major updates come as single PRs; the exceptions are the groups for monitoring, netbird, valheim and postgresql-dev
- kube-prometheus-stack and prometheus-operator-crds come in one PR "monitoring", major updates included; compare the prometheus-operator appVersion of both before merging

### Major version of PostgreSQL

First the server of dev, at least one week later the one of prod. Renovate opens a pull request for each. The one for prod stays open until then. For each server:

1. In the same pull request, raise `postgresql<version>-client` in its three jobs (`kube-postgresql[-dev]-{apply,backup,restore}.yaml`): an older `pg_dump` refuses a newer server. For dev `tests/postgresql/dev-manifests-test.sh` fails without it
2. Directly before the merge, run a backup ([backup-services.md](backup-services.md#database-dumps)) and take its two snapshots out of the retention, otherwise they are gone after two days. After the conversion this backup is the only way back. On a node, for dev with `restic-dev`:

```bash
secret() { kubectl -n storage get secret check-backup -o jsonpath="{.data.$1}" | base64 -d; }
export AWS_ACCESS_KEY_ID=$(secret AWS_ACCESS_KEY_ID) AWS_SECRET_ACCESS_KEY=$(secret AWS_SECRET_ACCESS_KEY)
export RESTIC_PASSWORD=$(secret RESTIC_PASSWORD_DATABASES)
export RESTIC_REPOSITORY=s3:http://$(kubectl -n storage get service rustfs -o jsonpath='{.spec.clusterIP}'):9000/databases/restic
restic tag --tag postgresql-roles --set before-upgrade-roles latest
restic tag --tag postgresql --set before-upgrade latest
restic snapshots --compact          # one snapshot of each new tag, from just now
```

3. Merge, not at the time of a backup. The operator stops all instances, converts the data and builds the replicas again: 54 s without an answer with a tiny database (`tests/postgresql/major-upgrade-test.sh`), longer with more data. If the image is missing or `pg_upgrade` refuses the server, `git revert` brings the old version back
4. On the primary, run `ANALYZE` in every database, and `update_extensions.sql` in the data folder if it exists:

```bash
kubectl -n <namespace> exec <primary> -c postgres -- vacuumdb --all --analyze-only
kubectl -n <namespace> exec <primary> -c postgres -- sh -c 'cd "$PGDATA" && if [ -f update_extensions.sql ]; then psql -f update_extensions.sql; fi'
```

5. Run `postgresql-apply` (nothing `created` or `stored`) and a backup by hand. For dev also test a restore of one database ([databases.md](databases.md#restore-into-the-cluster)), then check the apps and the alerts for the week
6. When the new version stays: `restic forget --tag before-upgrade --tag before-upgrade-roles --keep-last 1 --group-by tags` keeps only the snapshots of the last upgrade

**Back to the old version after the conversion.** Everything written since the backup is lost, and the server is deleted. Stop the apps, `git revert` the pull request and wait for the sync. Then make the old snapshots the newest ones that the restore finds (variables as above), delete the Cluster with its volumes and restore:

```bash
restic tag --tag postgresql --tag postgresql-roles --set set-aside
restic tag --tag before-upgrade-roles --set postgresql-roles
restic tag --tag before-upgrade --set postgresql
kubectl -n <namespace> delete cluster postgresql     # deletes all data of this server, Argo CD creates an empty one
```

Continue with [Restore into the cluster](databases.md#restore-into-the-cluster). The snapshots `set-aside` hold the other backups, also the newer ones, and are not cleaned up by themselves.

## Repositories in Forgejo

CronJob `renovate` (`cicd/kubectl/renovate.yaml`, every day at 8:00 and 12:00, Europe/Berlin). It only works on the repositories listed in its ConfigMap and opens the pull requests as `cicd`. The push starts the normal build. No access to the API of github.com: pull requests contain no release notes.

- **Add a repository:** `renovate/**` in the branches of its `.forgejo/workflows/build.yml` (otherwise the pull requests are not built), then the name in `repositories` of the ConfigMap. It needs no `renovate.json`
- **Groups:** at most two pull requests per repository, one with all minor and patch updates and one with all major updates. The rules are in the ConfigMap and apply to every repository. A `renovate.json` in a repository is only for exceptions: with `config:recommended` in it, the groups of that preset win over these, so delete the old file when you add such a repository
- **Merge:** minor and patch updates are merged by a later run as soon as the build is green, major updates by hand. A red or missing build is never merged (tested on 2026-12-22 against a local Forgejo 15.0.14). The merge reaches `dev` with the next release. `developer-portal` deploys on every push to its default branch, so it needs a rule with `automerge: false` before it is added
- **Remove a repository:** take the name out of the list, close its open pull requests by hand
- **Own workflows and actions** (`cicd-library`) follow `master` and are left out
- **Run now:** `kubectl -n renovate create job --from=cronjob/renovate renovate-manual`

Set up once, **before the merge** (without the value in Vault the whole `secrets` app cannot render):

1. The user `cicd` needs an email address, it ends up in the commits
2. Its team in `RJST` has write access to code, issues and pull requests
3. Access token `renovate` of `cicd`: `repository` and `issue` read and write, `user` and `organization` read
4. Vault, new secret `argocd/renovate`, key `token`
