# NetBird

NetBird is the VPN: internal apps, `kubectl` and SSH to the nodes are reached through it. The server runs in the cluster as `https://vpn.rjst.de`. Policies, zone, DNS and users are set **by hand in the dashboard** (no Terraform).

| Part | Where |
|---|---|
| Server and dashboard | `kubernetes/infra/kubectl/kube-netbird-server.yaml`, namespace `netbird-server` |
| Backup and restore | `kubernetes/infra/kubectl/kube-netbird-backup.yaml`, [backup-services.md](backup-services.md#netbird-backup) |
| Operator | `kubernetes/infra/helm/kube-netbird-operator.yaml`, groups in `kube-netbird-access.yaml`, router in `kube-netbird-router.yaml`, API proxy in `kube-netbird-apiproxy.yaml`, namespace `netbird` |
| Client on the nodes | Ansible role `netbird` ([ansible.md](ansible.md#netbird-client)) |
| Keys | Vault `argocd/netbird-server` (server), `argocd/netbird` (token of the operator) |

## Connections

| From your device to | Used for | Connection |
|---|---|---|
| `nodecw01.rjst.internal` to `nodecw03.rjst.internal` | SSH | direct (P2P, UDP 51821) |
| router and API proxy (pods) | internal apps, `kubectl` | through the relay of the server |

- The nodes talk to each other over their own tunnel `wg0`, never through NetBird ([ansible.md](ansible.md#network-between-the-nodes))
- **Why the pods are relayed:** flannel gives the traffic of a pod a random port for every destination (`MASQUERADE --random-fully`), so no device can guess the port to reach it. Accepted (operator, 2026-12-27): it is a little slower, the content stays encrypted end to end. If it ever hurts: a NAT rule on the nodes that gives these pods a fixed port (not tested)
- NetBird opens a connection only when it is used (`Idle` in `netbird status -d` is normal)

## Server

- One pod with management, signal, relay and STUN, SQLite on the local disk of `nodecw02`. Community has no second instance
- 443 goes through the public Istio gateway, STUN (3478/udp) directly to the pod. So `vpn.rjst.de` has **one** A record, the address of that node, and only that node has 3478/udp open (UFW in `host_config`, panel of the hoster)
- The dashboard and `/api` are public on purpose: behind NetBird a broken NetBird would lock you out. The login asks for a second factor (`Settings > Authentication > Local MFA`)
- `/api/setup` answers 403 from outside for good (`kube-istio-security.yaml`): it needs no login, whoever calls an empty server first owns it. The first owner is created through `kubectl -n netbird-server port-forward svc/netbird-server 8080:80`
- The DNS domain of the devices is `rjst.internal`, set in the settings of the dashboard. It is part of the address of the API proxy

What happens while the server is down (tested with 0.85.2 by `tests/netbird/server-test.sh` and with a restart of `nodecw02`):

| Connection | Effect |
|---|---|
| direct and already open (SSH to a node) | stays |
| relayed (internal apps, `kubectl`) | gone until the server is back |
| client that restarts meanwhile | not reachable until the server is back |

Afterwards every client connects by itself. **Way in without NetBird:** the console in the panel of the hoster, there `k3s kubectl`. For the steps below, which cut the VPN, open an SSH connection to a node before and keep it.

### Metrics

Dashboard **NetBird** (folder Infrastructure): connected devices, relayed traffic, API, response times. Prometheus reads port 9090 of the pod (`monitoring/kubectl/netbird-metrics.yaml`), which no Service and no route names. The metrics hold no names of devices, those are in the dashboard of NetBird.

`NetBirdServerNotReady` (critical, 5 min) goes to Discord, which works without NetBird. Then use the way in without NetBird above.

### Update

Renovate opens one PR for server and dashboard. Read the release notes first.

1. Back up: `kubectl -n netbird-server create job --from=cronjob/netbird-backup netbird-backup-update`. Note the id in `kubectl -n netbird-server logs job/netbird-backup-update` (`snapshot <id> saved`), then delete the job
2. Merge. The server restarts, the VPN is gone for about a minute
3. Check: log in to the dashboard, `netbird status` on your device

### Back to a snapshot

The old version may not be able to read the data of the new one, so go back with both:

1. Commit: `git revert` of the update, and in `kube-netbird-server.yaml` the id of the snapshot in `RESTORE_SNAPSHOT` instead of `latest`. Merge and wait until Argo CD has synced: the init container reports `unchanged`, because the volume still has data
2. **Delete the data**, everything since the snapshot is lost. Argo CD creates the volume again and the init container fills it:

```bash
k3s kubectl -n netbird-server delete pvc netbird-server-data --wait=false
k3s kubectl -n netbird-server delete pod -l app=netbird-server
k3s kubectl -n netbird-server logs deploy/netbird-server -c restore    # restored the snapshot <id>
```

3. Set `RESTORE_SNAPSHOT` back to `latest`, otherwise the next empty volume gets the old state

### Move to another node

When `nodecw02` is lost for longer. Take `nodecw01`: `nodecw03` has RustFS with the backups. If the old node still runs, make a backup first.

1. Open 3478/udp for the new node: move the rule in `host_config` (`ansible/group_vars/all/main.yml`; if the old node lives on, close the port there with `firewall_rules_removed`), run the role `firewall`, open it in the panel of the hoster
2. Commit: `nodeSelector` in `kube-netbird-server.yaml`. Merge
3. Delete the old volume, it is tied to the old node. The pod on a lost node never ends by itself, so it needs `--force`. **Only when that node is switched off:** two servers must not run at the same time

```bash
k3s kubectl -n netbird-server delete pvc netbird-server-data --wait=false
k3s kubectl -n netbird-server delete pod -l app=netbird-server          # node lost: add --force
```

4. A record of `vpn.rjst.de` to the new node (Hetzner, TTL 60)

The server comes up with the state of the last backup. Devices that joined after it join again.

## Configuration for Kubernetes

In Git (via the operator), `kubernetes/infra/kubectl/kube-netbird-access.yaml` and `kube-netbird-apiproxy.yaml`:

| Group | Members |
|---|---|
| `k8s-users` | peers that may reach every app and the nodes |
| `k8s-dns-clients` | peers that use the nameserver group below: your devices, **never** nodes or router pods |
| `k8s-nodes` | the three nodes, through their setup key |
| `k8s-cluster-admins` | **users** (not peers) with `cluster-admin` |
| `valheim-editors` | people who edit the files of the game server, nothing else ([valheim.md](valheim.md#files-over-sftp)) |
| `kubernetes-services`, `kubernetes-dns`, `kubernetes-databases`, `k8s-api-proxy`, `valheim-sftp` | targets, filled by the operator |

No group per app: the policy `k8s-users` -> `kubernetes-services` decides.

The names people use (`<app>.pcloud.rjst.de`) have **no records in NetBird**: a nameserver group sends the whole domain to the cluster DNS, whose rewrite (`kube-coredns-custom.yaml`) answers `<app>.pcloud.rjst.de` with the ClusterIP of `gw-<app>`, the address of that app's `NetworkResource`. A new app needs nothing by hand in the dashboard. One exception: `postgresql-rw.pcloud.rjst.de` leads to the Service of the database itself ([databases.md](databases.md#from-your-device)).

By hand in the dashboard ([guide](https://docs.netbird.io/use-cases/kubernetes/route-to-a-kubernetes-service)), once:

1. Service user `kubernetes-operator` (admin) with a token, stored in Vault `argocd/netbird#api_key`. **The token expires after 365 days**, without a new one the operator stops working
2. `DNS > Zones > Add Zone`: domain `nb.pcloud.rjst.de` (only holds the records the operator creates, `gw-<app>.istio-internal.nb.pcloud.rjst.de`; only the SFTP of Valheim is used by such a name). Distribution groups `k8s-users` and `valheim-editors`. The zone must exist before the `NetworkRouter` syncs. Do **not** create a zone named `pcloud.rjst.de`: a zone wins over a nameserver for the same domain and would answer `NXDOMAIN` for every name it does not hold
3. `DNS > Nameservers > Add`: custom nameserver, IP = ClusterIP of `kube-dns` (`10.43.0.10`), port 53, match domain `pcloud.rjst.de`, distribution group `k8s-dns-clients`. A node in this group sends names straight back to the cluster DNS, and CoreDNS loops until it is OOM killed (seen 2026-12-11)
4. `Access Control > Policies`, all one-way. The policy `Default` (everyone to everyone) is deleted:

| From | To | Ports |
|---|---|---|
| `k8s-users` | `kubernetes-services` | TCP 443, 22 (Forgejo SSH) |
| `k8s-users` | `k8s-nodes` | TCP 22 |
| `k8s-dns-clients` | `kubernetes-dns` | TCP and UDP 53 |
| `k8s-users` | `kubernetes-databases` | TCP 5432 |
| `k8s-cluster-admins` | `k8s-api-proxy` | TCP 443 |
| `valheim-editors` | `valheim-sftp` | TCP 22 |

5. `Team > Users > <your user> > Auto-assigned groups`: `k8s-cluster-admins`. With `k8s-users` and `k8s-dns-clients` there too, a new device of yours needs nothing else

### Join a device

```powershell
netbird up --management-url https://vpn.rjst.de
Resolve-DnsName vault.pcloud.rjst.de          # the ClusterIP of gw-vault
curl.exe -I https://vault.pcloud.rjst.de
```

- `nslookup` asks the router directly on Windows and bypasses the NetBird rules, use `Resolve-DnsName`
- A peer that joins again as a new one loses the groups that were set on it by hand: then the names do not resolve
- Whether Android and iOS use the match domain is not documented and not tested yet

## Internal apps

Each app is `https://<app>.pcloud.rjst.de` (443, Let's Encrypt wildcard `*.pcloud.rjst.de` via ClusterIssuer `letsencrypt`, DNS-01 at Hetzner). `istio-internal-gateway` (`infra/helm`, two pods) is a second ingress gateway, ClusterIP only: nothing outside the cluster reaches it except via the two NetBird router pods.

NetBird separates access per destination, not per hostname, so every app has its own Service, listener port on the gateway and `NetworkResource` (`infra/kubectl/kube-istio-internal.yaml`); a listener only accepts that app's host. Gateway, VirtualService and `NetworkResource` live next to the app (`kube-gw-argocd.yaml` in `infra`, the others in their domain's `kubectl/`). The name comes from the nameserver group, no record per app.

| App | URL | Backend | Listener |
|---|---|---|---|
| Argo CD | `argocd.pcloud.rjst.de` | `argocd-server.argocd:80` | 8444 |
| Vault | `vault.pcloud.rjst.de` | `vault.vault:8200` | 8443 |
| Grafana | `grafana.pcloud.rjst.de` | `grafana.prometheus:80` | 8445 |
| Developer Portal | `developer-portal.pcloud.rjst.de` | `developer-portal.developer-portal:7007` | 8448 |
| Prometheus | `prometheus.pcloud.rjst.de` | `prometheus-prometheus.prometheus:9090` | 8452 |
| Forgejo | `forgejo.pcloud.rjst.de` | `forgejo-http.forgejo:3000` | 8453 |
| Forgejo SSH | `forgejo.pcloud.rjst.de:22` | `forgejo-ssh.forgejo:22` | 8455 (TCP, same Service `gw-forgejo`) |
| RustFS console | `s3-admin.pcloud.rjst.de` | `rustfs.storage:9001` | 8447 |
| Keycloak | `auth.pcloud.rjst.de` | `keycloak-http.keycloak:80` | 8454 |

Ports 8443-8455 serve platform apps here; 8456 is free. Ports 9000-9999 are Spring apps (`kubernetes-values/PORTS.md`).

## kubectl through NetBird

`infra/kubectl/kube-netbird-apiproxy.yaml` deploys the operator's `ClusterProxy` `nodecw` ([API server proxy](https://docs.netbird.io/use-cases/kubernetes/api-server-proxy)). Its pods are peers in the group `k8s-api-proxy`; they forward `kubectl` requests and impersonate the caller (Kubernetes user = NetBird user, groups = the **user's** NetBird groups). No credentials in a kubeconfig.

- RBAC decides: one binding so far, NetBird group `k8s-cluster-admins` -> `cluster-admin`
- The proxy service account may impersonate any user and group: the pods are as sensitive as `cluster-admin`

On your machine:

```powershell
kubectl config set-cluster nodecw --server=https://nodecw.netbird-kubeapi-proxy.rjst.internal --insecure-skip-tls-verify=true
kubectl config set-credentials nodecw --token=none
kubectl config set-context nodecw --cluster=nodecw --user=nodecw
kubectl --context nodecw get nodes
```

`netbird kubernetes write-kubeconfig nodecw` would do the same, but fails on Windows with `reverse lookup of peers` (client 0.86.0): it does not use the DNS rules of NetBird. The certificate is not checked, the WireGuard tunnel proves who answers.
