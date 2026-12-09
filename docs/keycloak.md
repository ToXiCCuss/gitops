# Keycloak

Login for all apps. Runs **in the cluster** (namespace `keycloak`), reachable **only through NetBird**. The database stays on the Docker host on purpose: users and group membership live only there, so a rebuilt cluster or a pruned namespace loses no data, and `restic-backup` keeps dumping it.

| Item | Detail |
|---|---|
| Deployment | Helm chart `codecentric/keycloakx` (`kubernetes/infra/helm/keycloak.yaml`): StatefulSet `keycloak`, one pod, `KC_CACHE=local`: never two instances against one database. Gateway, realm and Job are plain manifests in `infra/kubectl` |
| Access | `kube-gw-keycloak.yaml`: `https://auth.k8sdev.rjst.de`, internal gateway listener 8454, Service `gw-auth` (the CoreDNS rewrite maps `<label>.k8sdev.rjst.de` to `gw-<label>`, so the Service follows the host label, not the app name), `NetworkResource` in group `kubernetes-services`. The name exists only in the NetBird zone `k8sdev.rjst.de` and in the CoreDNS rewrite, not in public DNS. Policy `k8s-users` -> `kubernetes-services` decides who may open it ([netbird.md](netbird.md#internal-apps)) |
| Issuer | `https://auth.k8sdev.rjst.de/realms/rjst`: in every token and in the config of every client, choose once, Keycloak serves one URL only |
| Database | PostgreSQL on `docker01` (`docker01.server.lan:5432`, role `keycloak_owner`, declared in `databases/postgresql.yaml`) |
| Realm | `rjst` as code in `kube-keycloak-config.yaml`, applied by a PostSync Job |
| Secrets | `kubernetes/secrets/keycloak.yaml` from Vault `argocd/data/keycloak` ([vault.md](vault.md#secrets)) |
| Emergency logins | every app keeps a local one (Argo CD `admin`, Jenkins admin, Harbor `admin`, Vault root token, Grafana admin) |

Chart details that are not obvious (all set in `infra/helm/keycloak.yaml`, chart 7.4.0):

- The chart defaults to `http.relativePath: /auth`, `proxy.mode: forwarded` and clustering (`cache.stack: default`); here it is `/`, `xforwarded` (the Istio gateway sets `X-Forwarded-*`, not `Forwarded`) and `custom` with `KC_CACHE=local`
- The chart renders the readiness probe **only with `metrics.enabled: true`**; without it traffic would reach a pod that is not ready. The metrics are on the management port 9000, inside the cluster only
- The chart's `appVersion` (26.8.1 at 7.4.0) lags behind, and Keycloak does not support a downgrade of its database: image tag and digest are set in the values, never taken from the chart. A chart bump alone does not move the image; Renovate follows the image through a `customManager` (`renovate.json`, marker `# renovate: image` in the values)
- Services are `keycloak-http` (port 80, used by the gateway and the Job) and `keycloak-headless`. The image has no default command: `command` and `args: [start]` are set
- On a fresh cluster the Job `keycloak-config` (PostSync of `infra-kubectl`) may start before the chart's Application exists; it waits 180 s for Keycloak and is retried twice, so run `kubectl -n keycloak get job` and a second sync if it failed

**Dependency to keep in mind:** Keycloak now needs the cluster, Argo CD, Vault (AVP renders its Secret), Istio and the NetBird router. If one of them is down there is no SSO login anywhere, only the emergency logins above. Keycloak itself does not need Vault at runtime: once the Secret exists the pod starts without it.

## Alerts

Group `keycloak` in `kubernetes/monitoring/kubectl/alert-rules.yaml` (to Discord, [kubernetes.md](kubernetes.md)):

- `KeycloakNotReady` (critical, 5 min): no ready pod, so no SSO login. Look at `kubectl -n keycloak get pods` and the logs of `keycloak-0`; a database on `docker01` that is not reachable ([databases.md](databases.md), alert `PostgresDown`) is the usual cause
- `KeycloakRealmImportFailed` (warning, 10 min): the Job `keycloak-config` did not finish; `kubectl -n keycloak logs job/keycloak-config`. It stays until the next sync of `infra-kubectl` replaces the Job
- `KeycloakNearMemoryLimit` (warning, 15 min above 90 %): raise the limit in `infra/helm/keycloak.yaml`. An OOM kill has its own rule (`ContainerOOMKilled`)
- The generic `PodNotReady` skips the namespace `keycloak` (it would repeat `KeycloakNotReady` after 15 minutes), `ArgoAppUnhealthy` and `WorkloadIncomplete` still apply

## Dashboard

Dashboard **Keycloak** in the Grafana folder Infrastructure (`kubernetes/monitoring/kubectl/dashboard-keycloak.yaml`). Metrics: the ServiceMonitor of the chart scrapes the management port 9000 (job `keycloak-http`, every 30 s), the pod values come from kube-state-metrics and cAdvisor.

- **Overview:** status, ready pods, uptime, restarts, requests per second, share of 5xx answers, wrong passwords in the last hour, firing Keycloak alerts
- **Logins and requests:** password checks per minute (valid / invalid), requests by result and by endpoint, response time, open connections
- **JVM and database:** heap against its maximum, garbage collection, threads, the connection pool to PostgreSQL on `docker01` (a non-zero "waiting for one" means the pool is too small or the database is slow)
- **Pod resources:** memory against the limit, CPU against request and limit
- The login rate is the password check counter (`keycloak_credentials_password_hashing_validations_total`): a login that reuses an SSO session or a token refresh checks no password and is not counted. Per-client login counts would need `event-metrics-user-enabled` in Keycloak (not on: it needs a restart, so decide before switching it on)
- Keycloak exports no latency histogram here, so the response time panel shows the average and the slowest recent request

## Setup (fresh install)

1. Database `keycloak` in `databases/postgresql.yaml` (declared already); the timer `postgresql-apply` creates it after the merge, the password of `keycloak_owner` goes to Vault `databases/postgresql/keycloak_owner`
2. Vault secret `argocd/data/keycloak`: `scripts/vault/Generate-Secrets.ps1 -Mount argocd` creates `bootstrap_admin_password`, `rustfs.client_secret` and `arcane.client_secret`; type the rest: `database.username=keycloak_owner`, `database.password` (copy from `databases/postgresql/keycloak_owner`, like for Forgejo in [vault.md](vault.md#secrets)) and `config.username`, `config.password` (a user of realm `master` with role `admin` for the Job, created in step 5, so the first import runs with the bootstrap admin: put `admin` and the bootstrap password there first)
3. NetBird dashboard: CNAME `auth` in the zone `k8sdev.rjst.de` -> `gw-auth.istio-internal.k8sdev.rjst.de` ([netbird.md](netbird.md#configuration-for-kubernetes))
4. Merge. After the sync: pod `keycloak` ready, Job `keycloak-config` succeeded (`kubectl -n keycloak logs job/keycloak-config`)
5. Log in as `admin` at `https://auth.k8sdev.rjst.de/admin/`, create a personal admin and a user for the Job in realm `master` (role `admin`), put the Job user into `argocd/data/keycloak#config.*`, delete `admin` (bootstrap variables are only read while `master` has no user)

## Move from Docker to Kubernetes (cutover)

Keycloak used to run on `docker01` as `https://auth.proxy.rjst.de`. The database and the realm stay, the issuer changes, so **every client has to switch in one go** and all sessions end. Apps keep their emergency logins meanwhile. Order:

1. Nothing to do for the containers on `docker01` ([below](#containers-on-docker01)); after the CNAME exists, run the test there once
2. Vault `argocd/data/keycloak`: copy the existing values (`vault kv get docker/keycloak-config`, `vault kv get docker/keycloak`): `bootstrap_admin_password` stays unused after the first start; `rustfs.client_secret` = `RUSTFS_CLIENT_SECRET`, `arcane.client_secret` = `ARCANE_CLIENT_SECRET`, `config.username/password` = `KEYCLOAK_USER/PASSWORD`, `database.*` = `KC_DB_*`. **Copy before running `Generate-Secrets.ps1`** (it creates a missing key with a new random value, which would no longer match `docker/rustfs` and `docker/arcane`)
3. NetBird dashboard: the CNAME (Setup step 3)
4. On `docker01`: stop the old instance **before** the merge, a second instance against the same database with a local cache serves stale data: `sudo docker stop keycloak` (and `sudo docker update --restart=no keycloak`, so a reboot does not start it again)
5. Merge. Argo CD starts Keycloak, applies the realm and syncs the new issuer into Jenkins, Harbor, Grafana, Forgejo and Vault (OIDC config)
6. Apply `kubernetes/argocd-values.yaml` with the `helm upgrade` ([kubernetes.md](kubernetes.md#1-bootstrap-argo-cd)); Argo CD is not synced by Argo
7. `docker01`: `git pull`, `sudo scripts/docker/deploy.sh arcane`, `sudo scripts/docker/deploy.sh rustfs`
8. The Developer Portal gets its issuer from the pipeline of its own repository (`kubernetes-values`): switch it there
9. Test a login per app. Harbor needs a fix by hand: it links an OIDC login to its user through `oidc_user.subiss` (Keycloak user ID + issuer). With the new issuer Harbor sees a new user and fails with `user <name> or email <mail> already exists`. Rewrite the issuer in that table on `docker01` (back it up first: `sudo -u postgres pg_dump -d harbor -t oidc_user > /root/oidc_user-backup.sql`; `BEGIN; UPDATE oidc_user SET subiss = replace(subiss, 'https://auth.proxy.rjst.de/realms/rjst', 'https://auth.k8sdev.rjst.de/realms/rjst') WHERE subiss LIKE '%https://auth.proxy.rjst.de/realms/rjst'; COMMIT;` with `sudo -u postgres psql -d harbor`, it must report `UPDATE <number of OIDC users>`). Users, project memberships and admin rights stay. If the login still goes to the old URL after the sync, set the endpoint in the Harbor UI (**Administration > Configuration > Authentication**)
10. Clean up on `docker01`: `sudo docker rm keycloak keycloak-config`, remove the old image, delete the Vault secrets `docker/keycloak` and `docker/keycloak-config` once all works; delete the reverse proxy service `auth.proxy.rjst.de` in the NetBird dashboard

Rollback: `git revert` the merge (Argo CD removes the pod and the Job, and the clients get the old issuer back), `sudo docker start keycloak` on `docker01` (the container is only stopped until step 10), re-apply `argocd-values.yaml`, `git pull` and deploy `arcane` and `rustfs` again. The deploy timer starts the project again only if `keycloak` is back in `ALL_PROJECTS`, which the revert does.

## Containers on docker01

Arcane and RustFS (console login) call Keycloak's token, userinfo and JWKS endpoints from a container. Before the move that went over the shared Docker network (`http://keycloak:8080`); now they use `https://auth.k8sdev.rjst.de`. No special network setup is needed, as long as the container uses the Docker default DNS:

- The Docker DNS forwards to the NetBird resolver of the host (`100.67.0.1`), which knows the zone `k8sdev.rjst.de`; the connection is routed through the host's NetBird interface (docker01 is in `k8s-users`). Tested 2026-12-09 from a container in the network `shared` against `vault.k8sdev.rjst.de`: resolved, valid certificate, HTTP 200
- Public resolvers do not know the zone: a `dns:` override with `1.1.1.1` (RustFS had one for `auth.proxy.rjst.de`, removed) breaks it. Do not set `dns:` on a container that talks to Keycloak
- `network_mode: host` is not needed
- Not tested yet: the name `auth.k8sdev.rjst.de` itself (it exists after the merge and the CNAME). Test from the `shared` network: `docker run --rm --network shared curlimages/curl -s https://auth.k8sdev.rjst.de/realms/rjst/.well-known/openid-configuration`

## Realm as code

`kubernetes/infra/kubectl/kube-keycloak-config.yaml` holds realm `rjst`, client roles and one client per app inside the ConfigMap `keycloak-config-realms` (key `rjst.yaml`; edit it like the old file). The Job `keycloak-config` next to it is a PostSync hook of `infra-kubectl`: after every sync it applies the file through the admin API with [keycloak-config-cli](https://github.com/adorsys/keycloak-config-cli) and is replaced at the next one. The import is idempotent, only what the job created itself is removed when it disappears from the file.

- Check: `kubectl -n keycloak logs job/keycloak-config`. A failed import marks the sync of `infra-kubectl` as failed, nothing is rolled back
- Image is built for Keycloak 26.5.5, the server is newer (26.8.x): if an import fails, look there first
- **Not in the file:** users, passwords, group membership (created in the UI, live in the database)
- Permissions per app via client roles (Grafana: `admin`, `editor`, `viewer`); assign under **Users > Role mapping > Client roles**, or via a group (roles inherited). A user without an app's role is refused by that app only
- A role change is effective at the next login. A mapper puts the roles into the token as claim `roles`; the app maps them (Grafana: `role_attribute_path` in `kubernetes/monitoring/helm/prometheus.yaml`). Apps create their user at first login
- Client secrets: the Secret `keycloak-config` (`kubernetes/secrets/keycloak.yaml`) takes each one **from the app's own Vault secret** (explicit AVP path), so there is nothing to copy. The file refers to `$(env:GRAFANA_CLIENT_SECRET)`; the variable is required: without it the import stops. Only `rustfs` and `arcane` run outside the cluster and keep theirs in `argocd/data/keycloak`

| App | Secret source in Vault | Variable in the Secret `keycloak-config` |
|---|---|---|
| Grafana | `argocd/data/prometheus#oidc.client_secret` | `GRAFANA_CLIENT_SECRET` |
| Harbor | `argocd/data/harbor#oidc.client_secret` | `HARBOR_CLIENT_SECRET` |
| Jenkins | `argocd/data/jenkins#oidc.client_secret` | `JENKINS_CLIENT_SECRET` |
| Argo CD | `argocd/data/argocd#oidc.client_secret` | `ARGOCD_CLIENT_SECRET` |
| Vault | `argocd/data/vault#oidc.client_secret` | `VAULT_CLIENT_SECRET` |
| Forgejo | `argocd/data/forgejo#oidc.client_secret` | `FORGEJO_CLIENT_SECRET` |
| Developer Portal | `argocd/data/developer-portal#oidc.client_secret` | `DEVELOPER_PORTAL_CLIENT_SECRET` |
| Developer Portal catalog sync | `argocd/data/developer-portal#keycloak_sync.client_secret` | `DEVELOPER_PORTAL_CATALOG_CLIENT_SECRET` |
| Arcane | `argocd/data/keycloak#arcane.client_secret` (`docker/arcane` takes it over) | `ARCANE_CLIENT_SECRET` |
| RustFS | `argocd/data/keycloak#rustfs.client_secret` (`docker/rustfs` takes it over) | `RUSTFS_CLIENT_SECRET` |

New app: add a client block with roles and mapper to the realm file, a line in the Secret `keycloak-config` with the path of the app's client secret, then merge. All keys must exist in Vault before the merge: a missing key drops the whole Secret.

## Teams for the Developer Portal

The catalog of the Developer Portal reads the teams once an hour: every group below `/teams` is a team, its members are the members of the team
in the portal, and a member owns what the team owns (`spec.owner: group:default/<team>`). The group name becomes the team name (lowercase, `a-z0-9-`, e.g. `/teams/platform`).

- Create the group in the UI (**Groups**, a group `teams` and the teams below it) and add the people; groups and membership are not in the realm file
- The portal reads with the client `developer-portal-catalog` (service account, roles `query-groups`, `query-users`, `view-users` of `realm-management`); it cannot change anything; it also needs the default client scope `kc-admin-api`, without it the admin API answers 401 since Keycloak 26.8.2
- Its secret: `scripts/vault/Generate-Secrets.ps1` creates `argocd/developer-portal#keycloak_sync.client_secret` (line in `scripts/vault/generated-secrets.txt`); the Job `keycloak-config` reads it from there. Run it **before** the merge: a missing key drops the whole Secret `developer-portal`
- A team shows up in the portal within the hour after the group exists; a new person is a member after the next run and after the next login

## Argo CD login

Argo CD is not rendered by AVP: `oidc.config` in `kubernetes/argocd-values.yaml` refers to Secret `argocd-oidc` (`kubernetes/secrets/argocd-oidc.yaml`). Roles: `admin` = `role:admin`, `viewer` = `role:readonly`; a user without a role sees nothing. Browser only (confidential client: `argocd login --sso` does not work, use local `admin` for the CLI).

1. Merge; the Job `keycloak-config` reads the client secret from `argocd/data/argocd#oidc.client_secret` itself, nothing to copy
2. Hard refresh the Argo CD app `secrets` (a plain refresh does not pick up the new Vault value)
3. Apply `kubernetes/argocd-values.yaml` with the `helm upgrade` ([kubernetes.md](kubernetes.md#1-bootstrap-argo-cd))
4. Keycloak UI: give your user client role `admin` of client `argocd`, log in with **Log in via Keycloak**

Pods fetch token and user info from `https://auth.k8sdev.rjst.de` (CoreDNS rewrite to the internal gateway, no NetBird hop). Test: `kubectl -n prometheus exec deploy/grafana -c grafana -- wget -qO- https://auth.k8sdev.rjst.de/realms/rjst/.well-known/openid-configuration`.
