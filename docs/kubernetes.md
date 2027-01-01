# Kubernetes

Argo CD app-of-apps on k3s (three nodes, `nodecw01` to `nodecw03`). **A merge to `master` is a live deployment** (`automated`, `prune`, `selfHeal`, `targetRevision: master`). Never `kubectl apply/edit/patch/delete` against the cluster; fix drift in Git.

## Structure

Each top-level app is an independently deployable domain (`kubernetes/kube-app-<name>.yaml`); inside, manifests are split by how they are deployed:

```
kubernetes/<domain>/
  apps.yaml     the two child Applications (the root app only reads this file)
  helm/         Applications wrapping Helm charts - sync wave 0
  kubectl/      raw manifests (custom resources, gateways, RBAC) - sync wave 1
```

```mermaid
flowchart TD
  git[("Git: master")] --> argocd["Argo CD"]
  argocd --> vaultapp["kube-vault.yaml (standalone)"]
  argocd --> secretsapp["kube-app-secrets.yaml (AVP, all Secrets from Vault)"]
  argocd --> domains["kube-app-domain.yaml (infra, monitoring, cicd, management, spring)"]
  domains --> apps["domain/apps.yaml"]
  apps --> helm["domain-helm (wave 0): charts"]
  apps --> kubectl["domain-kubectl (wave 1): manifests"]
  helm -->|"healthy first"| kubectl
```

| Domain | Content |
|---|---|
| (top level) | `kube-vault.yaml` (Vault), `kube-app-secrets.yaml` (every raw Secret that AVP fills from Vault), `argocd-values.yaml` (Argo CD itself, helm by hand) |
| `infra` | cert-manager, ClusterIssuer, Hetzner webhook, Istio internal gateway + security policies + telemetry, NetBird operator/router/access/API proxy, CoreDNS custom, Vault Config Operator, vault-unsealer |
| `monitoring` | Prometheus/Grafana, Alloy, Loki, Tempo, alert rules, dashboards |
| `cicd` | Forgejo (+ backup), KEDA and the runners of Forgejo Actions (`forgejo-runner`), Renovate for the repositories in Forgejo, `helm-deployer` role, namespace `testcontainers` (kubedock) |
| `management` | frame of the Developer Portal |
| `spring` | namespaces `dev`, `prod`, `helm-deployer` role (Spring apps themselves are deployed by Forgejo Actions) |

Rules:

- `<domain>-kubectl` waits for `<domain>-helm` (operators and CRDs exist before the custom resources). Both are plain directory sources without AVP; `<path:...>` values in a Helm app are resolved by each child Application's AVP Helm plugin
- A Helm app must not depend on anything in the same domain's `kubectl/` (it runs first); a domain without Helm apps (`spring`) has no `helm/`
- Sync waves (annotation `argocd.argoproj.io/sync-wave`) order resources within `helm/` and within `kubectl/`, not across domains: `infra` must be healthy before the others (ClusterIssuer, cert-manager)
- Istio and Argo CD's own installation stay outside GitOps on purpose (too much blast radius)
- Secrets: **every** Secret filled from Vault lives in `secrets/`, the only place running the AVP plugin. Never put the plugin on a `helm/` app (it would write resolved passwords in plain text into the Application objects) or on an app whose files have no `<path` / `avp.kubernetes.io` marker (fails with "could not find cmp-server plugin")
- **No `$` in `HELM_VALUES`:** Argo CD replaces `$NAME`/`${NAME}` in plugin env values, and an unknown name becomes an empty string

### Access with kubectl

`kubectl` reaches the cluster through NetBird ([netbird.md](netbird.md#kubectl-through-netbird)). Without the API proxy: an SSH tunnel through NetBird, `ssh -N -L 16443:127.0.0.1:6443 root@nodecw01.rjst.internal`, then `kubectl --kubeconfig ~/.kube/nodecw.yaml`. Without NetBird: the console in the panel of the hoster and `k3s kubectl` there. On a new node SSH is public until it has joined NetBird.

## A node is lost for longer

Most pods move to another node by themselves after about 2 minutes ([what happens to each app](concepts/k3s-three-nodes.md#what-happens-when-a-node-is-lost)). Pods of a StatefulSet do not. One of them can run elsewhere and is needed, the controller of Argo CD (Keycloak has a second instance):

1. **Make sure in the panel of the hoster that the node is off.** `NotReady` is not enough: a node that is only cut off still runs its pods, and they would run twice
2. Remove the pods that were on this node. If `nodecw02` is lost, `kubectl` does not work through NetBird: run it as `k3s kubectl` on another node, by SSH or in the console of the hoster

```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=<node>
kubectl -n argocd delete pod argocd-application-controller-0 --force
```

Never do this with PostgreSQL, Vault, RustFS, Forgejo, Loki, Tempo or Prometheus: their data is on the disk of the lost node, they wait for it. The NetBird server can be restored from its backup on another node ([netbird.md](netbird.md#move-to-another-node)).

When the node is back, everything on it starts by itself. Check that all Applications are `Healthy`, PostgreSQL has three instances and the public records have three addresses.

## Public ingress gateway

The public `istio-ingressgateway` (installed by hand, see [Istio installation](#istio-installation)) is the only way into the cluster from the Internet, except for the UDP ports of NetBird (STUN) and [Valheim](valheim.md). Everything else stays on the internal gateway. The former public status page (Gatus at `status.rjst.de`) is gone.

- **Public apps** set `istio.public: true` in their values (`kubernetes-values`, chart `spring-boot`) and are served at `<name>-<stage>.cloud.rjst.de` (stage = namespace, e.g. `shop-prod.cloud.rjst.de`; a public host in `urls` replaces this automatic host, it must be one of the hosts of the Gateway below). The chart creates only a VirtualService bound to `istio-system/public`; the Gateway `public` and its certificate (`*.cloud.rjst.de`, `vpn.rjst.de`, secret `public-tls`) live in `infra/kubectl/kube-istio-public.yaml`. A new public app needs no change in this repository, no DNS record and no `internalPort`. A wildcard covers one label: `shop-prod.cloud.rjst.de`, not `shop.prod.cloud.rjst.de`
- `AuthorizationPolicy` `ingress-policy-public` (`infra/kubectl/kube-istio-security.yaml`) allows only `rt-games.de`, `www.rt-games.de`, `*.cloud.rjst.de` and `vpn.rjst.de` and denies every other host: a public host outside these needs an entry there (and, without `istio.public`, its own Gateway and Certificate from the chart, the previous behavior)
- Only `rt-games-frontend` in prod still has its own Gateway and Certificate. When no app uses its own Certificate any more, drop the Role for `certificates` in `istio-system` from `cicd/kubectl/helm-deployer.yaml`
- Ports 80/443 are open on every node: the gateway's `hostPort` is a DNAT by the CNI portmap, which UFW does not filter ([ansible.md](ansible.md#firewall-of-the-hoster)). Check from outside with `curl -I https://<host>`
- DNS records are created by hand at Hetzner, TTL 60, the [DNS failover](dns-failover.md) then keeps only the addresses of healthy nodes in them: `*.cloud.rjst.de`, `rt-games.de` and `www.rt-games.de` with one A record per node, `vpn.rjst.de` only with the node of the NetBird server, `valheim.rjst.de` only with the node of the game server. `rjst.de` and `www.rjst.de` have none on purpose. After an IP change update them, see [ansible.md](ansible.md#network-between-the-nodes)

## Network policies

A pod only accepts connections that its namespace lists. A new caller needs a rule in the namespace it calls, without one the connection is refused.

| Namespace | File | Limits |
|---|---|---|
| `argocd`, `vault`, `keycloak`, `netbird-server` | `infra/kubectl/kube-network-policies.yaml` | incoming |
| `prometheus`, `loki`, `tempo`, `alloy` | `monitoring/kubectl/network-policies.yaml` | incoming |
| `forgejo` | `cicd/kubectl/forgejo-network-policy.yaml` | incoming |
| `developer-portal` | `management/kubectl/developer-portal-network-policy.yaml` | incoming |
| `postgresql` | `databases/kubectl/kube-postgresql-network-policy.yaml` | incoming |
| `postgresql-dev` | `databases/kubectl/kube-postgresql-dev-network-policy.yaml` | incoming |
| `storage` | `storage/kubectl/kube-network-policy.yaml` | incoming |
| `dev`, `prod` | `spring/kubectl/network-policies.yaml` | both: PostgreSQL, Vault, Tempo, Keycloak, the public gateway and port 443 of the Internet |
| `forgejo-runner`, `testcontainers` | `cicd/kubectl/forgejo-runner-network-policy.yaml` | outgoing |
| `valheim` | `games/kubectl/kube-valheim-network-policy.yaml` | both |

- **Without a policy:** the operators (`cert-manager`, `cnpg-system`, `keda`, `netbird`, `vault-config-operator`), the gateways, `kube-system`, `renovate` and `dns-failover`
- Policies add up: the ones of the Argo CD chart stay off (`argocd-values.yaml`), its policy for `argocd-server` allows every pod
- The API server calls webhooks from the nodes, so their ports are open for every source
- A new public address of a node: change it in `dev`, `prod`, the runners and Valheim too
- Tests: `tests/network/platform-policies-test.sh` and `tests/network/policies-test.sh`, in a local cluster

## Pod security

Most namespaces enforce the Pod Security level `baseline` (label `pod-security.kubernetes.io/enforce`): the API server refuses pods that are privileged, use the host network, a `hostPort` or a `hostPath`, or add capabilities. The label is in `secrets/namespaces.yaml`, or under `managedNamespaceMetadata` of the Application that creates the namespace.

`cert-manager`, `cnpg-system`, `dns-failover`, `keda`, `loki`, `prometheus` and `renovate` enforce the stricter level `restricted`: a pod there also has to run as non-root, drop all capabilities, forbid privilege escalation and set a seccomp profile. If a chart update brings a pod without these settings, set them in the values of the chart, or go back to `baseline`.

| Without the label | Reason |
|---|---|
| `dev`, `prod` | the init container of the Istio sidecar needs `NET_ADMIN` and `NET_RAW` (no Istio CNI plugin) |
| `istio-system`, `netbird-server`, `valheim` | `hostPort` |
| `netbird` | the router pods are privileged |
| `forgejo-runner` | rootless BuildKit runs without seccomp and AppArmor |
| `kube-system` | system services, the volumes of local-path are created with a `hostPath` |
| `argocd`, `default` | not declared in this repo |

- The level only applies to new pods. A refused pod does not appear at all, the reason is in the events: `kubectl -n <namespace> get events --field-selector reason=FailedCreate`
- Test a namespace before it gets the label, this changes nothing: `kubectl label --dry-run=server --overwrite ns <namespace> pod-security.kubernetes.io/enforce=<level>`. It only sees existing pods, check CronJobs and Helm hooks in their manifests

## Deployment guide

Order for a fresh cluster. After a total loss follow [backups.md](backups.md#restore) for the data; NetBird comes after them, `kubectl` works through the SSH tunnel until then ([above](#access-with-kubectl)):

```mermaid
flowchart LR
  p0["0 Prerequisites"] --> p1["1 Argo CD (helm)"] --> p2["2 Vault"] --> p3["3 Init + secrets"] --> p4["4 secrets, infra, monitoring, cicd, ..."] --> p5["5 NetBird config"] --> p6["6 Verify"]
```

### 0. Prerequisites (once, outside GitOps)

1. Cluster reachable, `kubectl`/`helm` configured (k3s: [ansible.md](ansible.md#k3s))
2. Istio via `istioctl` ([below](#istio-installation)); still needed for the public apps
3. DNS records at Hetzner ([public ingress gateway](#public-ingress-gateway)) and the open ports of the nodes ([ansible.md](ansible.md#firewall)): the NetBird server runs in the cluster behind the public gateway

### Istio installation

By hand from `istio/istio-operator.yaml` (profile `default`: istiod + public `istio-ingressgateway`). The file keeps what a plain install would reset: the public gateway binds 80/443 on the node by `hostPort` and its Service is `ClusterIP`, so it bypasses k3s ServiceLB and sees the real client address (the svclb pod would replace it with its own pod IP, `externalTrafficPolicy: Local` does not help because traffic reaches the public IP and not the LB address `node-ip`). Use an `istioctl` matching the wanted version (file does not pin it; `istioctl version`).

```bash
istioctl x precheck
istioctl install -f istio/istio-operator.yaml
istioctl verify-install -f istio/istio-operator.yaml
```

- Upgrade: new `istioctl`, same commands, then restart workloads in namespaces labelled `istio-injection: enabled`
- Check: `kubectl -n kube-system get pods | grep svclb-istio` prints nothing, and a request from outside shows the client's public address in the gateway log (`kubectl -n istio-system logs deploy/istio-ingressgateway`)
- One gateway pod per node (`hpaSpec` 3/3, the `hostPort` allows no second one) and rollouts replace one pod after the other (`maxSurge: 0`): during a restart one of the addresses does not answer for a few seconds. With another number of nodes change `hpaSpec`. `istiod` runs twice on different nodes
- The internal gateway (`istio-internal-gateway`) is an Argo CD Application in `kubernetes/infra/helm`, not part of this file
- Renovate tracks the version in the alert `IstioOutdated` (`alert-rules.yaml`): after the merge it reminds of the upgrade until it is done

#### Metrics and alerts (Prometheus, Alertmanager)

- Two instances each on different nodes, so alerts still arrive while one node is off. Both Prometheus send every alert, the two Alertmanager agree on one message to Discord
- Alerts of the same kind come in one message (`group_by: alertname`): a lost node fires many at once
- kube-state-metrics and Grafana leave a lost node after 60 s instead of 300 s. The loss of a node is therefore reported after five to six minutes (`NodeNotReady`)
- Nobody inside reports that the whole cluster or its internet access is gone, that comes from the hoster
- `https://prometheus.pcloud.rjst.de` (targets, alerts) and `https://grafana.pcloud.rjst.de`. Alertmanager has no address: `kubectl -n prometheus port-forward svc/prometheus-alertmanager 9093`
- Dashboards: **Status** (folder Infrastructure) shows only the numbers (also nodes, Argo CD and certificates), a click on them opens the details, e.g. **Alertmanager** (firing and pending alerts, history, messages to Discord) and **Prometheus** (targets), both in the folder Observability
- Tests: `tests/monitoring/alerts-test.sh` (every rule with its cases) and `tests/monitoring/stack-test.sh` (the whole stack in a local cluster, one node is switched off)

#### Distributed tracing (Tempo)

Sidecars and gateways send spans as OTLP/gRPC to Tempo (`monitoring/helm/tempo.yaml`, namespace `tempo`, ClusterIP only).

- `meshConfig.extensionProviders` in `istio/istio-operator.yaml` defines provider `tempo`: run `istioctl install` **before** the `Telemetry` resource (`infra/kubectl/kube-istio-telemetry.yaml`) syncs, else istiod rejects the unknown provider. Restart workloads in `istio-injection: enabled` namespaces afterwards
- `Telemetry` samples 100% mesh-wide (low traffic); lower `randomSamplingPercentage` if Tempo grows, or override per namespace
- The management port of the Spring apps (80, `/actuator`) bypasses the sidecar (annotation `traffic.sidecar.istio.io/excludeInboundPorts` in `spring-boot-chart`), otherwise every scrape of Prometheus counts as a request and becomes a trace. An app gets this with its first deploy after 2026-12-31, until then its values in **Tracing**, **Istio Mesh** and **Istio Workload** contain the scrapes
- Apps must pass trace headers on (Spring Boot: Micrometer Tracing with OpenTelemetry bridge, W3C `traceparent`), else every hop is its own trace. Put `traceId` into the log pattern
- Tempo derives RED metrics and service graph and writes them to both Prometheus instances (`prometheusSpec.enableRemoteWriteReceiver`); Grafana reads via datasource `Tempo` (Explore -> Tempo -> Service Graph). Traces kept 48 h, not backed up

#### Logs (Loki, Alloy)

| Part | Detail |
|---|---|
| Loki | `monitoring/helm/loki.yaml`, namespace `loki`, one pod on `nodecw01`, filesystem storage, 7 days, no backup, cluster-internal only (`loki.loki:3100`, no gateway entry) |
| Alloy | `monitoring/helm/alloy.yaml`, namespace `alloy`, reads logs of all pods via the Kubernetes API, pushes to Loki. Also takes the metrics of RustFS ([backup-services.md](backup-services.md#metrics)) |
| Labels | only `namespace`, `pod`, `container`, `app`; ids like `traceId` are never labels: `{app="er-launcher-service"} \|= "<id>"` |
| Dropped lines | Alloy drops `no jobs found` of the namespace `tempo`: the backend worker logs it as warning and error whenever there is nothing to compact. Count: `loki_process_dropped_lines_total{reason="tempo_idle"}` |
| Datasources | `Loki` and `Tempo` from ConfigMap `monitoring/kubectl/loki.yaml`; trace id in a log line opens the trace (expects `[app,traceId,spanId]` or ECS JSON `"traceId"`) and back |
| Search | dashboard **Logs** (all pods, `detected_level` of Loki, free LogQL filter) and **Spring Logs** (level, trace id, MDC value) |
| MDC values | an app with `spring-boot.logging.springJson: true` in `kubernetes-values` logs JSON, every MDC value is a field: `{namespace="dev"} \| json \| job="purgeAuthData"` |

#### Public traffic (where requests come from)

Dashboard `Public traffic` (folder Observability, `monitoring/kubectl/dashboard-traffic.yaml`): requests of the public Istio gateway by country, provider (ASN), client IP, user agent, host, path and status.

- Source is a JSON access log of the public `istio-ingressgateway` only (provider `access-json` in `istio/istio-operator.yaml`, switched on by `Telemetry` `gateway-access-log` in `infra/kubectl/kube-istio-access-log.yaml`). Same order as for tracing: run `istioctl install` **before** the `Telemetry` resource syncs, else istiod rejects the unknown provider. The query string is not logged
- Alloy adds the label `geoip_country_code` and the structured metadata `geoip_autonomous_system_organization` to those lines. The client IP stays in the line (`| json`), never a label
- The GeoIP databases are the free "lite" country and ASN files of [DB-IP](https://db-ip.com) (CC BY 4.0, attribution required, no account). An init container of the Alloy pod downloads them at pod start (current month, else one of the two before). They are at most one month old; a pod restart fetches the new month. The pod does not start while no download works
- IP addresses are personal data: they stay in Loki for the 7 days of the retention, do not extend it for this log
- The map needs the country code only as a label of the query result; if it stays empty after a sync, check the transformations of the panel `Requests by country`

### 1. Bootstrap Argo CD

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd -n argocd --version <version> --values kubernetes/argocd-values.yaml --create-namespace

# later, to apply changes to argocd-values.yaml or a new version:
helm repo update argo
helm upgrade argocd argo/argo-cd -n argocd --version <version> --values kubernetes/argocd-values.yaml
```

The version is in the first lines of `argocd-values.yaml`, Renovate raises it there. Without `--version` helm would take the newest chart.

Argo CD is not part of GitOps: a change of `argocd-values.yaml` only takes effect with `helm upgrade` (controller restarts briefly, Applications keep running).

The PodMonitor `monitoring/kubectl/argocd-metrics.yaml` keeps only `argocd_app_info` of the application controller, for the alerts (the chart's ServiceMonitors stay off, no dashboard). Alerts to Discord (`alert-rules.yaml`, group `argocd`): `ArgoAppOutOfSync` (30 min), `ArgoAppUnhealthy` (Degraded, Missing or Unknown for 15 min), `ArgoAppProgressingTooLong` (1 h).

Both AVP plugins fail the whole render as soon as one step fails (sealed Vault after a reboot, missing Vault key), so Argo CD keeps the live state and syncs nothing. A partial render would be pruned against: that deleted the namespaces of `secrets/namespaces.yaml` on 2026-12-05, which therefore also carry `Prune=false`.

More alerts to Discord: the backups ([backups.md](backups.md)), PostgreSQL ([databases.md](databases.md#monitoring)), the hosts and etcd ([ansible.md](ansible.md)), the updates by hand (group `updates`: the hosts in [ansible.md](ansible.md), `IstioOutdated` and `K3sOutdated` in [updates.md](updates.md)) and these of `alert-rules.yaml`: `NodeNotReady` (3 min). Group `kubernetes-workloads`: `PodCrashLooping` (CrashLoopBackOff for 10 min), `ContainerOOMKilled` (at once, on the restart after an OOM kill), `PodNotReady` (15 min not ready, Ready unknown, or stuck in phase Pending/Unknown, one alert per pod; not for Job pods and finished pods, not in `vault` and `keycloak`), `VaultNotReady` (5 min; the readiness probe of `vault-N` also fails while Vault is sealed, so this catches a sealed Vault), `VaultNoLeader` (2 min, [vault.md](vault.md#metrics)), `NetBirdServerNotReady` (5 min, [netbird.md](netbird.md#metrics)), `WorkloadIncomplete` (Deployment or StatefulSet below its replicas for 15 min). Group `keycloak`: `KeycloakNotReady` (critical, no ready pod for 5 min: a pod that is not ready, a missing pod or failing kube-state-metrics; no SSO login meanwhile), `KeycloakClusterSplit` (warning, both ready but alone for 10 min), `KeycloakRealmImportFailed` (warning, the Job `keycloak-config` has failed pods and is not complete for 10 min) and `KeycloakNearMemoryLimit` (warning, above 90 % of the memory limit for 15 min). Group `cert-manager`: `CertificateExpiresSoon` (less than 14 days left for 1 h; renewal normally happens at 30 days; a certificate that was never issued reports expiry 0 and only triggers `CertificateNotReady`) and `CertificateNotReady` (1 h). Dashboard **Certificates** in folder Infrastructure (`dashboard-certificates.yaml`), fed by the ServiceMonitor of the cert-manager chart (`infra/helm/cert-manager.yaml`).

### 2. Deploy Vault standalone

```bash
kubectl apply -f kubernetes/kube-vault.yaml
```

Not part of a domain: everything using AVP depends on Vault being up, unsealed and populated.

### 3. Initialize Vault and populate secrets

All of it is in [vault.md](vault.md): initialize and unseal, KV engines, Kubernetes auth (role `argocd` first), generated and typed secrets, Vault Config Operator, AppRole logins, Keycloak login. Do this **before** applying the `secrets` app.

### 4. Deploy the secrets, then the domains

```bash
kubectl apply -f kubernetes/kube-app-secrets.yaml     # 0. renders the Secrets from Vault via AVP, must be healthy before infra
kubectl apply -f kubernetes/kube-app-infra.yaml       # 1. cert-manager, ClusterIssuer, NetBird operator
kubectl apply -f kubernetes/kube-app-monitoring.yaml  # 2.
kubectl apply -f kubernetes/kube-app-cicd.yaml        # 3. onwards: order doesn't matter, all only need infra
kubectl apply -f kubernetes/kube-app-management.yaml
kubectl apply -f kubernetes/kube-app-spring.yaml
kubectl apply -f kubernetes/kube-app-games.yaml
```

- Why `secrets` is its own app and comes first: some Helm apps need their Secret at start (the NetBird operator needs `netbird-mgmt-api-key`), but `helm/` runs before `kubectl/`
- Watch `infra` reach Healthy before applying the rest: nothing works without its ClusterIssuer and cert-manager

### 5. NetBird configuration

The server is part of `infra` and fills an empty volume from its backup. On a completely new server ([netbird.md](netbird.md#server)) the operator needs a new token in Vault. Groups in Git; zone, nameserver group and policies by hand: [netbird.md](netbird.md#configuration-for-kubernetes). Per-app URLs and ports: [netbird.md](netbird.md#internal-apps).

### 6. Verify

```bash
kubectl get applications -n argocd
kubectl get clusterissuer
kubectl get certificates -A
kubectl get networkresources -A
```

All `Application` rows `Synced`/`Healthy`; each `NetworkResource` has an entry in the NetBird dashboard under zone `nb.pcloud.rjst.de`, and `Resolve-DnsName <app>.pcloud.rjst.de` on a NetBird peer returns the ClusterIP of `gw-<app>`.

App-specific setup (Forgejo, Developer Portal): [apps.md](apps.md).
