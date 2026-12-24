# Concept: three-node k3s cluster without Docker

Status: approved (2026-12-24). Nothing is implemented yet. It replaces the plan of the repo `gitops-prod` (kept as [k3s-ha-cluster.md](k3s-ha-cluster.md)) and the proposal [podman-rootless.md](podman-rootless.md). Items marked **verify** have not been tested.

## Context

- `k8sdev01` is a single k3s node: a reboot or a failure stops every app
- `docker01` runs PostgreSQL, the NetBird server, RustFS, the backups and Valheim. It is a second platform with its own deploy path, and a second single point of failure: Keycloak, Forgejo and the Spring apps need its database
- Both servers were upgraded to the ZAP plan Colossus. A third Colossus will be ordered at the same location

## Goals

- One platform: everything runs in the k3s cluster, no Docker and no Podman on any host
- The loss of any **one** node does not stop everything: Spring apps, Vault, Keycloak, PostgreSQL and the public access keep working or come back on their own
- Databases and logins stay declared in `databases/postgresql.yaml`

## Non-goals

- High availability of every app. Forgejo, the NetBird server, RustFS, Loki, Tempo and Valheim may be down until their node is back
- Replicated storage (Longhorn)
- Protection against an outage of the whole ZAP location: then only the copy in pCloud is left

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Servers | exactly three Colossus, no server outside the cluster | one platform |
| Names | `nodecw01`, `nodecw02`, `nodecw03` (`cw` = control plane and worker), later pure workers `nodew01` | names show the role |
| Build | **extend the existing cluster** `k8sdev01` by two nodes | its apps and data stay where they are, only `docker01` is moved |
| Node network | WireGuard built into k3s (`flannel-backend: wireguard-native`) over the public IPs | the cluster must not depend on NetBird, which runs inside it |
| Public access | three A records per host plus the DNS failover of `gitops-prod` (finished with tests, taken over) | ZAP has no floating IP and no load balancer |
| Storage | `local-path` only | Forgejo does not need HA, and Longhorn would add write load to slow disks |
| PostgreSQL | CloudNativePG, three instances | failover included, `pg_partman` as an official image, CNCF incubating project |
| Databases and logins | own Job with `databases/postgresql.yaml` | keeps the role model, `removed:` and the passwords in Vault |
| Prometheus | two instances on different nodes | alerts still work when one node is lost |
| NetBird server | stays on SQLite, one replica on a fixed node | the smallest change, and NetBird does not depend on PostgreSQL |
| Object storage | RustFS stays, one replica | no change of the software; an outage of its node is accepted |
| Dropped | Arcane, cAdvisor, Docker, Podman, NetBird reverse proxy, Traefik, CrowdSec | not needed any more; CrowdSec also for privacy reasons |

## Approaches considered

| Approach | Trade-off | Result |
|---|---|---|
| **Extend `k8sdev01` by two nodes, everything inside** | no move of its apps; needs one change of the node address with an etcd reset; NetBird and the local backups share the fate of the cluster | chosen |
| New cluster, moved step by step | clean start, but every app and its data must move and one node carries everything for a while | rejected |
| Cluster plus a small Podman host for NetBird and backups | independent of the cluster, but a second platform | rejected |

## Design

### Nodes and etcd

- All three nodes are k3s servers with embedded etcd and also run apps
- `node-ip` is the public IP. Today it is `10.254.0.1` on a dummy interface, which no other node can reach. The change is a known procedure with an etcd reset ([ansible.md](../ansible.md#change-the-node-address)), all apps are down for a few minutes. From then on a new public IP needs the same procedure
- UFW opens the cluster ports (6443, 2379-2380, 10250 TCP, 51820 UDP) only for the other two nodes. Public: 80 and 443 TCP, 3478 UDP (NetBird), 51821 UDP (NetBird client), 2456-2457 UDP (Valheim)
- The API server also needs both k3s ranges (10.42.0.0/16, 10.43.0.0/16) in UFW, as today
- **Emergency access without NetBird:** SSH with key only on the public IP, plus the ZAP console. Without it an outage of the cluster locks the operator out

The disks are the main risk: `fdatasync` p99 is 20 to 45 ms and stalls of up to 7.4 s were measured. All three nodes sit on the same Ceph storage, so a stall can hit them together.

| Measure | Value |
|---|---|
| etcd timers | `heartbeat-interval=1000`, `election-timeout=10000` (ms), above the longest measured stall |
| Leader election of the k3s components | 60/45/5 s, as on `k8sdev01` |
| Write load | no Longhorn, a limit for parallel CI jobs |
| Alerts | existing `K3sRestarted` and `EtcdDiskStalled`, new: leader changes, fewer than three etcd members |

**Plan B** if etcd stays unstable with three members: one server and two agents. Running apps survive the loss of an agent. While the server is down, running apps continue, but nothing is rescheduled.

### What happens when a node is lost

| App | Setup | Effect |
|---|---|---|
| Spring apps | two replicas, spread over nodes | keep answering |
| Public gateway | one per node (`hostPort` 80/443) | DNS failover removes the address |
| Internal gateway, `istiod`, CoreDNS, Vault injector, NetBird router | two replicas, spread | keep working |
| Vault | three Raft members, unsealed by `vault-unsealer` | keeps working |
| PostgreSQL | three instances | short interruption during the failover |
| RustFS | one replica, local disk | no backups, and `er-launcher` has no file storage until the node is back |
| Keycloak, Grafana | one replica, state in PostgreSQL or Git | restart on another node after a few minutes |
| NetBird server | one replica, SQLite on the local disk | direct connections stay up, no new ones until the node is back or the backup is restored on another node |
| Prometheus, Alertmanager | two instances each | alerts keep working, one Prometheus has a gap |
| Forgejo | one replica, local disk | no Git, CI or deployments until the node is back |
| Loki, Tempo, Valheim | one replica, local disk | down until the node is back |

- While Forgejo is down, a pod only starts on a node that already has its image
- All apps must fit on two nodes. Many requests are set to 0 today, so this is checked against measured usage, not requests
- An external watchdog (for example healthchecks.io) reports when the whole cluster is silent

### PostgreSQL and the database Job

- CloudNativePG cluster with PostgreSQL 18, anti-affinity over the nodes, metrics from its built-in exporter
- `pg_partman` as an extension image. There is no official image for `pg_cron`: `pg_partman_bgw` takes over the partition maintenance, so `audit_setup.sh` changes
- A Job runs `apply_declared.sh` after every change of `databases/postgresql.yaml` that reaches `master` (Argo CD hook). It replaces the timer `postgresql-apply`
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

- **The combined image as today** with SQLite and the same encryption key, as own manifests with one replica, not the chart. The data directory is copied, nothing is converted
- The pod is pinned to one node with a `local-path` volume. `proxy.rjst.de` has one A record, the address of that node, so 443 and STUN (3478/udp, `hostPort`) use the same address. The DNS failover does not touch this record
- 443 goes through the public Istio gateway. Traefik, CrowdSec, the socket proxy and the reverse proxy are dropped
- The built-in relay stays. Separate relays only if relayed connections turn out to matter
- Backup every night as a CronJob with a short stop. Today it only runs by hand and before upgrades. If the node is lost for longer: restore on another node, change the pinning and the A record
- The cluster must start without NetBird: images of the base components come from public registries
- **verify:** a test instance with a copy of the data and its own host name before the real move: login, P2P, relay, gRPC and WebSocket through Istio without short timeouts, a client restart while the server is down

Rejected: PostgreSQL as the store. The pod could then move to another node on its own, but it needs a conversion of the databases with `pgloader`, and the VPN would depend on PostgreSQL.

### Protection of the NetBird dashboard

**CrowdSec is dropped** (operator, 2026-12-24): it evaluates visitor addresses, which is a privacy topic, and without it Traefik is not needed either. BunkerWeb and Coraza were checked and rejected as well: the first is a complete second ingress with database and Redis, the second costs about ten times the CPU and memory of the gateway according to Red Hat.

What is lost: known attack patterns against the dashboard and the API are no longer filtered, and attacking addresses are no longer banned. What protects them instead:

- The login of NetBird, with a second factor for every admin (**verify** what the built-in login offers)
- Only the paths NetBird needs are routed, the metrics and health ports stay inside the cluster
- NetBird updates are installed soon after the release, because nothing in front catches a known hole
- The dashboard and `/api` stay public (operator, 2026-12-24): if they were only reachable through NetBird, a broken NetBird would lock the operator out

`proxy.rjst.de` is added to the public Gateway, its certificate and `ingress-policy-public`.

Its requests are in the access log of the public gateway like those of every other public host (operator, 2026-12-24): attacks on the dashboard are visible in Grafana ("Public traffic"). The client addresses of the NetBird devices are therefore kept in Loki for 7 days.

### Object storage

RustFS holds the backups **and** the files of `er-launcher` and `er-launcher-dev`. It moves into the cluster as one replica with a `local-path` volume, pinned to one node. Until step 7 of the migration that is `k8sdev01`, afterwards another node than the NetBird server.

- Accepted (operator, 2026-12-24): while its node is down there are no backups and `er-launcher` has no file storage, as today when `docker01` is down
- The console moves to the internal gateway with the login of Keycloak
- `setup-rustfs.sh` becomes a Job that creates buckets, users and policies from `identities.json`
- Checked and not chosen: RustFS on several servers (its docs require at least four), Garage (made for three nodes, but three copies of everything and no login through Keycloak found)

### Backups

- RustFS is the first target, pCloud is the only copy outside the cluster
- `restic-backup` and `offsite-sync` become CronJobs, `gameserver-backup` too
- The offsite sync runs more than once a day. etcd snapshots go to the S3 as well
- The restore must work with **only** pCloud and the password manager. This is tested before the extension and repeated every quarter

### Valheim

- One pod with `hostPort` 2456-2457 UDP, pinned to one node so that the address stays the same
- A small SFTP container in the same pod gives access to the files with SSH keys, reachable only through NetBird. It replaces the host users on `docker01`

### Repository

- All changes land in the existing folders of this repository. Every merge is live on the running cluster, so each step is its own small pull request
- `gitops-prod` is dropped. Taken over: `kubernetes/infra/dns-failover/` (with step 7 below) and the concept with the dedicated server and the VMs ([k3s-ha-cluster.md](k3s-ha-cluster.md))

## Migration

1. **Prepare:** order the third Colossus and measure its disk. Test a full restore from pCloud. Copy the etcd snapshots off the node
2. **Node address:** change `node-ip` of `k8sdev01` to the public IP (window of a few minutes)
3. **`nodecw02`** (new server) joins as an **agent**. With two etcd members the cluster would need both, which is less robust than one
4. **Move `docker01`** into the cluster: PostgreSQL, RustFS, backups, Valheim, the NetBird server last. Then stop it, do not delete it, and observe for a few days
5. **Three members:** reinstall `docker01` as server `nodecw03` and directly afterwards turn `nodecw02` from agent into server (remove, install again, join). Until then nothing with a single copy may live on `nodecw02`
6. **Observe etcd** for two weeks. If it stays unstable: Plan B, `nodecw02` and `nodecw03` become agents
7. **Spread** PostgreSQL, Vault, gateways and Prometheus, switch on the DNS failover, then switch off each node once as a test
8. **Rename:** a node cannot simply be renamed, its local volumes are bound to the name. `k8sdev01` leaves the cluster, is reinstalled and joins as `nodecw01`. RustFS and the NetBird server are moved to another node before. Forgejo comes back from its backup, Vault and PostgreSQL copy themselves, Prometheus, Loki and Tempo start empty

Never run two instances against one database or one restic repository.

## Risks

- Between steps 4 and 5 all data of `docker01` lives in a cluster without HA
- Step 2 resets the etcd membership of the live cluster. It was tested in a container, not on this host
- Step 8 is the only one that takes a healthy node away. It is also the proof that a node can be replaced
- A way back to `docker01` after step 4 loses the data written since the move
- During the NetBird move no new connections are possible for a while

## Rollback

- Step 2: restore the etcd snapshot taken before
- Step 3: remove the agent, nothing else changes
- Step 4: per app, stop it in the cluster and start it on `docker01` again
- After step 5: restore from the backups, `docker01` is gone. The cluster itself can go back to one server

## Open questions

1. Maintenance windows for steps 2, 4 and 8
