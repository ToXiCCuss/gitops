# Keycloak

Login for all apps. Runs **in the cluster** (namespace `keycloak`), reachable **only through NetBird**. Users and group membership live only in its database: a lost pod or namespace loses nothing, and `postgresql-backup` dumps it every 6 hours.

| Item | Detail |
|---|---|
| Deployment | Helm chart `codecentric/keycloakx` (`kubernetes/infra/helm/keycloak.yaml`): StatefulSet `keycloak`, two pods on different nodes. They form a cluster through the database (`jdbc-ping`, encrypted, ports 7800 and 57800 between the pods). Gateway, realm and Job are plain manifests in `infra/kubectl` |
| Access | `kube-gw-keycloak.yaml`: `https://auth.pcloud.rjst.de`, internal gateway listener 8454, Service `gw-auth` (the CoreDNS rewrite maps `<label>.pcloud.rjst.de` to `gw-<label>`, so the Service follows the host label, not the app name), `NetworkResource` in group `kubernetes-services`. The name exists only in the CoreDNS rewrite (NetBird peers reach it through the nameserver group for `pcloud.rjst.de`), not in public DNS. Policy `k8s-users` -> `kubernetes-services` decides who may open it ([netbird.md](netbird.md#internal-apps)) |
| Issuer | `https://auth.pcloud.rjst.de/realms/rjst`: in every token and in the config of every client, choose once, Keycloak serves one URL only |
| Database | PostgreSQL in the cluster (`postgresql-rw.postgresql.svc.cluster.local`, role `keycloak_owner`, declared in `databases/postgresql.yaml`) |
| Realm | `rjst` as code in `kube-keycloak-config.yaml`, applied by a PostSync Job |
| Secrets | `kubernetes/secrets/keycloak.yaml` from Vault `argocd/data/keycloak` ([vault.md](vault.md#secrets)) |
| Emergency logins | every app keeps a local one (Argo CD `admin`, Forgejo `localadmin`, Vault root token, Grafana admin) |

Chart details that are not obvious (all set in `infra/helm/keycloak.yaml`, chart 7.4.0):

- The chart defaults to `http.relativePath: /auth` and `proxy.mode: forwarded`; here it is `/` and `xforwarded` (the Istio gateway sets `X-Forwarded-*`, not `Forwarded`)
- The chart renders the readiness probe **only with `metrics.enabled: true`**; without it traffic would reach a pod that is not ready. The metrics are on the management port 9000, inside the cluster only
- The chart's `appVersion` (26.8.1 at 7.4.0) lags behind, and Keycloak does not support a downgrade of its database: image tag and digest are set in the values, never taken from the chart. A chart bump alone does not move the image; Renovate follows the image through a `customManager` (`renovate.json`, marker `# renovate: image` in the values)
- Services are `keycloak-http` (port 80, used by the gateway and the Job) and `keycloak-headless`. The image has no default command: `command` and `args: [start]` are set
- On a fresh cluster the Job `keycloak-config` (PostSync of `infra-kubectl`) may start before the chart's Application exists; it waits 180 s for Keycloak and is retried twice, so run `kubectl -n keycloak get job` and a second sync if it failed

**A lost node:** the other instance goes on, sessions are in the database. For about 50 s, until Kubernetes notices the loss, single logins may fail. Kubernetes does not replace the lost pod (StatefulSet), it comes back with its node.

**A change or an update** replaces both pods at once and by itself (`maxUnavailable: 2`), also a digest that Renovate merged: no login for 1 to 2 minutes. Not one after the other, because instances of two minor versions [must not run together](https://www.keycloak.org/server/update-compatibility).

- `keycloak-0` starts first, `keycloak-1` when it is ready
- A changed Secret alone restarts nothing: `kubectl -n keycloak rollout restart statefulset keycloak`
- If a new version does not start, `git revert` is not enough: Kubernetes waits for the broken pod ([known issue](https://github.com/kubernetes/kubernetes/issues/67250)). Delete it once after the revert: `kubectl -n keycloak delete pod keycloak-0`

**Dependency to keep in mind:** Keycloak needs the cluster, Argo CD, Vault (AVP renders its Secret), Istio and the NetBird router. If one of them is down there is no SSO login anywhere, only the emergency logins above. Keycloak itself does not need Vault at runtime: once the Secret exists the pod starts without it.

## Alerts

Group `keycloak` in `kubernetes/monitoring/kubectl/alert-rules.yaml` (to Discord, [kubernetes.md](kubernetes.md)):

- `KeycloakNotReady` (critical, 5 min): no ready pod, so no SSO login. Look at `kubectl -n keycloak get pods` and the logs of `keycloak-0`; a database that is not reachable ([databases.md](databases.md)) is the usual cause
- `KeycloakClusterSplit` (warning, 10 min): both pods are ready, but do not see each other (ports 7800 and 57800 between the nodes). Look for `ISPN000094` in both logs; `kubectl -n keycloak rollout restart statefulset keycloak` lets them start together again
- `KeycloakRealmImportFailed` (warning, 10 min): the Job `keycloak-config` did not finish; `kubectl -n keycloak logs job/keycloak-config`. It stays until the next sync of `infra-kubectl` replaces the Job
- `KeycloakNearMemoryLimit` (warning, 15 min above 90 %): raise the limit in `infra/helm/keycloak.yaml`. An OOM kill has its own rule (`ContainerOOMKilled`)
- The generic `PodNotReady` skips the namespace `keycloak` (it would repeat `KeycloakNotReady` after 15 minutes), `ArgoAppUnhealthy` and `WorkloadIncomplete` still apply

## Metrics

Dashboard **Keycloak** (folder Infrastructure): instances, logins and failures per app, requests, database connections. The logins are counted since `KC_EVENT_METRICS_USER_ENABLED` is set, without names of users; after a restart the first login per app is missing. The ServiceMonitor of the chart scrapes the management port 9000 (job `keycloak-http`, every 30 s). JVM and CPU are in the dashboard **Spring Boot Overview** (namespace `keycloak`), memory and CPU against the limits in **Resources**. The Database row stays empty there: Keycloak uses Agroal (`agroal_*`), not HikariCP.

## Setup (fresh install)

1. Database `keycloak` in `databases/postgresql.yaml` (declared already); the CronJob `postgresql-apply` creates it after the merge, the password of `keycloak_owner` goes to Vault `databases/postgresql/keycloak_owner`
2. Vault secret `argocd/data/keycloak`: `scripts/vault/Generate-Secrets.ps1 -Mount argocd` creates `bootstrap_admin_password` and `rustfs.client_secret`; type the rest: `database.username=keycloak_owner`, `database.password` (copy from `databases/postgresql/keycloak_owner`, like for Forgejo in [vault.md](vault.md#secrets)) and `config.username`, `config.password` (a user of realm `master` with role `admin` for the Job, created in step 5, so the first import runs with the bootstrap admin: put `admin` and the bootstrap password there first)
3. NetBird: nothing by hand for the name, the nameserver group for `pcloud.rjst.de` is enough ([netbird.md](netbird.md#configuration-for-kubernetes))
4. Merge. After the sync: pod `keycloak` ready, Job `keycloak-config` succeeded (`kubectl -n keycloak logs job/keycloak-config`)
5. Log in as `admin` at `https://auth.pcloud.rjst.de/admin/`, create a personal admin and a user for the Job in realm `master` (role `admin`), put the Job user into `argocd/data/keycloak#config.*`, delete `admin` (bootstrap variables are only read while `master` has no user)

## Realm as code

`kubernetes/infra/kubectl/kube-keycloak-config.yaml` holds realm `rjst`, client roles and one client per app inside the ConfigMap `keycloak-config-realms` (key `rjst.yaml`; edit it like the old file). The Job `keycloak-config` next to it is a PostSync hook of `infra-kubectl`: after every sync it applies the file through the admin API with [keycloak-config-cli](https://github.com/adorsys/keycloak-config-cli) and is replaced at the next one. The import is idempotent, only what the job created itself is removed when it disappears from the file.

- Check: `kubectl -n keycloak logs job/keycloak-config`. A failed import marks the sync of `infra-kubectl` as failed, nothing is rolled back
- Image is built for Keycloak 26.5.5, the server is newer (26.8.x): if an import fails, look there first
- **Not in the file:** users, passwords, group membership (created in the UI, live in the database)
- Permissions per app via client roles (Grafana: `admin`, `editor`, `viewer`); assign under **Users > Role mapping > Client roles**, or via a group (roles inherited). A user without an app's role is refused by that app only
- **Session lifetime:** a new login every morning. SSO and offline sessions (`offline_access`, Argo CD) end 16 h after the login at the latest, also when used; "Remember me" keeps the login across a browser restart within that time. Apps with their own session can stay signed in until that session ends
- A role change is effective at the next login. A mapper puts the roles into the token as claim `roles`; the app maps them (Grafana: `role_attribute_path` in `kubernetes/monitoring/helm/prometheus.yaml`). Apps create their user at first login
- Client secrets: the Secret `keycloak-config` (`kubernetes/secrets/keycloak.yaml`) takes each one **from the app's own Vault secret** (explicit AVP path), so there is nothing to copy. The file refers to `$(env:GRAFANA_CLIENT_SECRET)`; the variable is required: without it the import stops. Only `rustfs` and `rt-games-admin-frontend` (one client for its dev and prod instance) keep theirs in `argocd/data/keycloak`

| App | Secret source in Vault | Variable in the Secret `keycloak-config` |
|---|---|---|
| Grafana | `argocd/data/prometheus#oidc.client_secret` | `GRAFANA_CLIENT_SECRET` |
| Argo CD | `argocd/data/argocd#oidc.client_secret` | `ARGOCD_CLIENT_SECRET` |
| Vault | `argocd/data/vault#oidc.client_secret` | `VAULT_CLIENT_SECRET` |
| Forgejo | `argocd/data/forgejo#oidc.client_secret` | `FORGEJO_CLIENT_SECRET` |
| Developer Portal | `argocd/data/developer-portal#oidc.client_secret` | `DEVELOPER_PORTAL_CLIENT_SECRET` |
| Developer Portal catalog sync | `argocd/data/developer-portal#keycloak_sync.client_secret` | `DEVELOPER_PORTAL_CATALOG_CLIENT_SECRET` |
| RustFS | `argocd/data/keycloak#rustfs.client_secret` (also read by `storage/rustfs-oidc`) | `RUSTFS_CLIENT_SECRET` |
| RT Games admin | `argocd/data/keycloak#rt_games_admin_frontend.client_secret` (copied to `dev` and `prod/data/rt-games-admin-frontend`) | `RT_GAMES_ADMIN_FRONTEND_CLIENT_SECRET` |

New app: add a client block with roles and mapper to the realm file, a line in the Secret `keycloak-config` with the path of the app's client secret, then merge. All keys must exist in Vault before the merge: a missing key drops the whole Secret.

## Teams for the Developer Portal

The catalog of the Developer Portal reads the teams once an hour: every group below `/teams` is a team, its members are the members of the team
in the portal, and a member owns what the team owns (`spec.owner: group:default/<team>`). The group name becomes the team name (lowercase, `a-z0-9-`, e.g. `/teams/platform`).

- Create the group in the UI (**Groups**, a group `teams` and the teams below it) and add the people; groups and membership are not in the realm file
- The portal reads with the client `developer-portal-catalog` (service account, roles `query-groups`, `query-users`, `view-users` of `realm-management`); it cannot change anything; it also needs the default client scope `kc-admin-api`, without it the admin API answers 401 since Keycloak 26.8.2. Like every client it has no full scope: the three roles are also its scope mappings (`clientScopeMappings` in the realm file), without them the token lacks them and the admin API answers 403
- Its secret: `scripts/vault/Generate-Secrets.ps1` creates `argocd/developer-portal#keycloak_sync.client_secret` (line in `scripts/vault/generated-secrets.txt`); the Job `keycloak-config` reads it from there. Run it **before** the merge: a missing key drops the whole Secret `developer-portal`
- A team shows up in the portal within the hour after the group exists; a new person is a member after the next run and after the next login

## Argo CD login

Argo CD is not rendered by AVP: `oidc.config` in `kubernetes/argocd-values.yaml` refers to Secret `argocd-oidc` (`kubernetes/secrets/argocd-oidc.yaml`). Roles: `admin` = `role:admin`, `viewer` = `role:readonly`; a user without a role sees nothing. Browser only (confidential client: `argocd login --sso` does not work, use local `admin` for the CLI).

1. Merge; the Job `keycloak-config` reads the client secret from `argocd/data/argocd#oidc.client_secret` itself, nothing to copy
2. Hard refresh the Argo CD app `secrets` (a plain refresh does not pick up the new Vault value)
3. Apply `kubernetes/argocd-values.yaml` with the `helm upgrade` ([kubernetes.md](kubernetes.md#1-bootstrap-argo-cd))
4. Keycloak UI: give your user client role `admin` of client `argocd`, log in with **Log in via Keycloak**

Pods fetch token and user info from `https://auth.pcloud.rjst.de` (CoreDNS rewrite to the internal gateway, no NetBird hop). Test: `kubectl -n prometheus exec deploy/grafana -c grafana -- wget -qO- https://auth.pcloud.rjst.de/realms/rjst/.well-known/openid-configuration`.
