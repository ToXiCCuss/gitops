<!-- Copied from the repo gitops-prod on 2026-12-24 -->
> **Kept for reference, not the current plan.** The cluster is built as described in [k3s-three-nodes.md](k3s-three-nodes.md). Still of interest here: [Host layout after the move](#host-layout-after-the-move) (dedicated server with Proxmox and VMs), [Variant: three dedicated servers](#variant-three-dedicated-servers), [DNS failover](#dns-failover) and the disk measurements. Paths in this file refer to the repo `gitops-prod`, except where it names `gitops`.

# Concept: three-node k3s cluster for highly available Spring services

Status: draft, 2026-12-13. Nothing of this is implemented yet. The new cluster lives in this repo (`gitops-prod`); the current single-node cluster `k8sdev01` stays in the repo `gitops` until the move. Paths like `docs/setup.md` or `kube-vault.yaml` below refer to the `gitops` repo.

## Why

Today everything runs on the single k3s node `k8sdev01` (`gitops` repo, `docs/setup.md`). A reboot, a kernel update or a failure of that node stops every Spring service in `dev` and `prod` until the node is back. The goal is that the **Spring services** (deployed by Forgejo Actions with Helm) keep serving when any one node is lost or rebooted, without manual work.

## Goals

- Loss or reboot of any **one** of three nodes: the Spring services in `prod` keep answering, public (`*.cloud.rjst.de`) and internal (NetBird, `*.pcloud.rjst.de`)
- Rolling node maintenance (drain, reboot, next node) without downtime for the Spring services
- Pods without a volume (Keycloak, Argo CD, cert-manager, Valkey, gateways, operators) are rescheduled automatically onto a healthy node
- The control plane (API server, etcd) survives the loss of one node
- etcd snapshots leave the node (today they are local only and not backed up, `docs/ansible.md`)

## Non-goals

- **No replicated storage (no Longhorn).** Platform apps with a `local-path` volume stay bound to their node and are down until it returns: Forgejo, Prometheus, Grafana, Loki, Tempo. Accepted: while Forgejo (code, registry, pipelines) is down there are no new deployments; running Spring pods are not affected
- No high availability of `docker01` (PostgreSQL, NetBird server, RustFS S3). Spring services that use a database are only as available as `docker01`
- No zero downtime for apps with a single replica; they come back after the rescheduling delay
- No automatic DNS failover in the first step
- No automatic reboots (`kured` or similar)
- No protection against an outage of the whole location (see [Site outages](#site-outages))

## Anti-goals

- Cluster ports (etcd, API server, kubelet, pod network) reachable from anywhere but the other nodes, or cluster traffic unencrypted between the nodes
- A cluster that depends on the NetBird server: if `docker01` or a NetBird upgrade can break the etcd quorum, the cluster is less available than before
- Extra machinery for platform apps beyond what the Spring path needs

## Decisions so far

| Decision | Reason |
|---|---|
| Three nodes, built as a **new cluster**; `k8sdev01` is retired after the move | clean start: no inherited etcd, node address or flannel history, the HA setup is built in from the first day |
| **Stay on the vServers, no dedicated cluster** (decided 2026-12-14) | three dedicated servers are too expensive for the operator. The plan is again the three Colossus vServers with the longer etcd timers and the test phase, knowing from ZAP that Ceph has no p99 promise ([ZAP support answer](#zap-support-answer-2026-12-14)). A single dedicated server for databases and game servers may come later; it is not part of this cluster and is planned in `gitops` |
| **Three ZAP Colossus vServers with embedded etcd** (decided 2026-12-13) | the operator does not want the k3s infrastructure to depend on PostgreSQL (external datastore rejected); the Ceph storage misses the etcd guideline, so etcd runs with longer timers, close monitoring and a test phase ([topic 1](#1-etcd-and-disk)). ZAP Lifetime dedicated servers were the fallback but are too expensive (2026-12-14, [Hardware: ZAP Lifetime dedicated](#hardware-zap-lifetime-dedicated)). The vServers are bought as Lifetime (decided 2026-12-13), exact price see [open points](#open-points) |
| **Host layout after the move** (decided 2026-12-14) | one dedicated server with Proxmox VE (`fw01` firewall, DMZ with `web01` and `game01`, `db01` PostgreSQL internal), `docker01` becomes `podman01` (NetBird server), `k8sdev01` becomes `podman02` (monitoring, RustFS S3); Podman instead of Docker. See [Host layout after the move](#host-layout-after-the-move) |
| No Longhorn, HA only for the Spring path | operator's call; Spring services are stateless, their data is on `docker01` |
| All three nodes in **one** location | covers the loss of one node; a site outage is accepted ([Site outages](#site-outages)) |
| Repository of the new cluster | new repo `gitops-prod` (decided 2026-12-13); `gitops` keeps `k8sdev01` until the move |

## Constraints (research)

| Topic | Finding | Consequence |
|---|---|---|
| Server | ZAP vServer "Colossus": 16 vCPU, 64 GB RAM, 640 GB NVMe, roughly €51 to €63 per 30 days per server (shop price is authoritative) | about €150 to €190 per month for three, plus `k8sdev01` until it is retired |
| Disk | NVMe on ZAP's Ceph cluster (network storage) | p99 20 to 29 ms on `docker01` (the only valid vServer measurement; 0.38 ms of the 4 core vServer was probably with `nobarrier`): fails etcd unless a Colossus measures better ([topic 1](#1-etcd-and-disk)) |
| Network | 1 Gbit/s uplink; **no private network** between vServers, ZAP suggests firewall rules per IP | nodes talk over their public IPs, encrypted, ports open only for the other nodes ([topic 2](#2-node-network)) |
| IPs | **no floating IP**, fixed public IP per vServer | public entry must work with several IPs ([topic 4](#4-public-ingress)) |
| Location | chosen per server | all three in the **same** location |
| k3s | HA with embedded etcd needs an odd number of servers; three tolerate one failure; slow disks are the known problem | three servers, all with etcd |

These findings shape the chosen vServer design. Network and IP constraints (no private network, no floating IP) are assumed to hold for ZAP's dedicated servers as well; ZAP offers neither PLP disks nor a private network (operator, 2026-12-13).

### Hardware: ZAP Lifetime dedicated

ZAP does not take own hardware into its data center; instead it sells dedicated servers as "Lifetime": paid once, operated by ZAP (research 2026-12-13, `zap-hosting.com/en/lifetime`, help article "Rent or Lifetime"):

| Item | Price | Note |
|---|---|---|
| Dedicated server, one-time | **from €1,664.30** per server, depends on the hardware | the hardware lines are the same as for rent (Entry Xeon E5 v4 with SATA SSD, Pro Xeon Gold/Platinum with NVMe, Performance Ryzen 9700X/9950X with NVMe); which configuration the entry price buys is not stated |
| Dedicated Lifetime Slot | **€9.90 per 30 days per server** | not part of any ZapX Pass tier |
| ZapX Pass (required to run Lifetime servers) | Plus €4.99 per 30 days (€3.74 on a 365 day term) | the cheapest tier is enough for dedicated servers, they need their own slots anyway |

Base prices per CPU from the configurator (`/en/shop/dedicated`, Frankfurt/Eygelshoven, 2026-12-13; RAM, disks and their surcharges only appear after choosing a CPU and are **not** included):

| CPU (year) | Cores/threads | Rent per 30 days | Lifetime once | Lifetime / rent |
|---|---|---|---|---|
| Xeon E5-2640 v4 (2016) | 10/20 | €92.99 | €1,664.30 | 17.9 months |
| Xeon E5-2680 v4 (2016) | 14/28 | €98.99 | €1,951.30 | 19.7 months |
| Xeon Gold 6142 (2017) | 16/32 | €163.99 | €2,656.30 | 16.2 months |
| Ryzen 7 9700X (2024) | 8/16 | €192.99 | €3,227.88 | 16.7 months |
| Ryzen 9 9950X (2024) | 16/32 | €207.99 | €3,467.88 | 16.7 months |

Value check (market prices are rough estimates, to verify): a used server with one E5-2640 v4 and DDR4 ECC sells for a few hundred euros, a new 1U AM5 server with a 9950X, 64 GB and NVMe for roughly €2,000 to €2,500. So the Xeon E5 Lifetime price is about five times the hardware value, the Ryzen price about 1.5 times; the rest pays for hosting without a monthly fee beyond the slot. As a hosting deal it pays off after about 17 months compared to renting from ZAP, as long as the server keeps running; the open question on part replacement decides whether old hardware is a risk.

Rough total for three servers: from about **€5,000 once** plus about **€33 to €35 per month** (3 slots plus Pass). For comparison: renting three of the cheapest ZAP dedicated servers is from about €280 per month, three Hetzner auction servers about €140 to €260 per month.

Risks and gaps:

- **Pass ends, server stops**: without an active Pass the server is locked; a locked dedicated server's hardware "may be released and all drives erased" after 14 days. Payment of Pass and slots must never lapse
- **Hardware failure**: for rented servers ZAP replaces faulty parts; for Lifetime servers the pages say nothing, and dedicated Lifetime servers "stay on their machine". Must be confirmed in writing before buying
- **Disks**: no PLP. That is acceptable **with barriers on** (consumer drives honor the flush, only slower); `nobarrier` stays forbidden because of the site outages without clean shutdown. The ZAP dedicated server of the `linux-tools` report reached QD1 `fdatasync` 5.27 MiB/s with barriers, about 0.74 ms per write: far better than the vServer storage, within the etcd guideline on average; p99 still to measure ([topic 1](#1-etcd-and-disk))
- **CPU age**: the Entry line (Xeon E5 v4, about 2016) is slow per core; Spring start times grow. Power costs are ZAP's, so efficiency does not matter for the monthly price
- **ECC**: not stated for the dedicated lines
- **No private network, no movable IP**: the design for public IPs ([topic 2](#2-node-network)) and three DNS records ([topic 4](#4-public-ingress)) stays

Requirements for the three servers:

| Part | Requirement | Why |
|---|---|---|
| Disk | two SSDs as mirror (software RAID if ZAP has no hardware RAID), barriers on | a dead disk must not take the node down; real flushes for etcd and power loss |
| CPU, RAM | each node 16 cores and 64 GB, or N+1 with smaller nodes: all requests must fit on two nodes | one node may fail |
| Location | all three in Eygelshoven (or all in Frankfurt) | low etcd latency |
| Remote access | iLO/IPMI (included on the rental lines, "depending on hardware") | reinstall without support ticket |

Questions to ZAP before buying:

1. Which hardware (CPU, RAM, ECC, disk model and count) does each Lifetime price buy
2. Who pays for and how fast are faulty parts replaced on a Lifetime dedicated server, and what happens when the machine reaches end of life
3. Do all three servers end up in the same location, and what is the round trip time between them
4. Additional IPv4 addresses: price, and can an IP move between own servers
5. Is iLO/IPMI included for Lifetime dedicated servers
6. Is there a test or return period (to run the disk benchmark before keeping the servers)

### Site outages

`linux-tools/result.md` records two outages at ZAP in Eygelshoven (2026-10-25 about 12 minutes, 2026-12-10 about 4 hours 10 minutes), where servers went offline without a clean shutdown. Three nodes in one location protect against the loss of a node (host failure, reboot, update), **not** against such a site outage: then all three are down together. Nodes in different locations would cover it, at the cost of higher etcd latency between them.

Decision (2026-12-13): **one location**. The frequent case is the loss of one node (own reboots and updates, a host failure), which this covers; several locations would add latency and network effort while `docker01` with the databases stays a single point of failure anyway.

## Topics

Each topic: what has to be solved, the proposal, and what is still open. Status: **proposed** (my call, to be confirmed) or **open** (needs a decision or a measurement).

### 1. etcd and disk

Status: **decided: etcd on the Colossus Ceph storage with mitigations** (see [Decision](#decision-etcd-on-vserver-storage) at the end of this topic); remains the biggest risk of the plan

- etcd writes every change with `fdatasync`; the guideline is p99 below 10 ms, ideally below 2 ms
- Existing measurement (repo `linux-tools`, `result.md`, 2026-12-10) on a **ZAP vServer with 4 cores**: fio QD1 `fdatasync` 4k **avg 0.38 ms** (9.34 MiB/s). That is far below the guideline. The 5.02 ms "fsync latency" in the same report comes from the DB load test (4 jobs, QD32, `randrw`, `fsync=1`) and says nothing about etcd
- For comparison: Hetzner Cloud 0.68 to 0.75 ms, Hetzner dedicated 0.02 ms (same report)
- Own measurement 2026-12-13 on `docker01` (KVM vServer, 8 vCPU, QEMU disk, ext4 with barriers, low load), fio `--ioengine=sync --fdatasync=1`:

  | Test | IOPS | `fdatasync` avg | p50 | p99 | p99.9 | max |
  |---|---|---|---|---|---|---|
  | etcd reference (`bs=2300`, 22 MiB) | 329 | 3.0 ms | 2.4 ms | **20 ms** | 63 ms | 287 ms |
  | 4k QD1, 60 s | 225 | 4.4 ms | 4 ms | **29 ms** | 86 ms | 300 ms |

  **`docker01` fails the etcd guideline** (p99 above 10 ms) and is about ten times slower than the 4 core vServer of the report
- The 0.38 ms of the 4 core vServer is **probably not valid**: according to the operator `nobarrier` was most likely active there, so `fdatasync` returned without a real flush. The only valid vServer measurement is the one on `docker01`
- Consequence: with what is known, ZAP vServer storage does **not** meet the etcd guideline. Whether a Colossus is different can only be shown by a measurement on it (with barriers)
- Own measurement 2026-12-13 on a **ZAP Colossus** (KVM, 16 vCPU Xeon Gold 6252, 62 GB, 640 GB QEMU disk, Debian 13, ext4 with barriers, idle, same tests as on `docker01`):

  | Test | IOPS | `fdatasync` avg | p50 | p99 | p99.9 | max |
  |---|---|---|---|---|---|---|
  | etcd reference (`bs=2300`, 22 MiB) | 290 | 3.3 ms | 2.5 ms | **23 ms** | 82 ms | 204 ms |
  | 4k QD1, 60 s | 228 | 4.3 ms | 4 ms | **31 ms** | 94 ms | 246 ms |

  Same picture as `docker01`: **the Colossus fails the etcd guideline**; the larger plan sits on the same storage.

  ZAP's disk cache mode (help article "vServer Festplatten-Cache-Modus"): vServers sit either on local NVMe or on Ceph; mode "Standard" honors flushes in both cases, "Datenbank-optimiert" is meant to help databases on local NVMe and to slow down Ceph. Re-test with "Datenbank-optimiert": etcd reference avg 4.3 ms / p99 **27 ms**, 4k QD1 avg 6.3 ms / p99 **43 ms**, 1 MiB sequential write 90 MiB/s. Worse than "Standard", as the article predicts for Ceph: the Colossus is on Ceph. A third run after another panel restart: etcd reference p99 31 ms, 4k QD1 p99 45 ms. Across all runs the p99 lies between 23 and 45 ms; the cache mode makes no useful difference. A vServer on local NVMe could behave differently; whether ZAP can place one there is a question to support. `linux-tools` script, profile `k8s`, on the same server: QD1 `fdatasync` (libaio, direct) avg 3.95 ms; CPU single-core 322 events/s and multi-core 4,885 events/s with `--cpu-max-prime=20000` (not comparable with the `result.md` CPU figures if those used another prime limit); network 1 Gbit/s up and down. Round trip to `docker01` (public IP): min 0.37 ms, avg 2.0 ms, max 9.3 ms, so both are in the same location, with jitter
- ZAP **dedicated** with local consumer NVMe (Crucial P5 Plus, no PLP), barriers on, same report ("before" column): QD1 `fdatasync` 5.27 MiB/s, about **0.74 ms** per write on average. Fits etcd on average; the 26 ms "fsync latency" of that column is again the QD32 load test. p99 not measured: the operator plans a new benchmark (this is the measurement that decides now)
- Still open, on one Colossus before ordering all three:
  - p99 instead of the average (fio prints the sync percentiles; Ceph can have tail latency from other tenants), ideally over a longer run or several times a day
  - the larger plan may sit on other hosts than the 4 core plan
  - round trip time between two vServers in the same location (the report measured only towards an internet test server: 4.7 ms with 2.5 ms jitter, not node to node)
- Side note from the same report: single-core CPU of the 4 core vServer is about half of the ZAP dedicated server (1,298 vs 2,660 events/s); relevant for Spring start times, not for HA
- Snapshots: k3s `etcd-s3` to RustFS on `docker01` (own bucket and identity), reachable over NetBird; restore tested once. The snapshot upload depends on `docker01`, etcd itself does not

#### ZAP support answer (2026-12-14)

- The Colossus is on Ceph. In Eygelshoven **all** vServers use the same three-way replicated Ceph storage on NVMe SSDs; local NVMe in the host does not exist there, not even for a surcharge, and there is no other Ceph cluster to move to
- No guaranteed p99 for `fsync`. Average write latency is a few milliseconds; outliers above 10 ms and occasionally in the hundreds of milliseconds are normal. A p99 below 10 ms cannot be promised on Ceph
- vServers with local storage exist only in Ashburn, Dallas and Los Angeles, without choice of host and without a promise that three vServers stay on three different hosts. Not usable: far from `docker01` (databases, NetBird) and the users, and one host failure could take two etcd members
- For real separation on separate hardware ZAP points to three dedicated servers; local NVMe on the Ryzen models
- Consequence: the vServer variant depends entirely on the longer etcd timers absorbing the outliers; the test phase decides. Upside of Ceph: a disk or host failure does not lose the node's volumes (three replicas)

#### Decision: etcd on vServer storage

Alternatives considered:

| Option | Trade-off | Decision |
|---|---|---|
| **Embedded etcd on the Colossus, with longer timers** | no dependency outside the three nodes; measured p99 23 to 45 ms, max about 300 ms, above the 10 ms guideline but below the default election timeout of 1 s | **chosen** |
| k3s with PostgreSQL on `docker01` as datastore (Kine) | no quorum, slow flushes only slow down writes; but the k3s control plane would depend on PostgreSQL and `docker01` | rejected by the operator: the k3s infrastructure must not depend on PostgreSQL |
| ZAP dedicated servers (local NVMe, about 0.74 ms average with barriers) | meets the guideline on average, but about €5,000 to €10,000 one-time for Lifetime or from €280 per month rented | too expensive for the operator (2026-12-14); only an option again if the test phase fails |

Mitigations (proposal):

- Timers via k3s `etcd-arg`: `heartbeat-interval=500` and `election-timeout=5000` (ms) instead of 100 and 1000. A flush stall of up to several seconds then causes no leader election. Price: a real node loss is detected after up to 5 s instead of 1 s, irrelevant next to the about 40 s until the node is `NotReady`
- Less write load on etcd: keep the number of Kubernetes events low (API server `event-ttl`, default 1 h, stays or goes down), no controllers that write status every few seconds
- Alerts (Prometheus already scrapes etcd metrics, `etcd-expose-metrics: true`): `etcd_server_leader_changes_seen_total` increases, `etcd_disk_wal_fsync_duration_seconds` p99 above 100 ms for 10 minutes, `etcd_server_has_leader` 0, API server request latency
- Regular defragmentation is done by k3s; database size stays far below the default quota

Test phase before the move (acceptance):

- Build the three-node cluster on the Colossus servers and let it run at least two weeks with a realistic load (a copy of the platform apps, Spring services in `dev`)
- Pass: at most a few leader changes per week, no API server timeouts seen by Argo CD or kubectl, rolling reboot of all three nodes works
- Fail: do not migrate production; `k8sdev01` keeps running and the options are weighed again (dedicated servers are too expensive as of 2026-12-14, PostgreSQL as datastore was rejected). The configuration (Ansible, Argo CD) would stay the same on other hardware

### 2. Node network

Status: proposed (revised 2026-12-13 after research: the own mesh was dropped)

| Option | Trade-off |
|---|---|
| **k3s on the public IPs, flannel `wireguard-native`, cluster ports open only for the other two nodes** | standard k3s setup without own parts: pod traffic is WireGuard encrypted by flannel, etcd peers use mutual TLS, API server and kubelet use TLS with authentication; the same backend as on `k8sdev01` today (`flannel-backend: wireguard-native`) |
| Own WireGuard mesh, k3s and flannel `vxlan` on top | private node addresses, but own Ansible role and keys, and known pitfalls: flannel picks the source address of the default route instead of the mesh interface (flannel issue 2141), MTU blackholes with VXLAN inside WireGuard (pings work, larger responses hang), `AllowedIPs` must cover pod and service ranges. Much effort for little gain over the option above |
| NetBird as node network | already there, but etcd would depend on the NetBird server (connections already drop during a NetBird upgrade, `docs/ansible.md`); anti-goal |

- `node-ip` = the public IP of each vServer (ZAP IPs are fixed). No `node-external-ip` or `flannel-external-ip` needed, there is no internal address
- The k3s docs call embedded etcd across networks unsupported and want servers in one location reaching each other directly; here all three are in one location and reach each other directly over their only address, so this is an ordinary HA cluster whose node addresses happen to be public
- UFW (k3s port list, `docs.k3s.io/installation/requirements`): from the two other nodes only `6443/tcp` (API, supervisor), `2379-2380/tcp` (etcd), `10250/tcp` (kubelet), `51820/udp` (flannel WireGuard); from everyone `80/tcp`, `443/tcp`, NetBird `51821/udp`; everything else closed. This also keeps the metrics ports closed that the current `k3s_config` binds to `0.0.0.0` (controller manager, scheduler, kube-proxy, etcd metrics 2381); Prometheus reaches them from inside the cluster
- Pod and service ranges allowed as today (`10.42.0.0/16`, `10.43.0.0/16`)
- If ZAP has a firewall in front of the vServers: the same rules there
- The cluster join token is a secret: placed on each new host by hand, like the NetBird setup key

### 3. Control plane

Status: proposed

- All three nodes are k3s **servers** with embedded etcd and run workloads (no dedicated control plane at this size)
- First server with `cluster-init`, the others join over its address; `tls-san` with the addresses of all three nodes
- `kubectl` access stays on the NetBird API proxy; it must keep working when the node it points to is down (proposal: proxy to the in-cluster Service `kubernetes`, not to one node; to check against the current setup)
- Capacity rule N+1: all resource requests must fit on **two** nodes (32 vCPU, 128 GB); today everything fits on one 64 GB node

### 4. Public ingress

Status: proposed, with an open follow-up

- Public `istio-ingressgateway` on **every** node: three replicas, one per node (anti-affinity on `kubernetes.io/hostname`), `hostPort` 80/443 as today so the real client address stays visible; rollout `maxUnavailable: 1`, `maxSurge: 0`; PodDisruptionBudget `maxUnavailable: 1`
- DNS at Hetzner: each public name (`*.cloud.rjst.de`, `rjst.de`, `www.rjst.de`) gets **three A records**, TTL 60 to 300 s
- On a node loss browsers try the next address, visitors see a short delay; clients that use only the first address fail until the record is removed by hand
- Automatic DNS failover: built, see below; it can be switched on after running with plain multi-A for a while

#### DNS failover

Hetzner DNS has no health checks, and ZAP has no floating IP or load balancer, so a small job keeps only healthy node addresses in the A records.

- **Where it runs:** a Deployment with one replica in the cluster, a check every 30 s. A `CronJob` was dropped: every run would create a Job and a Pod in etcd, and the health streaks would need a store; the loop keeps them in memory and writes nothing to the cluster. Tolerations of 20 s for `not-ready`/`unreachable` move the pod off a lost node quickly (default 300 s). It needs no docker01 and no outside monitor. It cannot help in a site outage, but then all three nodes are down anyway (accepted, see [Site outages](#site-outages))
- **Check:** for each node `curl --resolve <health host>:443:<node IP> https://<health host>/` against a fixed health route on the public gateway (for example a VirtualService that returns 200 without a backend, so a down Spring app does not count as a down node). A node is unhealthy after 2 failed checks in a row and healthy again after 3 good checks in a row; after a restart a node counts as healthy if it is in the record `*.cloud`, so the records do not flap
- **Update:** the Hetzner Cloud DNS API (`api.hetzner.cloud/v1/zones/<zone>/rrsets/<name>/A`) sets the A record set of each public name (`*.cloud`, `@`, `www`) to the healthy addresses, only when the set changes. TTL 60 s
- **Safety rules:** never write an empty set (if no node passes, the check itself is suspect: leave the records as they are and alert); remove at most one address per run; the node list is fixed in Git (three public IPs), the job never adds an address that is not in it
- **Token:** its own Hetzner Cloud API token with DNS write access, in Vault, rendered as Secret by the Argo CD Vault plugin like the other platform secrets; not the cert-manager token, so each can be rotated on its own. The Hetzner token is project-wide, so the job's project should hold only the DNS zone
- **Alerts:** a Prometheus alert when an address was removed, when the job has not succeeded for 5 minutes, and when the set has fewer than three addresses for more than 30 minutes
- **Effect:** a lost node leaves DNS after about 1 minute (2 checks 30 s apart) plus the TTL of cached answers (60 s, some resolvers keep longer). Until then browsers fall back to the next address on their own; clients that try only the first address fail for that time
- **Implementation:** `kubernetes/infra/dns-failover/` (Python with the standard library only, in the official `python` Alpine image, shipped as ConfigMap; unit tests next to it; operation in its README). Not chosen: `external-dns` (no health checks), `k8gb` (built for several clusters), a paid external load balancer (monthly cost, and a new single point of failure unless it is itself redundant)

### 5. Internal access (NetBird)

Status: proposed

- NetBird routing peers: at least two replicas on different nodes
- Internal gateway: two replicas, anti-affinity, PodDisruptionBudget
- While both clusters exist: the new cluster's operator uses its own groups and resource names in the NetBird account, so the two operators do not overwrite each other

### 6. What a rescheduled Spring pod needs

Status: proposed

| Part | Today | Plan |
|---|---|---|
| Sidecar injection (`istiod`) | one pod; while it is down no new pod starts in injected namespaces | two replicas, anti-affinity, PDB |
| DNS (CoreDNS) | one pod, k3s add-on | two replicas on different nodes, see [CoreDNS](#coredns-with-two-replicas) |
| Image (Forgejo) | one instance with volumes | stays single; with replicas on several nodes a node loss mostly needs no pull. While Forgejo is down a pod on a node without the image cannot start (accepted) |
| Secrets (Vault) | one Raft replica; every Spring pod gets its secrets from the **Vault Agent Injector** at start (init container, `agent-init-first`, `spring-boot-chart` `deployment.yaml`) | **three Raft replicas**, one per node, each on its own `local-path` volume; Raft replicates itself. `vault-unsealer` must unseal all three |
| Injector webhook (`vault-agent-injector`) | one pod; the chart imports the secrets file as `optional:`, so a pod created while the injector is down starts **without** secrets and fails at start | two replicas, anti-affinity, PDB (`kube-vault.yaml`, `injector.replicas`) |
| Name `docker01.server.lan` (databases) | CoreDNS forwards `server.lan` to the NetBird resolver of **one** node, hard-coded `100.67.2.1` of `k8sdev01` (`kube-coredns-custom.yaml`) | forward to the NetBird IPs of all three nodes (`forward . <ip1> <ip2> <ip3>`, CoreDNS skips a dead upstream) |
| Route to `docker01` | pods reach it through the NetBird tunnel of their node | every node is a NetBird peer with the same policy (as today, the database path depends on the NetBird clients of the nodes, not on the cluster network) |
| Login (Keycloak) | one pod, no volume, DB on `docker01` | stays one pod (never two instances against one DB); rescheduled automatically, SSO logins pause meanwhile |
| Database | PostgreSQL on `docker01` | unchanged (non-goal) |

#### CoreDNS with two replicas

Research 2026-12-13, k3s manifest `manifests/coredns.yaml` (branch `master`):

- The Deployment sets **no** `spec.replicas`; a k3s maintainer confirms that a changed replica count therefore survives a restart (k3s issue 1606). There are contrary reports from older versions, so check it once on the pinned version
- It already has `topologySpreadConstraints` on `kubernetes.io/hostname` with `DoNotSchedule`: two replicas always land on two nodes
- No PodDisruptionBudget
- `coredns-custom` stays imported (`*.override`, `*.server`), so `kube-coredns-custom.yaml` keeps working

| Option | Trade-off |
|---|---|
| **Keep the k3s add-on; a `HorizontalPodAutoscaler` with `minReplicas: 2` and a PDB `maxUnavailable: 1` from Git (`infra/kubectl`)** | small, GitOps; k3s does not fight it because its manifest has no replica count; k3s keeps updating CoreDNS with each k3s version. Needs the metrics-server, which k3s ships |
| Disable the add-on (`disable: coredns`) and run the CoreDNS chart via Argo CD | fully in Git with Renovate, but a fresh cluster has no DNS until Argo CD has synced, and Argo CD needs DNS to reach GitHub: bootstrap deadlock. Also the service IP `10.43.0.10` and the k3s extras (`NodeHosts`, custom import) must be rebuilt |
| `.skip` file for the k3s manifest plus an own copy placed by Ansible | no deadlock, but the CoreDNS version is no longer updated with k3s; every k3s upgrade needs a manual diff |

Proposal: first option. `kubectl scale` by hand is out (GitOps); the HPA is the declarative way to own the replica count without touching the add-on.

Settled (2026-12-13, read from `spring-boot-chart`): Spring pods need Vault and its injector at every start. Running pods keep their rendered file when Vault is down; new or rescheduled pods do not start without Vault. So Vault (three replicas) and the injector (two replicas) are on the Spring path.

### 7. Spring services (chart and values)

Status: proposed; the changes live in `spring-boot-chart`

What the chart already has (read 2026-12-13, commit `a87db05`):

- `replicaCount: 2` by default; no app in `kubernetes-values` overrides it, so all services run two replicas in `dev` and `prod` today
- `topologySpread` (hostname, `maxSkew: 1`, `ScheduleAnyway`) and `podDisruptionBudget` (`maxUnavailable: 1`) exist but are **off** by default, on purpose for the single node (chart `AGENTS.md`: a PDB would block a drain forever there)
- readiness, liveness and startup probes on the management port
- `pullPolicy: IfNotPresent`: a pod start on a node that already has the image needs no registry

Changes for the new cluster:

- Switch `topologySpread` and `podDisruptionBudget` on by default (only once the chart deploys to the three-node cluster; on `k8sdev01` the PDB would block drains)
- `whenUnsatisfiable: DoNotSchedule` together with `nodeTaintsPolicy: Honor`: both replicas never land on one node, and a dead (tainted) node does not block the replacement. With `ScheduleAnyway` both replicas can end up on the same node, which defeats the goal
- Update the single-node note in the chart's `AGENTS.md`
- Optional: shorter `tolerationSeconds` for `node.kubernetes.io/unreachable` and `not-ready` (default 300 s)
- Timing on a node loss: the node is `NotReady` after about 40 to 50 s, its pods leave the endpoints and traffic goes to the other replicas; replacements start after `tolerationSeconds`. With two replicas that is about a minute of partly failing requests, not an outage

### 8. Platform apps with volumes

Status: proposed

- Stay on `local-path`, bound to the node where they first start (`WaitForFirstConsumer`); they spread over the nodes by themselves
- Data for the new cluster: Vault from its Raft snapshot (`scripts/vault/vault_restore.sh`), Forgejo with its registry from restic (`forgejo-restore`); Prometheus, Loki and Tempo start empty (7 day retention, not backed up today)

### 9. Monitoring and operations

Status: proposed

- `node_exporter` and `node-pvc-usage.timer` on all nodes; volume dashboard per node
- Alerts: node `NotReady`, etcd members fewer than three, etcd fsync p99 above 10 ms, Spring service with all replicas on one node
- Updates stay unattended without reboot; reboot one node at a time: `kubectl drain`, reboot, `uncordon`, check, next node
- Later the monitoring stack leaves the cluster for `podman02`; only Alloy stays ([Host layout after the move](#host-layout-after-the-move))

### 10. Move from `k8sdev01`

Status: proposed; gates prepared in the repo (`docs/setup.md`, "Move gates")

The new cluster can be built and tested in parallel. Some things exist only once outside the cluster and must never be driven by both clusters at the same time:

| Shared thing | Rule while both clusters run |
|---|---|
| Databases of Keycloak and Forgejo on `docker01` | never two instances against one database: the new cluster uses the test databases `keycloak_test`, `forgejo_test` until the move (`MOVE-GATE` in the manifests, `docs/setup.md`). Found while preparing the repo: not only Keycloak, Forgejo shares a database on `docker01` too |
| NetBird account | own groups and resource names for the new cluster's operator |
| restic repositories and S3 identities | the new cluster writes no backups into the existing repositories before the move (`forgejo-backup` and `vault-backup` suspended) |
| Public DNS | stays on `k8sdev01` until the move |
| Spring services | Forgejo Actions deploys them into the new cluster at the move (they are not in Argo CD) |

The move itself is one planned window: stop the apps with data on `k8sdev01`, restore Vault and Forgejo, start Keycloak, deploy the Spring services, switch DNS. `k8sdev01` stays stopped for a few days as fallback (rollback: stop the new cluster's apps, start `k8sdev01`, DNS back).

## Host layout after the move

Status: decided 2026-12-14 (operator); planned in the repo `gitops`, this repo only follows the host names

Alternative without a dedicated server: [Variant: vServers only](#variant-vservers-only-no-dedicated-server).

| Today | After the move | Role |
|---|---|---|
| `docker01` (KVM vServer, 8 vCPU, 32 GB, 200 GB) | **`podman01`** | NetBird server and relay (`proxy.rjst.de`) |
| `k8sdev01` (16 cores, 64 GB, 300 GB) | **`podman02`** | monitoring (Prometheus, Alertmanager, Grafana, Loki, Tempo) and RustFS S3 (backups, etcd snapshots) |
| – | **`pve01`**, ZAP dedicated server (Ryzen 9 9950X, 64 GB DDR5, 2× 1 TB NVMe as ZFS mirror, 25 Gbit/s, 3 public IPv4) with Proxmox VE | IP 1: host, management only through NetBird, not behind `fw01`; bridges `vmbr0` (public), `vmbr1` (DMZ), `vmbr2` (internal) |
| – | VM **`fw01`** on `pve01` | firewall and router: Debian 13 with nftables, rules from Ansible; holds IP 2 and IP 3 on `vmbr0` (bridged, own /24 and gateway each, policy routing), routes and filters between WAN, DMZ and internal, outbound NAT for all VMs |
| – | VM **`db01`** on `pve01` | PostgreSQL with data checksums on (`initdb --data-checksums`, default since PostgreSQL 18; decided 2026-12-14 because the RAM has no ECC); internal zone (`vmbr2`), no public IP, outbound through `fw01`, reachable through NetBird |
| – | VM **`game01`** on `pve01` | DMZ (`vmbr1`): game servers, `fw01` forwards the game ports of IP 2 |
| – | VM **`web01`** on `pve01` | DMZ (`vmbr1`): reverse proxy for HTTP apps, `fw01` forwards 80/443 of IP 3 |
| – | `k8sprod01`-`03` | this cluster |

Decisions and reasons:

- **Podman instead of Docker** on all hosts, containers as **Quadlets** (systemd units rolled out by Ansible) instead of Compose. The NetBird server runs rootful (ports 80/443), monitoring and RustFS may run rootless
- **RustFS on `podman02`, not on `db01`**: backups (Forgejo, Vault, etcd snapshots, database dumps) must not sit on the same machine as the database. Offsite copy stays as today
- **Monitoring outside the cluster**: alerts still arrive when the cluster or `pve01` is down. Alloy stays in the cluster as the collector (pod discovery, kube-state-metrics, node_exporter scrapes) and pushes metrics (`remote_write`), logs and traces (OTLP) over NetBird to `podman02`. Alert rules and dashboards become files on `podman02` instead of `PrometheusRule` and ConfigMaps
- **DMZ with `fw01` (Debian + nftables)** (decided 2026-12-14): public services sit in a DMZ, the database in an internal zone, `fw01` decides what passes. WAN → DMZ: only 80/443 to `web01` and the game ports to `game01`; DMZ → internal: nothing by default, single exceptions such as `web01` → `db01:5432` only when an app needs it; WAN → internal: nothing. Debian with nftables instead of VyOS (LTS images only with a subscription) or OPNsense (GUI and XML, poor fit for GitOps): same tools as the other hosts, rules as one file in Git, security updates through Debian. Rules are checked with `nft -c` before loading, and a timer restores the previous rules unless the new ones are confirmed, so a bad rollout cannot lock out the VMs. Logs go to Loki, rule counters to Prometheus
- **WAN network of ZAP (support answer 2026-12-14)**: the servers in Eygelshoven share one network, every IP is reachable directly; no virtual MAC, no routing through the main IP, no MAC filter or port lock. Every IP sits in its own /24 with `.1` as gateway, the extra IPs usually in another /24 than the main IP; no DHCP. IPv6: an own /64, on-link at ZAP's router (not routed to the server); a newly used address may only become reachable after it pinged the IPv6 gateway once. Consequences:
  - `fw01` gets one NIC on `vmbr0` with IP 2 and IP 3 (static, /24 each). Because both may sit in different /24 with different gateways, `fw01` uses **policy routing**: traffic from IP 2 leaves through the gateway of IP 2, from IP 3 through the gateway of IP 3 (one routing table per IP, `ip rule from <ip>`); otherwise replies to IP 3 leave with the wrong gateway
  - The extra IPs are **not** configured on the host's `vmbr0` (ZAP's advice); the host keeps only IP 1. `vmbr1` and `vmbr2` have no physical port, the host has no address on them and does not forward (`ip_forward` off), so the only path between the zones is `fw01`
  - **Shared layer 2 with other customers**: without MAC filter anyone in the network could answer ARP for foreign IPs. Nothing relies on the network being trusted: TLS for HTTP, NetBird (WireGuard) for everything internal, only `fw01` and the host on `vmbr0`
  - IPv6 (later, optional): `fw01` takes one address per service from the /64 on its WAN NIC and forwards it to the DMZ like IPv4 (the /64 is on-link, so it cannot be split into a routed DMZ prefix without NDP proxy). A `post-up` ping to the IPv6 gateway makes new addresses reachable. Until then IPv4 only
- **NetBird bypasses `fw01`**: tunnels go peer to peer, so for NetBird traffic the policies are the firewall. The DMZ VMs get their own NetBird group without access to `db01` or the cluster; the cluster and the admins reach `db01` through NetBird
- **Dead man's switch**: nobody watches `podman02` itself; a watchdog alert to an external service (for example healthchecks.io) reports when it stays silent
- **`pve01` is a single point of failure**: no HA for databases, game servers and HTTP apps, and `fw01` is one more part on their path (updates need a short window); a dead disk is covered by the ZFS mirror, a dead server means waiting for ZAP (ZAP replaces faulty parts)

Order (`k8sdev01` is the fallback of the move and can only be reinstalled afterwards):

1. Before the move: `pve01` with `db01`; PostgreSQL moves from `docker01` to `db01` (the cluster's database host names change in this repo)
2. Move of the cluster ([topic 10](#10-move-from-k8sdev01)); monitoring runs in the new cluster for now, as built
3. After the fallback days: `k8sdev01` is reinstalled as `podman02` with RustFS and the monitoring stack; RustFS data moves from `docker01`, then the cluster switches to Alloy only and the S3 endpoints in this repo change
4. `docker01` is reinstalled or renamed as `podman01` with only the NetBird server; game servers move to `game01`

Changes in this repo when the hosts exist (not before, the cluster runs against `docker01` until then): `docker01.server.lan` as database host (Keycloak, Forgejo) becomes `db01.server.lan`, as S3 endpoint (`k3s-etcd-snapshot-s3-config`, `forgejo-backup`, `vault-backup`, `scripts/vault/vault_restore.sh`) `podman02.server.lan`; the Prometheus targets and the comments on `docker01` timers follow the new hosts; finally `monitoring/helm/prometheus.yaml`, `loki.yaml`, `tempo.yaml` and the rule and dashboard manifests leave the cluster.

### Migrate or set up fresh (proposal 2026-12-15, to be decided)

Hosts and clusters are always installed fresh (new OS, Podman instead of Docker, new cluster); the question is only which **data** moves. Proposal per part:

| Part | Proposal | Reason |
|---|---|---|
| k3s cluster, Argo CD, cert-manager, Istio | fresh | everything is in Git; certificates are issued again |
| Vault | **migrate** (Raft snapshot, `scripts/vault/vault_restore.sh`) | holds every runtime secret; entering them again is error-prone and needs the unseal keys anyway |
| Forgejo | **migrate** (restic, `forgejo-restore`) | repositories alone could be pushed again, but issues, pull requests and settings would be lost |
| Keycloak | **migrate** the database (`pg_dump`) | realm settings are in Git (`kube-keycloak-config.yaml`), users, passwords and 2FA are only in the database |
| Harbor | **not taken over** | Forgejo is the registry; its packages come with the restic restore |
| Jenkins | **not taken over** | Forgejo Actions replaces it since 2026-12-22 (`gitops/docs/concepts/forgejo-actions.md`); the runners (KEDA) hold no data except the Maven cache |
| Prometheus, Loki, Tempo | fresh | short retention, no backup today |
| PostgreSQL (`docker01` → `db01`) | **migrate** with `pg_dump`/`pg_restore` per database into a fresh cluster | the new cluster gets data checksums; a copy of the data directory would carry over the old setting |
| NetBird server (`docker01` → `podman01`) | **migrate** the management data | peers, groups, policies, routes and setup keys live there; fresh would mean joining every peer again and rebuilding all policies |
| RustFS (`docker01` → `podman02`) | **migrate** the buckets (`mc mirror` or `rclone sync`) | restic repositories, etcd snapshots and the backup history |
| Game servers (`docker01` → `game01`) | **migrate** the saves | from the game server backups (role `gameserver_backup`) |
| `k8sdev01` → `podman02` | fresh | reinstalled after the fallback days, nothing to keep |

## Variant: vServers only (no dedicated server)

Status: alternative to [Host layout after the move](#host-layout-after-the-move), not decided (added 2026-12-15, revised the same day: the existing vServers switch to Podman like in the plan, `k8sdev01` becomes `podman02`). Picture: second tab of `docs/infrastructure.html`.

No dedicated server is bought. The cluster runs `dev` and `prod` as in this concept. Both existing vServers are reinstalled and managed like in the plan: Debian, Podman with Quadlets from Ansible.

| Host | Runs |
|---|---|
| `k8sprod01`-`03` | as in this concept: `dev` and `prod`, platform apps; Alloy pushes metrics, logs and traces to `podman02` |
| **`podman01`** (ex `docker01`, 8 vCPU, 32 GB, 200 GB) | PostgreSQL 18 (fresh cluster with data checksums, reachable only through NetBird), NetBird server and relay (`proxy.rjst.de`) |
| **`podman02`** (ex `k8sdev01`, 16 cores, 64 GB, 300 GB) | monitoring (Prometheus, Alertmanager, Grafana, Loki, Tempo), RustFS S3 (backups, etcd snapshots), game servers |

Why this split:

- Database and backups on different hosts, as in the plan: PostgreSQL on `podman01`, RustFS on `podman02`
- Game servers on `podman02`: more cores and RAM, and not next to the database; they share the host with monitoring and S3 instead. CPU and RAM limits per container keep them from starving Prometheus. To check: disk space of the game servers next to RustFS, Prometheus and Loki in 300 GB
- NetBird stays on the host it runs on today (only reinstalled)

Communication:

- Public: visitors reach the cluster nodes (three A records) on 443; players reach the game servers on `podman02`; `podman01` exposes only NetBird
- NetBird: the cluster reaches PostgreSQL on `podman01` and S3 and monitoring on `podman02`; `podman01` writes its database dumps to S3 on `podman02`; admins reach every host
- Outbound: the cluster pulls Git from GitHub and writes DNS records through the Hetzner API

Order: as in the plan, `k8sdev01` can only be reinstalled after the move of the cluster and the fallback days.

1. Move of the cluster ([topic 10](#10-move-from-k8sdev01)); PostgreSQL, RustFS and NetBird stay on `docker01` meanwhile
2. `k8sdev01` is reinstalled as `podman02`: RustFS (buckets mirrored from `docker01`), monitoring, game servers (saves from their backups); the cluster switches to Alloy only and its S3 endpoints
3. `docker01` is reinstalled as `podman01`: PostgreSQL dumps and the NetBird management data go to `podman02` first, then back into the fresh services. **NetBird is down while `docker01` is reinstalled**: existing tunnels keep running for a while, but new connections and admin logins fail; the cluster loses its database for the same window. Plan one maintenance window and keep SSH over the public IP or the ZAP console as the way in

Compared with the host layout after the move:

| Topic | vServers only | With dedicated server |
|---|---|---|
| Cost | no new hardware; the existing vServers keep running as `podman01` and `podman02` | one ZAP Lifetime dedicated server plus slot and Pass, on top of the same vServers |
| Work | both vServers to Podman, PostgreSQL dump and restore, RustFS and game servers move; no Proxmox, no firewall VM | the same plus Proxmox, `fw01`, `db01`, `game01`, `web01` |
| Database | on Ceph (`fdatasync` p99 20 to 29 ms on `docker01`), shares `podman01` with NetBird | local NVMe on `db01`, alone in its VM |
| Backups | S3 on `podman02`, away from the database | S3 on `podman02`, away from the database |
| Monitoring | on `podman02`, independent of cluster and database; shares the host with the game servers | on `podman02`, independent of cluster and database |
| Game servers | on `podman02`, public game ports protected by UFW | in a DMZ on `game01` behind `fw01` |
| Public exposure | `podman01` (NetBird) and `podman02` (game ports) with public IPs, PostgreSQL only through NetBird, UFW on both | only `fw01` and the Proxmox host public; database without public IP |
| Host failure | `podman01` down: database and NetBird server down; `podman02` down: monitoring, S3 and game servers down. ZAP restarts a vServer on another host | `pve01` down: database, game servers and HTTP apps down until ZAP replaces the part |
| Dev | `dev` and `prod` in the same cluster | `dev` and `prod` in the same cluster |

Consequences in this repo if chosen: the database host becomes `podman01.server.lan` instead of `db01.server.lan`, S3 `podman02.server.lan` as in the plan; everything else (Alloy only in the cluster, rules and dashboards on `podman02`) is the same as in the plan.

## Variant: three dedicated servers

Status: **not pursued** (decided 2026-12-14): three dedicated servers are too expensive. Kept as reference in case the vServer test phase fails or the budget changes.

The cluster design stays the same: three k3s servers with embedded etcd on their public IPs, flannel `wireguard-native`, one public gateway per node with three A records and the DNS failover, NetBird for internal access, `docker01` unchanged. The repo needs no new parts, only other values. What changes:

| Topic | vServer (chosen) | Dedicated servers |
|---|---|---|
| Disk under etcd | Ceph over the network, `fdatasync` p99 23 to 45 ms | local NVMe, about 0.74 ms average with barriers (p99 still to measure). Meets the etcd guideline |
| etcd timers | `heartbeat-interval=500`, `election-timeout=5000` | k3s defaults (100/1000 ms), if the p99 measurement on the real servers stays below 10 ms; then a node loss is noticed after 1 s instead of 5 s. Alert `EtcdWalFsyncSlow` down from 100 ms to 25 ms |
| Disk redundancy | Ceph keeps the data when a host dies; ZAP moves the vServer | none from ZAP: **two NVMe as RAID 1** (mdadm if there is no hardware RAID), otherwise one dead disk loses the node's `local-path` volumes (Forgejo, Prometheus, one Vault member) |
| Node loss | ZAP restarts the vServer on another host, usually minutes | the node stays down until ZAP replaces the part, possibly days (for Lifetime not stated). The cluster runs on two nodes meanwhile, so N+1 is a hard rule, not a guideline |
| Volumes on a lost node | come back with the vServer | come back only with the node. Vault (Raft) and the Spring path do not care; Forgejo stays down until then or is restored from backup on another node |
| Remote access | ZAP panel (console, reinstall) | iLO/IPMI for console and reinstall; reached only through NetBird or the ZAP panel, never public |
| CPU | 16 vCPU Xeon Gold 6252 (2019), shared host | dedicated cores; Ryzen 9 9950X (16 cores / 32 threads) about twice the single-core speed, shorter Spring start times. The Xeon E5 v4 line is slower than the Colossus per core |
| Ansible | `etcd-arg` with the long timers | remove `etcd-arg` (defaults), add a role or task for the RAID check (mdadm mail or node_exporter `node_md_*` alert) |
| Monitoring | as built | plus alerts on `node_md_disks{state="failed"}` and NVMe wear (`smartctl` exporter or textfile), since nobody else watches the disks |
| Longhorn | not possible in practice (Ceph under it, slow flushes) | possible with local NVMe, but replication runs over the 1 Gbit public network and the operator ruled it out for now: stays a non-goal |

Migration from the vServer cluster to dedicated servers, if the test phase fails: replace one node at a time (join a dedicated server as fourth etcd member, remove a vServer, repeat), or build the dedicated cluster fresh before the move. Since the vServer cluster runs only test workloads until the move, building fresh is simpler.

If this variant comes back: measure on the first dedicated server with the same fio tests as on the Colossus (p99, several runs a day). If p99 stays below 10 ms, order the other two and switch `etcd-arg` back to the defaults; before buying all three, get ZAP's terms on part replacement for Lifetime dedicated servers in writing.

## Open points

1. Exact Lifetime price of a Colossus from the ZAP configurator (ZAP sets the Lifetime price as a fixed multiple of the 30 day price; the basic vServer is €80.19 once instead of €7.29, a factor of 11, which gives an estimate of €560 to €700 per Colossus, about €1,700 to €2,100 for three, plus ZapX Pass from €4.99 per 30 days). Before buying: confirm what happens to a Lifetime vServer when its host fails or reaches end of life
2. Test phase of etcd on the Colossus servers ([acceptance](#decision-etcd-on-vserver-storage)); ZAP gives no p99 promise for Ceph, so the test phase alone decides
3. Switch on the [DNS failover](#dns-failover) after running with multi-A (node addresses, A records, token: `kubernetes/infra/dns-failover/README.md`)
4. Before buying `pve01` (answers known to the operator, 2026-12-14): ZAP replaces faulty parts, a console (IPMI/KVM) is included, the RAM is **not ECC** (accepted; data checksums on `db01` and backups detect corruption). Extra IPs: answered (bridged directly, policy routing on `fw01`, see [Host layout after the move](#host-layout-after-the-move)). Still open: what runs on `web01` ([Host layout after the move](#host-layout-after-the-move))
5. Migrate or set up fresh: decide per part ([proposal](#migrate-or-set-up-fresh-proposal-2026-12-15-to-be-decided))

## Sources

- [ZAP-Hosting vServer offer (Colossus, Ceph NVMe)](https://zap-hosting.com/en/hashicorp-vault-hosting)
- [ZAP-Hosting feedback page (no floating IPs, no private network)](https://zap-hosting.com/en/community/feedback)
- [ZAP-Hosting: configure VPS IP addresses](https://zap-hosting.com/guides/docs/vserver-linux-add-ip/)
- [k3s: High Availability Embedded etcd](https://docs.k3s.io/datastore/ha-embedded)
- [k3s: requirements, inbound ports](https://docs.k3s.io/installation/requirements)
- [k3s: distributed hybrid or multicloud cluster](https://docs.k3s.io/networking/distributed-multicloud)
- [k3s CoreDNS manifest](https://github.com/k3s-io/k3s/blob/master/manifests/coredns.yaml), [issue 1606 (replica count)](https://github.com/k3s-io/k3s/issues/1606), [issue 9223 (custom CoreDNS)](https://github.com/k3s-io/k3s/issues/9223)
- [flannel issue 2141 (VXLAN source address over another tunnel)](https://github.com/flannel-io/flannel/issues/2141), [k3s discussion 9315 (MTU over WireGuard)](https://github.com/k3s-io/k3s/discussions/9315)
- [ZAP-Hosting data centers (Eygelshoven, Tier III)](https://zap-hosting.com/en/our-data-centers-hardware/)
- [ZAP-Hosting Lifetime](https://zap-hosting.com/en/lifetime), [help article "Rent or Lifetime"](https://zap-hosting.com/en/help/articles/rent-or-lifetime)
- [ZAP-Hosting dedicated server hardware](https://zap-hosting.com/en/dedicated-server-hardware), [dedicated server hosting](https://zap-hosting.com/en/dedicated-server-hosting)
- [Longhorn best practices](https://longhorn.io/docs/best-practices/) (considered, not used)
