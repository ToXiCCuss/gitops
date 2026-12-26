# Concept: three-node k3s cluster without Docker

Status: approved (2026-12-24), on the same day changed from extending `k8sdev01` to a rebuild from backups. Nothing is implemented yet. It replaces the plan of the repo `gitops-prod` (kept as [k3s-ha-cluster.md](k3s-ha-cluster.md)) and the proposal for rootless Podman (only in the Git history). Items marked **verify** have not been tested.

## Context

- `k8sdev01` is a single k3s node: a reboot or a failure stops every app
- `docker01` runs PostgreSQL, the NetBird server, RustFS and the backups. It is a second platform with its own deploy path, and a second single point of failure: Keycloak, Forgejo and the Spring apps need its database
- Both servers were upgraded to the ZAP plan Colossus. A third Colossus will be ordered at the same location

## Goals

- One platform: everything runs in the k3s cluster, no Docker and no Podman on any host
- The loss of any **one** node does not stop everything: Spring apps, Vault, Keycloak, PostgreSQL and the public access keep working or come back on their own
- Databases and logins stay declared in `databases/postgresql.yaml`

## Non-goals

- High availability of every app. Forgejo, the NetBird server, RustFS, Loki and Tempo may be down until their node is back
- Replicated storage (Longhorn)
- Protection against an outage of the whole ZAP location: then only the copy in pCloud is left

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Servers | exactly three Colossus, no server outside the cluster | one platform |
| Names | `nodecw01`, `nodecw02`, `nodecw03` (`cw` = control plane and worker), later pure workers `nodew01` | names show the role |
| Build | **new cluster, filled from the backups**; the old servers are only wiped when it runs | no risky changes on the live cluster, the move can be rehearsed, and there is a way back |
| Node network | own WireGuard tunnel (`wg0`) with fixed addresses, set up by Ansible. etcd, the k3s API and the pod network (flannel VXLAN) run inside it | a changed public IP does not touch the cluster, and the cluster does not depend on NetBird, which runs inside it |
| Public access | three A records per host plus the DNS failover of `gitops-prod` (finished with tests, taken over) | ZAP has no floating IP and no load balancer |
| Storage | `local-path` only | Forgejo does not need HA, and Longhorn would add write load to slow disks |
| PostgreSQL | CloudNativePG, three instances | failover included, CNCF incubating project |
| Databases and logins | own Job with `databases/postgresql.yaml` | keeps the role model, `removed:` and the passwords in Vault |
| Prometheus | two instances on different nodes | alerts still work when one node is lost |
| NetBird server | set up from scratch as `vpn.rjst.de`, SQLite, one replica on a fixed node | runs next to the old one (`proxy.rjst.de`), so the devices move one by one before the window; NetBird does not depend on PostgreSQL |
| Object storage | RustFS stays, one replica | no change of the software; an outage of its node is accepted |
| Dropped | Arcane, Valheim, cAdvisor, Docker, Podman, NetBird reverse proxy, Traefik, CrowdSec | not needed any more; CrowdSec also for privacy reasons |

## Approaches considered

| Approach | Trade-off | Result |
|---|---|---|
| **New cluster on the new server, restore of all backups, one move, then the old servers join** | one longer outage instead of many small ones, all data moves; the history of metrics, logs and traces is lost | chosen |
| Extend `k8sdev01` by two nodes | its apps stay in place, but every step changes the live cluster: new node address with an etcd reset, an agent turned into a server, `k8sdev01` replaced at the end | rejected |
| Back up everything, wipe all three servers, build new | the real three nodes from the first day, but no way back if a backup is incomplete, and everything is down until the end | rejected |
| Cluster plus a small Podman host for NetBird and backups | independent of the cluster, but a second platform | rejected |

## Design

### Nodes and etcd

- All three nodes are k3s servers with embedded etcd and also run apps
- `node-ip` is the address in the tunnel (`10.254.0.11` to `.13`). WireGuard knows a node by its key: if its public IP changes, it reports to the others and they follow. If two change at once, these two need the new address by hand ([ansible.md](../ansible.md#network-between-the-nodes))
- UFW allows everything between the nodes on the interface `wg0`, and nothing of it on the public interface: VXLAN neither encrypts nor checks the sender. Public: 22 TCP (SSH), 80 and 443 TCP, 51820 UDP (WireGuard of the nodes), 3478 UDP (NetBird), 51821 UDP (NetBird client)
- The API server also needs both k3s ranges (10.42.0.0/16, 10.43.0.0/16) in UFW, as today
- **Emergency access without NetBird:** SSH with key only on the public IP, plus the ZAP console. Without it an outage of the cluster locks the operator out

The disks are the main risk: `fdatasync` p99 is 20 to 45 ms and stalls of up to 7.4 s were measured. All three nodes sit on the same Ceph storage, so a stall can hit them together.

| Measure | Value |
|---|---|
| etcd timers | `heartbeat-interval=1000`, `election-timeout=10000` (ms), above the longest measured stall |
| Leader election of the k3s components | 60/45/5 s, shorter than on `k8sdev01` (120/90/10 s): the lease delays the moment a lost server is noticed |
| Write load | no Longhorn, a limit for parallel CI jobs |
| Alerts | existing `K3sRestarted` and `EtcdDiskStalled`, new: leader changes, fewer than three etcd members |

**Plan B** if etcd stays unstable with three members: one server and two agents. Running apps survive the loss of an agent. While the server is down, running apps continue, but nothing is rescheduled.

### Network between the nodes

| Option | Why not |
|---|---|
| WireGuard of k3s (`wireguard-native`) over the public IPs | covers only the pod network. etcd knows its members by the public IP, a changed one means joining again by hand |
| Own tunnel plus `wireguard-native` | encrypts twice. The way out if VXLAN makes problems at ZAP: only `flannel-backend` changes |
| NetBird | its server runs in the cluster: after a full restart both would wait for each other |
| Tailscale | depends on a service outside, or on a server of its own |

Tested on 2026-12-24 in local containers with k3s `v1.37.4+k3s1`, the Ansible roles and UFW:

- One node gets a new public IP, also the first server: connected again after about a second, k3s does not restart
- Two at once: they do not find each other, the cluster keeps working over the third
- Restart of a node, reload of the tunnel with outdated addresses: heals without help
- **With exactly two members** a restart at the wrong moment threw k3s on both into a loop of crashes, until the third one joined. The cause was a double start in the role, which is fixed. The time with two members is still kept short

Not tested: the network cards of ZAP. Some combinations of kernel and virtual card lose VXLAN packets because of wrong checksums, the way out is to switch off that offload on the card. Checked when `nodecw02` joins.

### What happens when a node is lost

| App | Setup | Effect |
|---|---|---|
| Spring apps | two replicas, spread over nodes | keep answering |
| Public gateway | one per node (`hostPort` 80/443) | DNS failover removes the address, see [below](#what-visitors-notice) |
| Internal gateway, `istiod`, CoreDNS, Vault injector, NetBird router | two replicas, spread | keep working |
| Vault | three Raft members, unsealed by `vault-unsealer` | keeps working |
| PostgreSQL | three instances | no writes for 70 to 80 s (measured in a local cluster), about 2.5 minutes if the lost server also watched the nodes, then the failover is done |
| RustFS | one replica, local disk | no backups, and `er-launcher` has no file storage until the node is back |
| Keycloak, Grafana | one replica, state in PostgreSQL or Git | restart on another node, about 2 to 3 minutes with the shorter toleration below |
| Argo CD | one replica, state in Git | the same. Apps keep running, only syncs wait |
| Valkey | one replica, no volume | the same. The cache is empty afterwards |
| NetBird server | one replica, SQLite on the local disk | direct connections stay up, no new ones until the node is back or the backup is restored on another node |
| Prometheus, Alertmanager | two instances each | alerts keep working, one Prometheus has a gap |
| Forgejo | one replica, local disk | no Git, CI or deployments until the node is back |
| Loki, Tempo | one replica, local disk | down until the node is back |

- **CoreDNS:** k3s starts only one pod. If its node is lost, no app finds a Service by name for about six minutes, seen in the failover test on 2026-12-26. `kubernetes/parked/infra/kubectl/kube-coredns-replicas.yaml` sets two. Restart the Deployment once when three nodes exist, as for `cloudnative-pg`
- **Shorter toleration:** Kubernetes notices a dead node after about 50 s and replaces its pods only 300 s later. Keycloak, Grafana, Valkey and Argo CD get 60 s for `not-ready` and `unreachable`. Not for pods with a `local-path` volume: they cannot start elsewhere
- **Spring apps:** `topologySpread` and `podDisruptionBudget` of `spring-boot-chart` are off by default because of the single node. Both are switched on in part 7, otherwise both replicas may be on the same node
- While Forgejo is down, a pod only starts on a node that already has its image
- All apps must fit on two nodes. Many requests are set to 0 today, so this is checked against measured usage, not requests
- An external watchdog (for example healthchecks.io) reports when the whole cluster is silent

### What visitors notice

Calculated, except for PostgreSQL. Part 7 measures it from outside.

| Case | Effect |
|---|---|
| Planned restart, one node after the other | apps with two replicas keep answering, single requests and the change of the primary may stall for a moment |
| Node lost, browser | about every third request tries the dead address first, most browsers then take the next one: slower, not down |
| Node lost, clients that only use the first address | fail for about 2 minutes: two checks 30 s apart and a TTL of 60 s. About 3 to 4 minutes if the DNS failover itself ran on the lost node |
| Node of the PostgreSQL primary lost | everything that needs the database stops for 70 to 80 s, about 2.5 minutes if that server also watched the nodes, about 3 minutes if it is frozen instead of off. Reads as well (the apps use `postgresql-rw`) |
| Node of RustFS lost | `er-launcher` has no file storage until the node is back |
| Whole location lost | everything is down (non-goal). ZAP had two such outages: about 12 minutes on 2026-10-25, about 4 hours on 2026-12-10 ([k3s-ha-cluster.md](k3s-ha-cluster.md)) |

The DNS failover of `gitops-prod` only knows one zone (`ZONE: rjst.de` with `*.cloud`, `@`, `www`). **`rt-games.de` and `www.rt-games.de` have to be added**, otherwise a dead address stays in their records until it is removed by hand. `vpn.rjst.de` stays out on purpose.

### PostgreSQL and the database Job

- CloudNativePG cluster with PostgreSQL 18, anti-affinity over the nodes, metrics from its built-in exporter
- Two pods of the operator on different nodes: it does the failover, and a single pod on the node of the primary would be lost together with it (tested on 2026-12-25)
- The official image of CloudNativePG, no extensions. Only the audit log would need `pg_partman` and `pg_cron`, for neither is there an official image, and no database uses it today (operator, 2026-12-25). Its monthly partitions are maintained by a small function of our own that the CronJob calls
- A CronJob runs `apply_declared.sh` every 30 minutes during the day and replaces the timer `postgresql-apply`. An Argo CD hook would not start: `databases/postgresql.yaml` is outside the path of the Application, so a change of it starts no sync
- The scripts connect over the network instead of the local socket and log in to Vault with a Kubernetes service account instead of the AppRole `dbadmin`. The Job needs a PostgreSQL superuser
- As today, only `removed:` deletes, never `--prune`

### NetBird server

Research of 2026-12-24 in the NetBird docs:

| Question | Finding |
|---|---|
| More than one Management or Signal | Enterprise only. Community runs one instance |
| While the server is down | direct connections stay up, relayed ones break if the relay runs in the same container. No new connections, no changes of policies |
| Official Helm chart | supports Community, but splits the server into four workloads. A move from the combined server to the chart is not documented |
| SQLite | the default. The docs recommend it for small deployments and PostgreSQL for production; the technical limits named are concurrent writes and several Management instances, which Community does not have |
| Data | `store.db`, `idp.db` (users and logins), `events.db`, `access_logs.db` and keys in `/var/lib/netbird`. A consistent copy needs a short stop |
| Separate relays | possible, but they switch off the built-in relay and STUN completely |
| Client restarted while the server is down | not answered by the docs |
| Proxy | gRPC (h2c) for `/signalexchange.SignalExchange/` and `/management.ManagementService/`, WebSocket for `/relay` and `/ws-proxy/`, no short timeouts. There is an Istio example in the chart repository |
| STUN | 3478/udp cannot go through the HTTP gateway, but may use its own host name. Several STUN servers and relays can be listed |

Design:

- **A new installation as `vpn.rjst.de`** (operator, 2026-12-24), no data is taken over. Until `docker01` is wiped the old server keeps running as `proxy.rjst.de`
- The combined image as today with SQLite, as own manifests with one replica, not the chart. New encryption key, kept in Vault and in the password manager
- The pod is pinned to one node with a `local-path` volume. `vpn.rjst.de` has one A record, the address of that node, so 443 and STUN (3478/udp, `hostPort`) use the same address. The DNS failover does not touch this record
- 443 goes through the public Istio gateway. Traefik, CrowdSec, the socket proxy and the reverse proxy are dropped
- The built-in relay stays. Separate relays only if relayed connections turn out to matter
- Backup every night as a CronJob with a short stop. Today it only runs by hand and before upgrades. If the node is lost for longer: restore on another node, change the pinning and the A record
- The cluster must start without NetBird: images of the base components come from public registries
- **verify** before the first device moves: login, P2P, relay, gRPC and WebSocket through Istio without short timeouts, a client restart while the server is down

What is created again:

| What | How |
|---|---|
| Groups, `NetworkResource`s, router, API proxy | by the operator from Git, with `managementURL: https://vpn.rjst.de` |
| Users, admin group, API key of the operator, DNS zone, nameserver group, policies | by hand, `docs/netbird.md`, "Configuration for Kubernetes", and the inventory of the old dashboard |
| Devices | each one joins once and gets a new NetBird address |

A device is connected to one of the two networks at a time. The app names (`*.pcloud.rjst.de`) are the same in both and lead to the cluster of the network the device is in.

Rejected:

- Copy of the old data: the server would have to switch within the window, with the risk of being locked out, and old peers and policies would come along
- PostgreSQL as the store: the pod could move to another node on its own, but the VPN would depend on PostgreSQL

### Protection of the NetBird dashboard

**CrowdSec is dropped** (operator, 2026-12-24): it evaluates visitor addresses, which is a privacy topic, and without it Traefik is not needed either. BunkerWeb and Coraza were checked and rejected as well: the first is a complete second ingress with database and Redis, the second costs about ten times the CPU and memory of the gateway according to Red Hat.

What is lost: known attack patterns against the dashboard and the API are no longer filtered, and attacking addresses are no longer banned. What protects them instead:

- The login of NetBird, with a second factor for every admin (**verify** what the built-in login offers)
- Only the paths NetBird needs are routed, the metrics and health ports stay inside the cluster
- NetBird updates are installed soon after the release, because nothing in front catches a known hole
- The dashboard and `/api` stay public (operator, 2026-12-24): if they were only reachable through NetBird, a broken NetBird would lock the operator out

`vpn.rjst.de` is added to the public Gateway, its certificate and `ingress-policy-public`.

Its requests are in the access log of the public gateway like those of every other public host (operator, 2026-12-24): attacks on the dashboard are visible in Grafana ("Public traffic"). The client addresses of the NetBird devices are therefore kept in Loki for 7 days.

### Object storage

RustFS holds the backups **and** the files of `er-launcher` and `er-launcher-dev`. It moves into the cluster as one replica with a `local-path` volume, pinned to one node. After step 7 of the migration that is another node than the NetBird server.

- Accepted (operator, 2026-12-24): while its node is down there are no backups and `er-launcher` has no file storage, as today when `docker01` is down
- The console moves to the internal gateway with the login of Keycloak
- `setup-rustfs.sh` becomes a Job that creates buckets, users and policies from `identities.json`
- Checked and not chosen: RustFS on several servers (its docs require at least four), Garage (made for three nodes, but three copies of everything and no login through Keycloak found)

### Backups

- RustFS is the first target, pCloud is the only copy outside the cluster
- `restic-backup` and `offsite-sync` become CronJobs
- **PostgreSQL is dumped every 6 hours** instead of once a night (operator, 2026-12-26), so at most 6 hours are lost when data is deleted by mistake: the replicas delete it at the same moment. The dumps of the last two days are all kept (`--keep-last 8`), without it `--keep-daily` would leave only one per day. The rest of the retention stays. `restic check` with its data sample stays nightly
- Not chosen for now: continuous archiving with the Barman plugin of CloudNativePG. It could restore any point in time, but needs one more component and a second way to restore. Look at it again if 6 hours are too much
- The offsite sync runs after every dump, so every 6 hours too. etcd snapshots go to the S3 as well, but not to pCloud: they contain every Kubernetes Secret in plain text, and after a total loss the cluster is rebuilt from Git and Vault
- The restore must work with **only** pCloud and the password manager. The rebuild itself is the first full test, repeated every quarter

### Repository

- The folders stay as they are, both clusters use `kubernetes/`. They follow different branches: `k8sdev01` stays on `master`, the new cluster follows `project/nodecw`. So a change for the new cluster does not touch the old one
- What must not be deployed (yet) is in `kubernetes/parked/<domain>/`. No Application reads this folder. A file moves to its place in `kubernetes/<domain>/` when its part is built
- `master` is merged into `project/nodecw` regularly, so changes made for the old cluster are not lost
- `project/nodecw` is merged into `master` only when `k8sdev01` is wiped (step 6). Merged earlier, a restarted `k8sdev01` would sync the new manifests and prune its own apps, and the way back would be gone
- `gitops-prod` is dropped. Taken over: the DNS failover (step 7) and the concept with the dedicated server and the VMs ([k3s-ha-cluster.md](k3s-ha-cluster.md))

### What the backups do not bring back

| Item | In the new cluster |
|---|---|
| Vault: address and token of the old cluster in `auth/kubernetes/config` (`disable_local_ca_jwt=true`) | written again after every restore, otherwise no app gets its secrets |
| Vault: Secret `vault-unsealer-config` | applied by hand with the unseal keys of the old Vault |
| Prometheus, Loki, Tempo | start empty, at most 7 days are lost |
| Maven and Tauri caches of the runners | fill up again |
| Spring apps, Developer Portal | deployed again by Forgejo Actions |
| Istio, Argo CD | installed by hand, as today |
| Anything created by hand | found by an inventory before the move |

### Join token

k3s nodes prove with a shared token that they belong to the cluster. Whoever has it can add a control plane node and read every Secret.

- Created once with `openssl rand -hex 32`, kept in the password manager and on each node in `/etc/rancher/k3s/cluster-token` (root only, mode 600). Placed by hand; Ansible only checks that the file exists
- Not in Git, and not in Vault: Vault runs inside the cluster that needs the token to start
- `nodecw02` and `nodecw03` get the long form from `/var/lib/rancher/k3s/server/token` of `nodecw01` (`K10<hash of the CA>::server:<token>`). With it a node checks that it really talks to `nodecw01`. With the short form it would trust any server that answers, and the nodes share their network with other customers
- Port 6443 is only reachable through the tunnel, so a leaked token alone is not enough from outside
- It is also needed to restore an etcd snapshot. Leaked: `k3s token rotate`, then replace the file on every node
- Pure workers get their own `agent-token` later, which cannot add a control plane node

### Both clusters at the same time

Until the move the new cluster only works on copies:

- Its CronJobs for backups, the offsite sync and Renovate are suspended, it never writes to the old S3 or to pCloud
- Its databases are its own, loaded from dumps. Nothing in it connects to `docker01`
- Its NetBird server is the new one (`vpn.rjst.de`). The NetBird operator of the new cluster only talks to this one, never to `proxy.rjst.de`. `nodecw01` never joins the old network
- No Spring app of `prod` is started before the move, it could send mails or call other services
- Alerts of the new cluster do not go to Discord

## Migration

1. **Prepare:** full backup of both servers with a frozen copy in pCloud, order the third Colossus, measure its disk, test the restore of every repository from pCloud, make the inventory
2. **`nodecw01`:** new cluster with one node, follows the branch `project/nodecw`
3. **Build** the platform there: Vault, PostgreSQL with the database Job, RustFS, backup CronJobs, the new NetBird server, Keycloak, Forgejo, monitoring. One device of the operator joins the new NetBird, the others follow until step 5
4. **Rehearse** the whole move with real backups, at least twice, until it runs from the written steps without improvising. The second run is timed
5. **Move** in one window: stop the apps on the old servers, last backup, restore, public DNS records, start the Spring apps, switch on the CronJobs. The old servers are stopped, not deleted. Observe for a few days
6. **Three members:** last restore test from pCloud, then reinstall `k8sdev01` as `nodecw02` and `docker01` as `nodecw03`, directly one after the other, because with two members etcd needs both. Observe etcd for two weeks. If it stays unstable: Plan B
7. **Spread** PostgreSQL, Vault, gateways, Prometheus and the Spring apps, switch on the DNS failover for `rjst.de` and `rt-games.de`, then switch off each node once and measure from outside how long each public address is gone
8. **Clean up:** `docker/`, the roles and scripts for Docker and `docker01`, docs, archive of `gitops-prod`

Never run two instances against one database or one restic repository.

## Risks

- Between steps 5 and 6 `nodecw01` carries everything alone, without HA
- Whether three etcd members run stably on these disks is only known after step 6, when the old servers are gone. Then only Plan B is left
- Something that is in no backup and in no inventory is lost when the old servers are wiped
- The move is one long outage of the apps. NetBird is not part of it: both servers run, SSH over the public IP is the second way in
- A device that was forgotten still reaches the old network only. The inventory lists all peers and users

## Rollback

- Before step 5: throw the new cluster away, nothing else has changed
- Step 5 and the days after: stop the new cluster, start the old servers, set the DNS records back, connect the devices to `proxy.rjst.de` again. Data written since the move is lost, so the decision is made within the window if possible
- After step 6: restore from the backups

## Open questions

1. Date of the window for step 5. Its length comes from the timed rehearsal
