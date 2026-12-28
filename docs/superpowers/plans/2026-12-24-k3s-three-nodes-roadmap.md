# Roadmap: three-node k3s cluster without Docker

Concept: [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md). Changed on 2026-12-27 (operator): no parallel operation and no rehearsals. The services are hardly used, so both old servers were reinstalled right after a last backup, and everything is rebuilt from it. Each part gets its own plan.

| Part | Content | Gate to the next part |
|---|---|---|
| **1** (done) | [Base](2026-12-24-k3s-three-nodes-part-1.md): full backup, restore test, `nodecw01` with k3s, Istio, Argo CD | restart test passed |
| **6** (done early) | `docker01` and `k8sdev01` reinstalled, joined as `nodecw03` and `nodecw02` | three etcd members, pod network over the tunnel without loss. etcd is observed until 2027-01-10, unplanned leader changes lead to Plan B |
| **2** (done) | [Data services](2026-12-27-k3s-three-nodes-part-2.md): one branch, Vault, RustFS, PostgreSQL ([built before](2026-12-25-k3s-three-nodes-postgresql.md)), backups | a night of backups without a failed job, each node restarted once |
| **3** (done) | [Access](2026-12-27-k3s-three-nodes-part-3.md): certificates, public gateways and DNS records, new NetBird server `vpn.rjst.de`, operator, internal gateway, all devices join | Vault opens on a device by its name |
| **4** (built, first nightly backup of Forgejo open) | In this order: [Keycloak](2026-12-27-k3s-three-nodes-part-4-keycloak.md), [monitoring with alerts](2026-12-28-k3s-three-nodes-part-4-monitoring.md), [Forgejo with runners](2026-12-28-k3s-three-nodes-part-4-forgejo.md). `gw-forgejo` gets a fixed ClusterIP and an entry in `/etc/hosts` of the nodes, which take no DNS from NetBird, for the image pulls. RustFS gets its Keycloak login back (old settings: `git show 4d8b6c7:docker/rustfs/default.env`). `forgejo-backup` gets `restic unlock` instead of `restic init` and the time limit for `apk add` of the other jobs. NetworkPolicies for `storage` and `postgresql` before the runners start. Before the first build `cicd-library` needs the new Vault path `forgejo/data/pipeline` (default in `actions/vault-secrets/action.yml`), also the README of `release-train` | login through Keycloak and a build in Forgejo work, a test alert arrives |
| **5** (done) | [Spring apps, Developer Portal, Renovate](2026-12-28-k3s-three-nodes-part-5.md) through Forgejo Actions | `rt-games.de` answers from outside |
| **7** (planned) | [Availability](2026-12-28-k3s-three-nodes-part-7-availability.md): spread the apps ([details](#part-7-availability)), DNS failover, failure test of each node, cleanup | every node was off once and the measured times match the concept |

## Part 7: availability

Reasons and expected times: concept, sections [What happens when a node is lost](../../concepts/k3s-three-nodes.md#what-happens-when-a-node-is-lost) and [What visitors notice](../../concepts/k3s-three-nodes.md#what-visitors-notice).

| Item | Done when |
|---|---|
| PostgreSQL: three instances, `synchronous` (set in part 2) | instances and operator pods are on different nodes |
| CoreDNS: two pods (`kube-coredns-replicas.yaml`), restart of the Deployment | the pods are on different nodes |
| Keycloak: two clustered instances, or a Deployment instead of the StatefulSet, whose pod is not replaced while its node is unreachable | the login works again without help after its node was switched off |
| Toleration of 60 s for all pods without a volume (setting of the API server) | the pod runs on another node about 2 to 3 minutes after its node was switched off |
| `topologySpread` and `podDisruptionBudget` in `spring-boot-chart` (own repo) | the replicas of every `prod` app are on different nodes |
| DNS failover for a second zone: `rt-games.de` and `www.rt-games.de` | a gateway that is switched off leaves the records of both zones |
| DNS failover checks every 10 s instead of 30 s (repo `gitops-prod`) | a dead address leaves the records after about 80 s instead of 2 minutes, TTL included |
| Failure test: each node switched off once, a request per second to every public address from outside the cluster | the calculated times in the concept hold, wrong ones are corrected |

## Rules for all parts

- The operator merges, a merge to `master` is live
- Every command on a host or against the cluster needs the approval of the operator, also read-only ones. The operator runs the ones that change something
- `pCloud:/Backups/before-wipe` is never written to or deleted before part 5 is done
