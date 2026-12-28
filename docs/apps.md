# Apps

> Valkey, the Developer Portal and Renovate are not deployed in the new cluster yet, their manifests are in `kubernetes/parked/` ([roadmap](superpowers/plans/2026-12-24-k3s-three-nodes-roadmap.md)).

Setup that goes beyond "merge and sync". Common pattern for apps with Keycloak login and a database:

| Step | Where |
|---|---|
| Database | declare in `databases/postgresql.yaml`, the CronJob `postgresql-apply` creates it after the merge ([databases.md](databases.md#declared-access)); owner password lands in Vault `databases/...` |
| Generated secrets | `scripts/vault/Generate-Secrets.ps1` and DB-copy block in [vault.md](vault.md#secrets) |
| Keycloak client | `kubernetes/infra/kubectl/kube-keycloak-config.yaml` (realm file), a line for the client secret in `kubernetes/secrets/keycloak.yaml` (`keycloak-config`) **before the merge**; the Job applies it after the sync ([keycloak.md](keycloak.md#realm-as-code)) |
| NetBird | nothing by hand: the nameserver group for `pcloud.rjst.de` and the CoreDNS rewrite answer every `<app>` ([netbird.md](netbird.md#configuration-for-kubernetes)) |

## Forgejo

`cicd/helm/forgejo.yaml`: Forgejo (LTS, rootless) as package registry for own libraries (Maven), container images and Helm charts (org `RJST`) and with [Actions](#actions). Git over HTTPS and SSH (`git@forgejo.pcloud.rjst.de:<owner>/<repo>.git`, built-in SSH server, internal gateway listener 8455, needs TCP 22 in the NetBird policy, see [netbird.md](netbird.md#internal-apps)). The chart recreates config, the local admin `localadmin` (emergency login, password from Vault) and auth source `keycloak` at every start. Keycloak login only, no registration. Public content (the packages of `RJST`) is readable anonymously, so the pipelines and the cluster pull without credentials; new repositories start private.

- **Before the first sync:** `forgejo` is declared in `databases/postgresql.yaml` (the CronJob `postgresql-apply` creates it), then `Generate-Secrets.ps1 -Mount argocd` creates `argocd/data/forgejo` (`admin.password`, `oidc.client_secret`, `security.secret_key`, `security.internal_token`), last block copies DB user and password. **Never change `security.secret_key`** (encrypts auth-source secret, 2FA)
- **Keycloak:** client `forgejo`, secret `FORGEJO_CLIENT_SECRET` (`vault kv get -field=oidc.client_secret argocd/forgejo`). Client role `forgejo` `user` or `admin` (`admin` = site admin); a user without one is refused. First login creates the user (claim `nickname`)
- **NetBird:** nothing by hand (nameserver group)
- **Node:** pinned to `nodecw01`, where its volume is. Not next to RustFS, which holds the backup
- **Address for the nodes:** `gw-forgejo` has a fixed ClusterIP, the nodes find it through `/etc/hosts` ([ansible.md](ansible.md#k3s))
- **Maven:** packages belong to a user or organization (e.g. `rjst`). URL `https://forgejo.pcloud.rjst.de/api/packages/<owner>/maven` for `<distributionManagement>` (releases and snapshots) and `<repositories>`. Login with the Forgejo username + access token with scope `package` (**Settings > Applications**) in a `<server>` of `settings.xml`, never the Keycloak password. Pods reach the URL through the CoreDNS rewrite to the internal gateway
- **Metrics:** `/metrics` with a ServiceMonitor (job `forgejo-http`), only inside the cluster: the VirtualService answers 404. Dashboard **Forgejo** in folder Applications (`monitoring/kubectl/dashboard-forgejo.yaml`): health, runner pods, test pods (Testcontainers), requests, resources, logs. It cannot show failed builds: the runner pod ends normally and Forgejo has no metric for them

### Actions

Builds and deploys all own applications, see [forgejo-actions.md](concepts/forgejo-actions.md). KEDA (`cicd/helm/keda.yaml`) starts one pod per waiting job in the namespace `forgejo-runner` (`cicd/kubectl/forgejo-runner.yaml`), Forgejo deletes the runner after the job. `runs-on` picks the image and the rights: `maven`, `buildpacks`, `buildkit` and `helm` run as `pipeline`, only `deploy` runs as `helm-deployer`, `tauri` gets no token at all; at most 3 pods (1 for `tauri`) per label run at once, further jobs wait. A job logs in to Vault with role `ci` and reads the KV engine `forgejo/`.

**Before the merge**, by hand:

1. Access token for the registration: as an owner of `RJST` in Forgejo **Settings > Applications**, scope `write:organization`, nothing else. Without this value the Secret cannot render and the whole `secrets` app fails (`kv_set`: [vault.md](vault.md#secrets)):

   ```bash
   read -rsp 'Forgejo registration token: ' token; echo; kv_set -mount=argocd forgejo runner.registration_token="$token"
   ```

2. Runner images `rjst/ci-maven:1.0.0`, `rjst/ci-helm:1.0.0` (also for `deploy`), `rjst/ci-buildpacks:1.0.0`, `rjst/ci-buildkit:1.0.0` and `rjst/ci-tauri:1.0.0` in the Forgejo registry, built from `images/` of the new `cicd-library`. Missing images only fail the jobs (`ImagePullBackOff`)

- Check after the sync: `kubectl -n forgejo-runner get scaledjob` shows `READY True`. `False`: token or address wrong, see `kubectl -n keda logs deploy/keda-operator`
- The Application `cicd-kubectl` stays `Progressing` until the first `maven` job has bound the volume `maven-repo` and the first `tauri` job the volume `tauri-cache`
- A new image gets a new tag here, the pods do not pull an existing tag again
- Replace the token: write the new one to Vault, Hard Refresh of the Application `secrets`, delete the old one in Forgejo

### Move a repository

From GitHub (`RJST-DEVELOP`) to Forgejo (`RJST`). There is no mirror: the repository on GitHub keeps the state of the move.

1. Merge or close the open pull requests on GitHub, they do not move
2. Nothing to create: the first push creates the private repository in `RJST` (`ENABLE_PUSH_CREATE_ORG`). Check the name in the address, a typo creates a wrong repository
3. Push all branches and tags, the default branch first, and check it in **Settings**. The commit that adds `.forgejo/workflows/` also removes the `Jenkinsfile`
4. Compare: `git ls-remote` shows the same branches and tags in both places, except for the new commit
5. Every checkout: `git remote set-url origin ssh://git@forgejo.pcloud.rjst.de/RJST/<repo>.git`
6. Updates: add the repository to Renovate ([updates.md](updates.md#repositories-in-forgejo))

- All repositories in use have moved (2026-12-22), except `gitops` and `gitops-prod`, which stay on GitHub. `kubernetes-values` is only pushed to Forgejo

### Bot `cicd`

One user for all automation, one token per purpose with only the scopes it needs. A token can never do more than the user, so scope and team have to match.

**Team `cicd` in `RJST`:** access to all repositories, may create repositories, custom access:

| Unit | Access | Needed by |
|---|---|---|
| Code | write | Renovate, developer-portal |
| Issues | write | Renovate |
| Pull requests | write | Renovate, developer-portal |
| Packages | write | pipelines |
| Actions | write | release train (starts workflows) |
| Releases, Wiki, Projects, external wiki and issues | none | |

**Tokens:**

| Token | Scopes | In Vault |
|---|---|---|
| pipelines | `package` and `repository`: read and write | `forgejo/pipeline`, key `FORGEJO_TOKEN` (the user is `FORGEJO_USERNAME`) |
| `renovate` | `repository` and `issue`: read and write, `user` and `organization`: read | `argocd/renovate` ([updates.md](updates.md#repositories-in-forgejo)) |
| `developer-portal` | `repository` and `organization`: read and write | `argocd/developer-portal` ([below](#developer-portal)) |

- The pipelines need `repository` read to check out the private `kubernetes-values`, and write only for the release train
- **Accepted risk:** every job that logs in to Vault can read the token of the pipelines. With write access it can push to every repository of `RJST`, also to `cicd-library`, whose `master` all pipelines run
- Replace the token of the pipelines: write the new one to Vault, run one build that publishes and deploys, then delete the old one in Forgejo

### Release train

The repository `RJST/release-train` releases several applications with one start by hand and brings them to `dev`, on request also to `prod`, for example after a change of the shared chart `spring-boot`. It starts the workflows `release.yml` and `deploy.yml` of the applications with the token of the pipelines. Start and failures: `README.md` there.

### Package cleanup

Cleanup rules live in the database, not in this repository: org `RJST` → **Settings → Packages → Cleanup rules**. Only one rule per package type; check it with **Preview** before enabling. The daily cron task `cleanup_packages` applies the rules and frees the blobs no version references any more. Patterns are case-insensitive and must match the whole version, because Forgejo anchors them (`\A…\z`); wrap alternatives in parentheses, otherwise the anchors bind to one side of `|` only. [Forgejo package cleanup](https://forgejo.org/docs/latest/user/packages/)

| Type | Keep most recent | Remove older than | Remove matching | Effect |
|---|---|---|---|---|
| `container` (images and Helm charts, both OCI) | 5 | 14 days | `(.*-SNAPSHOT.*\|.*-RC\d+)` | snapshot and RC builds go, releases stay for `VERSION` deploys (rollback) |
| `maven` | 5 | 30 days | `.*-RC\d+` | only RCs go; never remove library releases, consumers would break |

The data volume has 10Gi (`persistence.size`): releases are kept without limit, so watch its use and grow it when needed.

### Backup and restore

CronJob `forgejo-backup` (`cicd/kubectl/forgejo-backup.yaml`, [Forgejo guide](https://forgejo.org/docs/latest/admin/setup/backup/)), nightly 02:00 UTC: scale Forgejo to 0, `pg_dump --clean --no-owner --no-privileges` (objects and data; owner and privileges come from the [role model](databases.md#role-model-postgresql), the restore runs as `forgejo_role_owner`), dump + data volume in **one** restic snapshot (repository `forgejo/restic`, host `forgejo`), start Forgejo (1-2 min without registry), then forget (14d/8w/6m) and prune. Tested by `tests/cicd/forgejo-backup-test.sh`.

- `app.ini` not in the backup (the chart rebuilds it; `SECRET_KEY` is in Vault, covered by `vault-backup`). `postgresql-backup` covers the database a second time
- The Application ignores `spec.replicas` of the Deployment (`ignoreDifferences` + `RespectIgnoreDifferences`), so Argo CD does not start it during the backup. The script starts it again also when a step fails or the job is stopped, and tries that for about a minute. If the pod is killed, Forgejo stays at 0 and `ForgejoStopped` fires after 15 minutes: `kubectl -n forgejo scale deployment forgejo --replicas=1`
- A missing repository fails the job before Forgejo stops. It is created once by hand (`restic init`), the backup never does it
- After a restore that did not finish the backup fails without touching Forgejo (`/data/.restore-incomplete`), until a restore succeeded
- Alerts, the nightly check and the copy in pCloud: [backups.md](backups.md)
- Secret `forgejo-backup`: `argocd/forgejo` holds the restic password and copies of the S3 keys and the database login ([vault.md](vault.md#secrets)). Keep the restic password in the password manager
- Run now: `kubectl -n forgejo create job forgejo-backup-now --from=cronjob/forgejo-backup`

Restore (replaces data volume and database; on a failing step Forgejo stays stopped on purpose, fix and re-run). It is also the way into an empty cluster and to another node (change `nodeSelector` in `cicd/helm/forgejo.yaml`, delete the claim `gitea-shared-storage`): Forgejo first starts with an empty volume, then the restore fills it. **Restore before 02:00 UTC**, otherwise the backup makes the empty volume the newest snapshot; then restore an older one.

Snapshots from before 2026-12 still hold owners (`forgejo_owner`) and default privileges of other roles; `restore.sh` leaves those lines out (filter to drop once they expired, 6 months).

1. Newest snapshot via the suspended CronJob, the log names it:

```bash
kubectl -n forgejo create job forgejo-restore-now --from=cronjob/forgejo-restore
```

   Older snapshot: `kubectl -n forgejo create job forgejo-restore-1 --from=cronjob/forgejo-restore --dry-run=client -o yaml | kubectl set env --local -f - SNAPSHOT=<id> -o yaml | kubectl apply -f -`. With `SNAPSHOT=none` the job only lists the snapshots in its log and fails, Forgejo keeps running
2. `kubectl -n forgejo logs -f job/<name>`, log in, check a package. If the search index looks wrong run the cron jobs under **Site administration > Monitoring > Cron**

## Valkey

`infra/helm/valkey.yaml`: Valkey (Redis-compatible, BSD) from the official chart of the Valkey project (OCI, pinned `1.0.0`, Valkey 9.1.3). Chosen over Redis 8 (RSALv2/SSPL/AGPLv3 licence), over the Bitnami chart (images only in the unmaintained `bitnamilegacy`) and over the Docker Hardened Images chart (needs a Docker login for the chart and the images).

- **Mode:** one pod (`Deployment`, strategy `Recreate`), no replicas, **no volume**: the data is a cache and is gone after a restart. For queues or sessions set `persistence.enabled` and `persistence.size` in the values (a PVC then needs a backup). `maxmemory 192mb` stays below the memory limit of 256Mi; with the default policy `noeviction` a full cache refuses writes
- **Address:** `valkey.valkey.svc.cluster.local:6379`, user `default`, password from Vault `argocd/data/valkey#password` (Secret `valkey-users` in `secrets/valkey.yaml`). Apps take the same Vault value into their own Secret
- **Metrics:** `redis_exporter` sidecar (port 9121) with a ServiceMonitor in the namespace `valkey`; the Prometheus of the monitoring domain selects ServiceMonitors of all namespaces. Metrics are `redis_*`; dashboard **Valkey** in folder Databases (`monitoring/kubectl/dashboard-valkey.yaml`)
- **Before the merge:** `Generate-Secrets.ps1 -Mount argocd` creates `argocd/data/valkey` ([vault.md](vault.md#secrets)). Without the key the Secret cannot render and the `secrets` app fails
- **Not set yet:** no NetworkPolicy (`networkPolicy.enabled` with `allowExternal: false` and `ingressNSMatchLabels` of the consuming namespace follows with the first consumer; it would also have to let Prometheus reach port 9121), no TLS
- **Check after the sync:** pod `valkey` with two containers ready, the new ServiceMonitor target `up` in the Status dashboard (Targets), `kubectl -n valkey exec deploy/valkey -c valkey -- sh -c 'valkey-cli -a "$VALKEY_PROBE_PASSWORD" ping'` answers `PONG`

## Developer Portal

Backstage as our own build (repository `developer-portal` of `RJST` in Forgejo), deployed by Forgejo Actions like the Spring apps, on every push to `master`: build image, push to Forgejo, `helm upgrade --install developer-portal` of chart `ghcr.io/backstage/charts/backstage` into namespace `developer-portal`. Replaces the Portal step by step (both run side by side). This repo holds only the frame:

| File | Content |
|---|---|
| `management/kubectl/developer-portal.yaml` | Gateway (8448), Service, VirtualService, NetBird resource. VirtualService targets `developer-portal:7007`; chart default is `<release>-backstage`, so the pipeline sets `fullnameOverride: developer-portal` |
| `secrets/namespaces.yaml`, `secrets/developer-portal.yaml` | namespace and environment (`POSTGRES_USER`, `POSTGRES_PASSWORD`, `AUTH_OIDC_CLIENT_SECRET`, `BACKEND_SECRET`, `FORGEJO_TOKEN`, `GITHUB_TOKEN`); chart reads it with `extraEnvVarsSecrets` |
| `cicd/kubectl/helm-deployer.yaml` | Role of `helm-deployer` in `developer-portal`, namespaced, no RBAC |

Before the first deploy:

- **Database:** `developer_portal` is declared in `databases/postgresql.yaml` (created by the CronJob `postgresql-apply`; underscores only), then `Generate-Secrets.ps1 -Mount argocd` creates `argocd/data/developer-portal` (`oidc.client_secret`, `backend.secret`), last block copies DB user and password. Backstage creates a database per plugin unless `backend.database.pluginDivisionMode` is `schema`: set it, else the login needs the right to create databases. The chart's PostgreSQL subchart stays off
- **Forgejo:** the bot `cicd` with a token of its own for the portal (reads the catalog, creates repositories and pull requests for the templates). Its team in `RJST` needs access to all repositories, write access to code and pull requests and the right to create repositories. The token `developer-portal` (scopes `repository` and `organization`, read and write) goes to Vault **before the merge**, without it the whole `secrets` app cannot render:

  ```bash
  read -rsp 'Forgejo token of developer-portal: ' token; echo; kv_set -mount=argocd developer-portal forgejo.token="$token"
  ```

- **GitHub:** a fine-grained token only for the repository `gitops` (Contents and Pull requests, read and write), with which the database templates open their pull requests. It also goes to Vault **before the merge**, and again when it expires (then restart the portal, it reads the token at the start):

  ```bash
  read -rsp 'GitHub token of developer-portal: ' token; echo; kv_set -mount=argocd developer-portal github.token="$token"
  ```

- **Keycloak:** client `developer-portal` with roles `admin` and `user`; a user without one is refused: assign in the UI (**Users > Role mapping**) before the first login. Secret `DEVELOPER_PORTAL_CLIENT_SECRET` (`vault kv get -field=oidc.client_secret argocd/developer-portal`) before the merge
- **NetBird:** nothing by hand (nameserver group)
- **Order:** Gateway and VirtualService exist after the merge; the app answers once the pipeline deployed the release
- **Rollback:** every build of `master` overwrites the image tag `1.0.0-SNAPSHOT`, so `helm rollback` starts the new image again. Revert the commit in `developer-portal` instead. The last image built by Jenkins is kept as `1.0.0-SNAPSHOT-24390a0`
