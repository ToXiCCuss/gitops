# Roadmap: three-node k3s cluster without Docker

Concept: [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md). The new cluster is built next to the old servers, filled from the backups and takes over in one window. Each part gets its own plan. It is written when the gate before it is passed, because it depends on what the parts before it measured.

| Part | Content | Steps of the concept | Downtime | Gate to the next part |
|---|---|---|---|---|
| **1** | [Base](2026-12-24-k3s-three-nodes-part-1.md): facts, inventory, restore test, `nodecw01` with k3s, Istio, Argo CD and the folder `cluster/` | 1, 2 | none | every repository restored from pCloud, `nodecw01` runs for 3 days |
| **2** | Data services in the new cluster: Vault, PostgreSQL with the database Job, RustFS, backup CronJobs (suspended) | 3 | none | restored copies are readable, a backup and a restore inside the new cluster work |
| **3** | Apps in the new cluster: certificates, Keycloak, Forgejo with runners, monitoring, Valheim with SFTP | 3 | none | login through Keycloak and a build in Forgejo work on the copies |
| **4** | NetBird server with a copy under a test host name, operator, internal gateway | 3 | none | a test device connects, open points of the concept answered |
| **5** | Runbook, two rehearsals, the move | 4, 5 | one window for everything, length from the timed rehearsal | 7 days without a reason to go back |
| **6** | `k8sdev01` becomes `nodecw02`, `docker01` becomes `nodecw03`, etcd observed | 6 | none planned | two weeks without unplanned leader changes, otherwise Plan B |
| **7** | Spread the apps, etcd snapshots to the S3, DNS failover, failure test of each node, cleanup | 7, 8 | none planned | done |

Rules for all parts:

- The operator merges. Until part 5 no pull request changes `kubernetes/`, `docker/` or `databases/` for this project: they are live on the old servers
- Every command on a host or against a cluster needs the approval of the operator, also read-only ones
- The old servers are only wiped in part 6, after a last restore test from pCloud
