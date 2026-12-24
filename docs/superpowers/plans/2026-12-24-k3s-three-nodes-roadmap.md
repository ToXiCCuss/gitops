# Roadmap: three-node k3s cluster without Docker

Concept: [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md). The concept contains several independent changes, so each part gets its own plan. A plan is written when the gate before it is passed, because it depends on what the parts before it measured.

| Part | Content | Steps of the concept | Downtime (estimate, to be fixed with the operator) | Gate to the next part |
|---|---|---|---|---|
| **1** | [Prepare the cluster](2026-12-24-k3s-three-nodes-part-1.md): facts, restore test, etcd snapshots, node address, `nodecw02` as agent | 1-3 | all apps, 30 min window | restore from pCloud worked, `k8sdev01` runs on its public address for 3 days, `nodecw02` is `Ready` |
| **2** | PostgreSQL: CloudNativePG, database Job, move of the databases one by one | 4 | per app, 15 min | every app runs on the new database for 3 days, dump and restore tested |
| **3** | RustFS and the backup CronJobs, Valheim with SFTP | 4 | backups and `er-launcher` 1 h, Valheim 30 min | one full backup run and one restore from the new jobs |
| **4** | NetBird server: test instance with a copy, then the move | 4 | new VPN connections, 1 h window | all devices connected for 3 days, `docker01` is stopped |
| **5** | Three members: `docker01` becomes `nodecw03`, `nodecw02` becomes a server | 5, 6 | none planned | two weeks without unplanned leader changes, otherwise Plan B |
| **6** | Spread the apps, DNS failover, failure test of each node | 7 | none planned | Spring apps answer while any one node is off |
| **7** | `k8sdev01` becomes `nodecw01`, removal of the Docker roles, scripts and docs, archive of `gitops-prod` | 8 | Forgejo 1 h | done |

Rules for all parts:

- A merge to `master` is live. The operator merges, every pull request states impact and rollback
- Every command on a host or against the cluster needs the approval of the operator, also read-only ones
- `docker01` is only reinstalled in part 5, after a last restore test from pCloud
