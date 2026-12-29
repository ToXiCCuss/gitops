# Three-Node Cluster, Part 7: Availability Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task by task (inline, one reviewer at the end). Steps use checkbox (`- [ ]`) syntax. Steps marked **[operator]** change something live: give the command, the operator runs it.

**Goal:** Any one of the three nodes can be switched off, and the public apps keep working or come back without help within the times of the concept.

**Architecture:** Public apps run twice on different nodes, Keycloak stays at one instance. Everything else with one replica and no local volume moves after 60 instead of 300 s, by one setting of the API server. The DNS failover of `gitops-prod` takes dead addresses out of the public records of both zones. At the end each node is switched off once and measured from outside.

**Tech Stack:** k3s 1.37, Argo CD with kustomize, Keycloak 26.8 (chart keycloakx 7.4.1), Helm chart `spring-boot` 1.0.0, Python 3.14 (standard library), Hetzner DNS API

**Spec:** [k3s-three-nodes.md](../../concepts/k3s-three-nodes.md#what-happens-when-a-node-is-lost), sections "What happens when a node is lost" and "What visitors notice"

## Global Constraints

- Task 5 starts only after `forgejo-backup` ran by itself and reached pCloud (gate of part 4). Tasks 1 to 4 touch no data and may run before (operator, 2026-12-28)
- A push to `master` needs the yes of the operator, one per push. Order: Task 1, 2, 3, 4, then 5
- Before every restart or switch-off of a node: three etcd members healthy, three PostgreSQL instances ready, `vault-0` to `vault-2` ready. Never two nodes at once
- Images and charts pinned. No secret in Git, the Hetzner token only in Vault
- Not part of this plan: Forgejo, RustFS, NetBird server, Loki, Tempo. They stay on their node and are down with it (concept)

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Replicas in `prod` | `rt-games-frontend`, `er-launcher-service`, `edgerunner-service` two. `dev` stays at one | they are public. Checked in the code: jobs claim rows with `SKIP LOCKED`, no sessions in memory. The rate limits count per replica, so the effective limit doubles |
| `rt-games-admin-frontend` | stays at one | it keeps the login session in memory, with two replicas the login would fail at random. Internal, back after about 2 to 3 minutes |
| Shorter wait | `default-not-ready-toleration-seconds=60` and `default-unreachable-toleration-seconds=60` at the API server, not a toleration per app | one place, covers Argo CD, Developer Portal, cert-manager, `dev`. Kubernetes notices a dead node after about 50 s, so a disk stall of 37 s or the network gap of 20 s on 2026-12-28 moves nothing. Tried on k3s 1.37.4: new pods get 60 s |
| Keycloak | one instance (operator, 2026-12-28) | the login is only for internal apps, every app has an emergency login. Two instances were live for one evening and worked, but every update then needs both pods deleted by hand |
| Argo CD controller | stays one StatefulSet pod | Kubernetes does not replace it on a dead node. Only syncs wait. The taint `out-of-service` frees it by hand |
| etcd snapshots to the S3 | **dropped** (operator, 2026-12-28) | every node already keeps its own snapshots, twice a day. The S3 is in the same cluster: when all three nodes are lost, it is lost too. The copy would put every Secret in plain text into one more place |
| DNS records | `*.cloud` in `rjst.de`, `@` and `www` in `rt-games.de` | `rjst.de` and `www.rjst.de` have no A record on purpose, `vpn.rjst.de` belongs to one node |
| DNS failover, safety | changes only while a majority of the nodes passes | when most checks fail, the checker is cut off itself. With a check every 10 s the gap of 2026-12-28 would otherwise have emptied the records down to one address |

## Review Focus

1. The node that runs the DNS failover loses its network but keeps running: it must not remove the other two addresses
2. The Hetzner API hangs: the pod must not be restarted by its own liveness check while it waits, and the next run goes on
3. A pod checks the public address of its own node: that must work, or the job removes a healthy node
4. Keycloak on the lost node: Kubernetes does not replace its pod, the way by hand must be written down
5. A rollout with two replicas: both new pods may end on the same node, because the spread is a preference

---

### Task 1: Pods leave a dead node after 60 s

**Files:** Modify `ansible/group_vars/all/main.yml`, `ansible/tests/k3s_nodes.yml`, `docs/ansible.md`, `docs/concepts/k3s-three-nodes.md`

- [x] **Step 1:** In `k3s_nodes.yml`, task "Every node gets the shared flags", assert `k3s_config['kube-apiserver-arg'] == ['default-not-ready-toleration-seconds=60', 'default-unreachable-toleration-seconds=60']`. Run it for the three hosts. Expected: FAIL, the key is missing
- [x] **Step 2:** Add `kube-apiserver-arg` with both values to `k3s_config`. Expected: PASS for `nodecw01` to `nodecw03`
- [x] **Step 3:** Docs: concept, point "Shorter toleration" (all pods, no longer only Grafana and Argo CD). `docs/ansible.md`, new row in the table of k3s settings. Commit `feat(ansible): move pods off a dead node after 60 seconds`
- [x] **Step 4 [operator]:** Push. Then on `nodecw03`, `nodecw02`, `nodecw01`, each only when the one before is healthy again: dry run (`--tags k3s --check --diff`, expected: only `config.yaml` changes), then apply. k3s restarts once, the pods keep running
- [x] **Step 5 [operator]:** Pods get the value only when they are created, so restart the Deployments once. Expected: afterwards their pods show `60` in `tolerationSeconds`

  ```powershell
  foreach ($namespace in 'argocd','developer-portal','cert-manager','keda','vault-config-operator','alloy') { kubectl --context nodecw -n $namespace rollout restart deployment }
  ```

### Task 2: Public apps on two nodes

**Files:** Modify `kubernetes/spring/kubectl/helm-deployer.yaml`, `docs/apps.md`; repo `kubernetes-values`: `prod/rt-games-frontend.yaml`, `prod/er-launcher-service.yaml`, `prod/edgerunner-service.yaml`

- [x] **Step 1:** Render `er-launcher-service` for `prod` with the new values and compare the kinds with the Role. Expected: `PodDisruptionBudget` is rendered, but the Role has no `policy/poddisruptionbudgets`. Without it the deploy fails
- [x] **Step 2:** Add `apiGroups: ["policy"]`, `resources: ["poddisruptionbudgets"]` with the verbs of the neighbours to the Roles of `dev` **and** `prod`. `kubeconform`. Commit `feat(spring): let the deployer create disruption budgets`
- [x] **Step 3 [operator]:** Push. Expected: `kubectl --context nodecw auth can-i create poddisruptionbudgets.policy -n prod --as system:serviceaccount:forgejo-runner:helm-deployer` answers `yes`
- [x] **Step 4:** In the three files of `kubernetes-values`, on `master` and not on the open branch of the operator:

  ```yaml
  spring-boot:
    replicaCount: 2
    topologySpread: {enabled: true}
    podDisruptionBudget: {enabled: true}
  ```

  Merge it into the existing key `spring-boot`. Expected with `helm template`: two replicas in `prod`, one in `dev`. Commit and push
- [x] **Step 5 [operator]:** Start `deploy.yml` for `prod` with the running versions (`rt-games-frontend` 1.0.3, `er-launcher-service` 1.2.4, `edgerunner-service` 0.3.4). Expected: green, `kubectl --context nodecw -n prod get pods -o wide` shows the two pods of every app on different nodes. If not: delete one of the two
- [x] **Step 6 [operator]:** Log in with the launcher twice and download once. Expected: works, no `ERROR` in the logs of both pods

### Task 3: Keycloak with two instances (taken back)

Built, tested and live on 2026-12-28 (`584238f`, `a21793a`), taken back on the same evening by decision of the operator. The way back to two instances is in these two commits.

### Task 4: DNS failover for both zones

**Files:** Create `kubernetes/infra/dns-failover/` (`dns_failover.py`, `test_dns_failover.py`, `dns-failover.yaml`, `health-route.yaml`, `monitoring.yaml`, `kustomization.yaml`), `kubernetes/secrets/dns-failover-hetzner.yaml`, `docs/dns-failover.md`; Modify `kubernetes/infra/apps.yaml` (Application `infra-dns-failover`), `kubernetes/secrets/namespaces.yaml`, `docs/kubernetes.md`, `docs/vault.md`, `README.md`, `docs/concepts/k3s-three-nodes.md`

**Interfaces:** new setting `RECORDS`, a list of `<zone>/<name>`, replaces `ZONE` and `RECORD_NAMES`. `@dataclass(frozen=True) class Record: zone: str; name: str`. `HetznerDns(token, opener)`, `record_addresses(record: Record)`, `set_record_addresses(record: Record, addresses)`. The metric `dns_failover_record_addresses` gets the label `zone` next to `name`

- [x] **Step 1 [operator]:** Check that a pod reaches the public address of every node, also of its own (Review Focus 3). Expected: nine times `404` (the gateway answers, an unknown path):

  ```powershell
  foreach ($node in 'nodecw01','nodecw02','nodecw03') {
    foreach ($address in '89.106.75.197','5.231.252.35','5.249.161.53') {
      $overrides = '{\"spec\":{\"nodeName\":\"' + $node + '\"}}'
      kubectl --context nodecw run "reach-$node" --rm -i --quiet --restart=Never --image=curlimages/curl:8.18.0 --overrides=$overrides -- -s -o /dev/null -w "$node $address %{http_code}\n" --max-time 5 --resolve "s3.cloud.rjst.de:443:$address" https://s3.cloud.rjst.de/x
    }
  }
  ```

  Any other answer for the own node: stop, the check has to run differently
- [x] **Step 2:** Copy the folder from `gitops-prod` unchanged. Run `python -m unittest -v`. Expected: all tests pass
- [x] **Step 3:** Write the new tests. Expected: FAIL
  - `test_reads_records_of_two_zones`: `RECORDS="rjst.de/*.cloud,rt-games.de/@,rt-games.de/www"` gives three `Record`
  - `test_rejects_a_record_without_a_zone`: `RECORDS="www"` raises `ConfigurationError`
  - `test_removes_a_dead_node_from_both_zones`: two failed runs, then none of the three records holds the address
  - `test_leaves_records_alone_when_most_checks_fail`: two of three nodes fail four times, no call of `set_record_addresses`
  - `test_an_error_in_one_zone_does_not_stop_the_other`: the first zone raises `OSError`, the record of the second is still changed and the run counts as failed
  - `test_stays_live_while_the_api_hangs`: interval 10 s, last loop 60 s ago, `/healthz` answers 200; 130 s ago, 503
- [x] **Step 4:** Change `dns_failover.py`. The majority replaces the rule "no healthy node", the metric and the alert `DnsFailoverNoHealthyNode` become `dns_failover_no_majority` and `DnsFailoverNoMajority`. Liveness limit: `max(interval * 3, 120)`. Expected: all tests pass
- [x] **Step 5:** Manifests: `RECORDS` as above, `INTERVAL_SECONDS` `10`, `NODE_ADDRESSES` with the three `public_address` of `k3s_nodes`, `REQUEST_TIMEOUT_SECONDS` stays 5. Three records every 10 s are 1080 requests per hour, the limit of Hetzner is 3600 per project. A promtool case in `tests/monitoring/` for `DnsFailoverStalled`, `DnsFailoverNoMajority` and `DnsFailoverDegraded`. `kustomize build`, `kubeconform`, `istioctl analyze`, `yamllint`
- [x] **Step 6:** Docs: `docs/dns-failover.md` from the README of `gitops-prod`, token in `vault.md`. Commit `feat(infra): take dead nodes out of the public DNS records`
- [x] **Step 7:** The job uses the token of cert-manager, `argocd/hetzner` (operator, 2026-12-28)
- [x] **Step 8 [operator]:** Push. Expected: `dns_failover_node_healthy` is 1 for three addresses, `dns_failover_record_addresses` is 3 for three records, no `WARNING record` in the log, no change in the DNS

### Task 5: Failure test of each node

**Files:** Create `tests/availability/probe.sh`; Modify `docs/concepts/k3s-three-nodes.md`, the roadmap

- [x] **Step 1:** Write `probe.sh <seconds> <url>...`: once per second and URL one request with a new connection and a limit of 5 s, in two ways: `any` (curl tries all addresses, like a browser) and `first` (only the first address of the DNS answer). It prints per URL and way: requests, failures, longest time without success. Test it against a local server that is stopped for 10 s. Expected: longest gap 10 to 12 s
- [x] **Step 2 [operator]:** Before each round: constraints above fulfilled, a fresh `postgresql-backup` and `forgejo-backup`, `kubectl` and the VPN connected
- [x] **Step 3 [operator]:** Rounds in this order: `nodecw03` (RustFS), `nodecw01` (Forgejo, Loki, Argo CD), `nodecw02` (NetBird server). Start the probe for 15 minutes with `https://rt-games.de/`, `https://edgerunner-service-prod.cloud.rjst.de/`, `https://er-launcher-service-prod.cloud.rjst.de/` and `https://auth.pcloud.rjst.de/realms/rjst`, switch the node off hard in the panel of ZAP after 1 minute, on again after 10. Next round only when everything is healthy again

  | Expected while the node is off | Limit |
  |---|---|
  | public apps, way `any` | single slow or failed requests, no gap above 30 s. Up to about 50 s after the loss the gateways still send requests to the dead pod: if the gap is longer, that is the reason |
  | public apps, way `first` | up to about 2 minutes (corrected), about 3.5 minutes if the DNS failover ran on that node |
  | login at Keycloak | keeps working, unless its node is off: then no login until the pod is removed by hand or the node is back |
  | new primary of PostgreSQL (`status.currentPrimaryTimestamp`) | 80 s, or 2.5 minutes |
  | Developer Portal, Argo CD server, admin frontend | on another node after 2 to 3 minutes |
  | Discord | the alert about the lost node arrives. While `nodecw02` is off, open VPN connections stay up |

- [x] **Step 4:** After every round: the address is back in the three records, 3 of 3 etcd members, PostgreSQL and Vault complete, no pod stuck in `Terminating`, no open alert
- [x] **Step 5:** Document in `docs/kubernetes.md`, section "A node is lost for longer": first make sure that the server is really off, then remove the pods of Keycloak and the Argo CD controller with `--force` (done with Keycloak in the test, not with the controller; planned was the taint `kubectl taint node <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`). Pods with a `local-path` volume wait for their node anyway.
- [x] **Step 6:** Correct a time in the concept only where the calculation was wrong, no test log (operator: measurements do not belong into the docs). Set the roadmap to done. Commit `docs: finish the failure test`

### Task 6: Cleanup

- [x] **Step 1 [operator]:** Delete the Vault entry `argocd/valkey`, the engine `jenkins/`, the NetBird setup key `nodes`, the root token on the PC
- [x] **Step 2 [operator, own decision]:** Delete the repository `gitops-prod` (operator, 2026-12-29, instead of the planned archive): its DNS failover has moved
- [ ] **Step 3 [operator, own decision]:** `pCloud:/Backups/before-wipe`: list the content first and keep it until the first quarterly restore test has passed

## Gate

- Every node was off once, all limits of Task 5 kept or the reason written down
- All Applications `Synced` and `Healthy`, no alert open, three addresses in every public record

## Rollback

- Every task is its own push: `git revert`. Task 1 also needs the playbook on every node
- DNS failover: the revert removes the job, the records stay as they are. Check that all three addresses are in them
