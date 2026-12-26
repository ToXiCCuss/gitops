# Roadmap: three-node k3s cluster without Docker

Concept: [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md). The new cluster is built next to the old servers, filled from the backups and takes over in one window. Each part gets its own plan. It is written when the gate before it is passed, because it depends on what the parts before it measured.

| Part | Content | Steps of the concept | Downtime | Gate to the next part |
|---|---|---|---|---|
| **1** | [Base](2026-12-24-k3s-three-nodes-part-1.md): full backup, facts, inventory, restore test, `nodecw01` with k3s, Istio, Argo CD on the branch `project/nodecw` | 1, 2 | none | every repository restored from pCloud, `nodecw01` runs for 3 days |
| **2** | Data services in the new cluster: Vault, PostgreSQL with the database Job ([plan](2026-12-25-k3s-three-nodes-postgresql.md), can be built and tested before part 1), RustFS, backup CronJobs (suspended; PostgreSQL every 6 hours, its CronJob in the namespace `postgresql` with `backup` in the name) | 3 | none | restored copies are readable, a backup and a restore inside the new cluster work |
| **3** | Certificates, new NetBird server `vpn.rjst.de`, operator, internal gateway, `nodecw01` and one device of the operator join | 3 | none | Vault of the new cluster opens on the device by its name, open points of the concept answered |
| **4** | Apps in the new cluster: Keycloak, Forgejo with runners, monitoring | 3 | none | login through Keycloak and a build in Forgejo work on the copies |
| **5** | Runbook, two rehearsals, all other devices join the new NetBird, the move | 4, 5 | one window for everything, length from the timed rehearsal | 7 days without a reason to go back |
| **6** | `k8sdev01` becomes `nodecw02`, check of the pod network over the tunnel, `docker01` becomes `nodecw03` right after it, `project/nodecw` is merged into `master`, etcd observed | 6 | none planned | two weeks without unplanned leader changes, otherwise Plan B |
| **7** | Spread the apps ([details](#part-7-availability)), etcd snapshots to the S3, DNS failover, failure test of each node, cleanup | 7, 8 | none planned | every node was off once and the measured times match the concept |

## Part 7: availability

Reasons and expected times: concept, sections [What happens when a node is lost](../../concepts/k3s-three-nodes.md#what-happens-when-a-node-is-lost) and [What visitors notice](../../concepts/k3s-three-nodes.md#what-visitors-notice).

| Item | Done when |
|---|---|
| PostgreSQL: three instances, `synchronous`, restart of the operator | instances and operator pods are on different nodes |
| CoreDNS: two pods (`kube-coredns-replicas.yaml`, goes to `kubernetes/infra/kubectl/` in part 1), restart of the Deployment | the pods are on different nodes |
| Toleration of 60 s for Keycloak, Grafana, Valkey, Argo CD | the pod runs on another node about 2 to 3 minutes after its node was switched off |
| `topologySpread` and `podDisruptionBudget` in `spring-boot-chart` (own repo), not before `k8sdev01` is wiped: there the budget would block a drain | the replicas of every `prod` app are on different nodes |
| DNS failover for a second zone: `rt-games.de` and `www.rt-games.de` | a gateway that is switched off leaves the records of both zones |
| DNS failover checks every 10 s instead of 30 s (repo `gitops-prod`) | a dead address leaves the records after about 80 s instead of 2 minutes, TTL included |
| Failure test: each node switched off once, a request per second to every public address from outside the cluster | downtime per address noted in the concept in place of the calculated times |

## Rules for all parts

- The operator merges. Until the old servers are wiped, manifests of the new cluster only go to `project/nodecw`, never to `master`: `master` is live on the old servers. Ansible changes go to `master`, they take effect only by hand
- Every command on a host or against a cluster needs the approval of the operator, also read-only ones
- The old servers are only wiped in part 6, after a last restore test from pCloud
