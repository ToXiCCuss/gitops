# Three-Node Cluster Part 3: Access - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Public hosts reach the cluster on all three nodes, and a device in the new NetBird `vpn.rjst.de` opens Vault by its name.

**Architecture:** cert-manager gets its certificates by DNS-01, so they are ready before any host points to the cluster. The public gateway runs once per node. The NetBird server runs behind it as one pod on `nodecw02` with SQLite on the local disk. After that the operator connects the internal gateway to the VPN.

**Tech Stack:** k3s v1.37.4+k3s1, Istio 1.32.2, cert-manager v1.22.0 with the Hetzner webhook 0.10.0, NetBird server 0.85.2, dashboard v2.103.1, netbird-operator 0.10.0, restic 0.19.1; tests in k3d and Docker on the PC

**Spec:** `docs/concepts/k3s-three-nodes.md`, sections "NetBird server", "Protection of the NetBird dashboard", "What happens when a node is lost" and "Nodes and etcd"

## Starting point

- Part 2 is done. **The rollout starts only after its gate:** the backup jobs of the night to 2026-12-28 are all `Complete`
- Checked on 2026-12-27: one public gateway pod (`nodecw01`), it refuses 80/443 because no `Gateway` exists. `*.cloud.rjst.de` and `rt-games.de` point to 5.231.252.35, `proxy.rjst.de` to 5.249.161.53, `vpn.rjst.de` has no record. `rjst.de` has none on purpose
- Vault still holds the values of the old NetBird: `docker/netbird` and `argocd/netbird#api_key`

## Decisions

| Topic | Decision | Reason |
|---|---|---|
| Nodes in NetBird (operator, 2026-12-27) | all three join, for SSH over the VPN. They join with `--disable-dns` and `--disable-client-routes` and are only in the group `k8s-nodes` | the cluster must work without the VPN that runs on it: a node keeps its own resolver (CoreDNS forwards to it, and as a client of the nameserver group it would loop as on 2026-12-11) and reaches ClusterIPs directly. For image pulls from Forgejo, part 4 gives `gw-forgejo` a fixed ClusterIP and an entry in `/etc/hosts` |
| NetBird backup (operator, 2026-12-27) | `VACUUM INTO` of each SQLite file while the server runs, instead of a short stop | a consistent copy of each file without an outage. A stop would need rights on the Deployment, and Argo CD would start it again in the middle of the copy |
| NetBird restore | an init container fills an **empty** volume from the newest snapshot | after the loss of `nodecw02`: change the node in Git and the A record, nothing else |
| First owner | created through a port-forward. `/api/setup` is blocked at the public gateway for good | the endpoint needs no login: whoever calls an empty server first owns it |
| Versions | those of the old server, although 0.86.0 is out | Renovate raises them; the first update is also the test of the update procedure |
| Namespace of the server | `netbird-server`, the operator stays in `netbird` | the pods of the operator hold cluster rights |
| Public gateway | three pods, `hostPort` allows one per node | `vpn.rjst.de` needs a gateway on `nodecw02`, the other hosts one on every node |
| `istiod`, internal gateway, NetBird router | two pods each on different nodes, now instead of in part 7 | the same files are touched here |
| Tracing | only the access log of the gateway is switched on | Tempo comes in part 4 |
| Name of the API proxy | `nodecw` instead of `k8sdev` | name of the cluster |

## Global Constraints

- The operator runs every command that changes the cluster, a server, DNS or the panel of the hoster. Every push to `master` needs their yes
- Commands for the PC are PowerShell. No password, key or token in Git, in the chat or in a log
- Public hosts: `vpn.rjst.de` has one A record, the address of the node of the server (5.231.252.35). All other public hosts have three
- Public ports: 22, 80, 443 TCP, 51820 and 51821 UDP, on `nodecw02` also 3478 UDP. Each one in UFW (Ansible) **and** in the panel of the hoster
- Images by tag and digest, charts by version, a memory limit on every pod
- Backup CronJobs have `backup` in their name. S3: `http://rustfs.storage.svc.cluster.local:9000`
- A namespace with a volume carries `Delete=false,Prune=false`, the volume too
- A file leaves `kubernetes/parked/` in the task that needs it. Scripts follow `.claude/rules/shell.md`

## Review Focus

- A NetBird client sends the host with its port (`vpn.rjst.de:443`): it must pass `ingress-policy-public`, which so far only knows names (test in Task 3)
- A stranger calls `/api/setup` while the server is empty, on the first day or after a failed restore: always 403 from outside (test in Task 3)
- A connection stays silent for more than 5 minutes, the default limit of Envoy: it must not be cut (test in Task 3)
- The volume is empty and RustFS does not answer: the server waits instead of starting without data (test in Task 4)
- The backup runs while the server writes: the copy is intact and the server reports no error (test in Task 4)

## Files

| File | Purpose |
|---|---|
| `kubernetes/infra/kubectl/kube-netbird-server.yaml` | server, dashboard, Services, volume, VirtualService |
| `kubernetes/infra/kubectl/kube-netbird-backup.yaml` | CronJob and the ConfigMap with `backup.sh` and `restore.sh` |
| `kubernetes/secrets/netbird-server.yaml` | keys of the server, restic and S3 |
| `tests/netbird/server-test.sh`, `tests/netbird/backup-test.sh` | local tests |
| `istio/istio-operator.yaml` | three gateways, two `istiod` |
| `docs/netbird.md` | rewritten |

---

### Task 1: Certificates

**Files:** Move `parked/infra/helm/kube-cert-manager-webhook-hetzner.yaml`, `parked/infra/kubectl/kube-clusterissuer.yaml` and `parked/secrets/hetzner-secret.yaml` to their places. Move the namespace `cert-manager` from `parked/secrets/namespaces.yaml` to `secrets/namespaces.yaml`

**Interfaces:** Produces the ClusterIssuer `letsencrypt`.

- [x] **Step 1:** Move the files, run `kubeconform -strict -ignore-missing-schemas` and `yamllint`. Expected: no error
- [x] **Step 2:** Commit `feat(infra): issue certificates again`
- [x] **Step 3 [operator]:** Push. Expected: `kubectl get clusterissuer letsencrypt` is `Ready`, `cert-manager-webhook-hetzner` is `Healthy`. If the token is refused: new Hetzner token into `argocd/hetzner#token`

### Task 2: Public gateways

**Files:** Modify `istio/istio-operator.yaml`, `docs/kubernetes.md` (Istio installation, public ingress gateway). Move `kube-istio-public.yaml` and `kube-istio-security.yaml` to `infra/kubectl/`. Split `kube-istio-telemetry.yaml`: `gateway-access-log` to `infra/kubectl/`, `mesh-tracing` stays parked

**Interfaces:** Produces `istio-system/public` for all public hosts including `vpn.rjst.de`.

- `istio-operator.yaml`: gateway `hpaSpec` 3/3, `pilot` `hpaSpec` 2/3 with anti-affinity over `kubernetes.io/hostname`
- `vpn.rjst.de` goes into the certificate `public`, both servers of the Gateway and `ingress-policy-public`, there also as `vpn.rjst.de:*`
- `ingress-deny-public-internal` gets a second rule: hosts `vpn.rjst.de` and `vpn.rjst.de:*`, paths `/api/setup` and `/api/setup/*`

- [x] **Step 1:** Change the files. Render with `istioctl manifest generate -f istio/istio-operator.yaml`. Expected: HPA of the gateway 3/3, `hostPort` 80 and 443, `maxSurge: 0`
- [x] **Step 2:** `istioctl analyze --use-kube=false kubernetes/infra/kubectl/kube-istio-*.yaml`, `kubeconform`, `yamllint`. Expected: no error
- [x] **Step 3:** Commit `feat(infra): open the public gateway on every node`
- [x] **Step 4 [operator]:** `istioctl install -f istio/istio-operator.yaml` with istioctl 1.32.2. Expected: three gateway pods on three nodes, two `istiod` on two nodes
- [x] **Step 5 [operator]:** Push. Expected: `kubectl -n istio-system get certificate public` is `Ready`
- [x] **Step 6 [operator]:** Ask every node from the PC, before any DNS change:

```powershell
foreach ($address in '89.106.75.197', '5.231.252.35', '5.249.161.53') {
  curl.exe -sS -o NUL -w "$address %{http_code} %{ssl_verify_result}`n" --resolve "test.cloud.rjst.de:443:$address" https://test.cloud.rjst.de/
}
```

Expected: `404 0` three times (valid certificate, no app yet), and the log of each gateway pod shows the public address of the PC as `client_ip`

- [x] **Step 7 [operator]:** DNS at Hetzner, TTL 60: `*.cloud.rjst.de`, `rt-games.de` and `www.rt-games.de` get all three addresses, `vpn.rjst.de` gets 5.231.252.35, `proxy.rjst.de` is deleted. Expected: `Resolve-DnsName test.cloud.rjst.de -Server 1.1.1.1` lists three addresses

### Task 3: NetBird server

**Files:** Create `kube-netbird-server.yaml`, `secrets/netbird-server.yaml`, `tests/netbird/server-test.sh`. Modify `secrets/namespaces.yaml` (`netbird-server`), `ansible/group_vars/all/main.yml`

**Interfaces:**
- Consumes: `istio-system/public`
- Produces: volume `netbird-server/netbird-server-data` with `store.db`, `idp.db` and `events.db`; Secret `netbird-server` with `NB_AUTH_SECRET`, `NB_STORE_ENCRYPTION_KEY`, `NB_IDP_SESSION_COOKIE_ENCRYPTION_KEY` from `argocd/netbird-server#{auth_secret,store_encryption_key,session_cookie_key}`

`kube-netbird-server.yaml`:

- ConfigMap with `config.yaml` from `docker/netbird/config.yaml.template`: host `vpn.rjst.de`, no secrets (they come from the environment), `trustedHTTPProxies` and `trustedPeers` `10.42.0.0/16`
- Deployment `netbird-server`: one replica, `Recreate`, `nodeSelector` `nodecw02`, `hostPort` 3478/UDP, probes on the login path of port 80 (`/health` calls the public address, which only answers for a pod that is ready), limit 256Mi. Volume 5Gi `local-path`
- Service `netbird-server`: port `http` 80 and port `grpc` 81, both to container port 80. Istio only speaks HTTP/2 to the pod on a port named `grpc`. Metrics (9090) and health (9000) are in no Service
- Deployment and Service `netbird-dashboard` with the values of `docker/netbird/dashboard.env`, limit 128Mi
- VirtualService `vpn` on `istio-system/public`, no timeouts:

| Path | Target |
|---|---|
| `/signalexchange.SignalExchange/`, `/management.ManagementService/` | `netbird-server:81` |
| `/relay`, `/ws-proxy/`, `/api`, `/oauth2` | `netbird-server:80` |
| everything else | `netbird-dashboard:80` |

- [x] **Step 1: Write `server-test.sh`** (k3d with Istio from `istio/istio-operator.yaml` scaled to one node, the manifests of this repository with the name of the test node, a throwaway CA, two containers with the NetBird client). Assertions:
  - `/api/setup` through the gateway answers 403, also as `//api/setup` and with the header `Host: vpn.rjst.de:443`; through a port-forward it creates the owner
  - `/` shows the dashboard, `/oauth2/.well-known/openid-configuration` names the issuer `https://vpn.rjst.de/oauth2`, `/metrics` does not return metrics
  - both clients join with a setup key, `netbird status -d` shows management, signal, relay and STUN as available, and they reach each other
  - after 6 minutes without traffic the server log shows no new connection of either client
  - with the UDP ports between the clients blocked they still reach each other, now `Relayed`
  - with the server scaled to 0, the running connection stays. What a client does that restarts meanwhile is only printed: the answer goes into `docs/netbird.md`
- [x] **Step 2: Run it.** Expected: FAIL, the manifests do not exist
- [x] **Step 3: Write the manifests**
- [x] **Step 4:** Run the test, `shellcheck`, `kubeconform`, `yamllint`. Expected: pass
- [x] **Step 5:** `host_config.nodecw02.firewall_rules`: `{ port: 3478, proto: udp, comment: "STUN of the NetBird server" }`. Syntax check. Expected: pass
- [x] **Step 6:** Commit together with Task 4

The push follows in Task 4: the server must not start before its backup exists.

### Task 4: Backup, restore and first start

**Files:** Create `kube-netbird-backup.yaml`, `tests/netbird/backup-test.sh`. Modify `kube-netbird-server.yaml` (init container), `secrets/netbird-server.yaml`, `secrets/storage.yaml`, `scripts/storage/check_repositories.sh`, `kube-backup-check.yaml`, `storage/identities.json` (`repositories`), `scripts/vault/generated-secrets.txt`, `docs/backup-services.md`, `docs/backups.md`

**Interfaces:**
- Consumes: volume `netbird-server-data`
- Produces: Secret `netbird-backup` (`RESTIC_PASSWORD` from `docker/restic-backup#RESTIC_PASSWORD_NETBIRD`, S3 keys of the identity `netbird`), repository `netbird/restic`, tag `netbird`

- `backup.sh`: CronJob `netbird-backup`, `45 2 * * *` UTC, same image and pattern as `vault-backup`. Every `*.db` in the volume with `sqlite3 -cmd '.timeout 10000' <file> "VACUUM INTO '<copy>'"` and `PRAGMA integrity_check`, all other files as they are. The GeoLite2 and geonames files stay out, the server loads them again. `restic unlock`, never `init`; keeps 14 daily, 8 weekly, 6 monthly
- `restore.sh`: init container with `restic/restic:0.19.1`. `store.db` exists: end at once, without network. `RESTORE_SNAPSHOT=none`: start empty, the value of the first start. Otherwise restore this snapshot; repository not readable or no snapshot: exit code 1, because during a restore of RustFS the repository exists before its snapshots
- `check_repositories.sh`: `netbird/restic` with `RESTIC_PASSWORD_NETBIRD`

- [x] **Step 1: Write `backup-test.sh`** (Docker: RustFS, the real server image, the scripts read from the ConfigMap). Assertions:
  - a backup during constant writes through the API succeeds, every copy passes `integrity_check`, the server log has no `database is locked`
  - after deleting the volume, `restore.sh` brings back the owner and the setup key, the login works
  - a filled volume stays unchanged, also without network
  - an empty volume and a stopped RustFS: exit code not 0, the volume stays empty
  - an empty volume and a repository without a snapshot: exit code not 0; with `none` exit code 0
  - a missing repository makes the backup fail, none is created
- [x] **Step 2: Run it.** Expected: FAIL, the scripts do not exist
- [x] **Step 3: Implement**, extend `tests/storage/offsite-test.sh` by the new repository
- [x] **Step 4:** Run both NetBird tests, the tests in `tests/storage/`, `shellcheck`, `kubeconform`, `yamllint`. Expected: pass
- [x] **Step 5:** Commit `feat(infra): run the NetBird server in the cluster`
- [x] **Step 6 [operator]:** Before the push, in this order. A missing key would stop the rendering of all Secrets, a missing repository the offsite sync:

| Step | Expected |
|---|---|
| new values for `argocd/netbird-server` (three keys) and `docker/restic-backup#RESTIC_PASSWORD_NETBIRD`. The encryption key is `openssl rand -base64 32`, the cookie key `openssl rand -hex 16` | the keys exist. Encryption key and restic password are also in KeePass |
| `restic init` of `netbird/restic` from a throwaway pod | `created restic repository` |
| port 3478/UDP in the panel of the hoster for `nodecw02`, then Ansible `--tags firewall` there | `ufw status` lists 3478/udp |

- [x] **Step 7 [operator]:** Push Tasks 3 and 4. Expected: `netbird-server` runs on `nodecw02`, its init container reports the empty start, `https://vpn.rjst.de/api/setup` answers 403
- [x] **Step 8 [operator]:** Create the owner through `kubectl -n netbird-server port-forward svc/netbird-server 8080:80` with a POST to `/api/setup` (email, name and password from a prompt), log in at `https://vpn.rjst.de`, switch on `Settings > Authentication > Local MFA`. Expected: the next login asks for the code
- [ ] **Step 9 [operator]:** Run `netbird-backup`, `check-backup` and `offsite-sync-backup` once by hand. Expected: all `Complete`, `netbird/restic` is in `/Backups/nodecw`
- [x] **Step 10 [operator]:** Push the commit that sets `RESTORE_SNAPSHOT` to `latest`. Expected: the server restarts once, its init container reports `unchanged`

### Task 5: Operator, internal gateway and devices

**Files:** Move out of `parked/`: `helm/kube-netbird-operator.yaml`, `helm/istio-internal-gateway.yaml`, `kube-istio-internal.yaml`, `kube-gw-argocd.yaml`, `kube-netbird-{access,apiproxy,dns,router}.yaml`, `secrets/netbird-mgmt-api-key.yaml` and the namespace `netbird`. Modify `kube-coredns-custom.yaml` (comment about `server.lan`)

**Interfaces:**
- Consumes: ClusterIssuer `letsencrypt`, the running server
- Produces: groups `k8s-users`, `kubernetes-services`, `kubernetes-dns`, `k8s-dns-clients`, `k8s-cluster-admins`, `k8s-api-proxy`, `k8s-nodes`; `https://vault.pcloud.rjst.de`, `https://argocd.pcloud.rjst.de`; ClusterProxy `nodecw`

- Operator: `managementURL: https://vpn.rjst.de`. Internal gateway: `replicaCount: 2` with anti-affinity. Router: `replicas: 2`
- `kube-netbird-apiproxy.yaml`: every `k8sdev` becomes `nodecw`
- `kube-netbird-access.yaml`: new group `k8s-nodes` for the three nodes
- The zone `server.lan` is not created again: the nodes are reached by the name that NetBird gives every peer

- [x] **Step 1:** Move and change the files. `grep -rnE "k8sdev|docker01|proxy\.rjst\.de" kubernetes/infra kubernetes/secrets`. Expected: no hit
- [x] **Step 2:** `helm template` of both charts with their values, `istioctl analyze`, `kubeconform`, `yamllint`. Expected: no error, two replicas each
- [x] **Step 3:** Commit `feat(infra): connect the internal gateway to NetBird`
- [x] **Step 4 [operator]:** In the dashboard: service user `kubernetes-operator` (admin) with a token, zone `nb.pcloud.rjst.de`. Token into `argocd/netbird#api_key`, its expiry date into the calendar. Expected: the old value is overwritten **before** the push
- [x] **Step 5 [operator]:** Push. Expected: all Applications `Healthy`, certificate `pcloud-wildcard` `Ready`, seven groups in the dashboard, two router peers and one proxy peer connected
- [x] **Step 6 [operator]:** In the dashboard, as in `docs/netbird.md`, "Configuration for Kubernetes": the nameserver group for `pcloud.rjst.de` (10.43.0.10), four policies (`k8s-users` to `k8s-nodes` on TCP 22, `k8s-users` to `kubernetes-services`, `k8s-dns-clients` to `kubernetes-dns`, `k8s-cluster-admins` to `k8s-api-proxy`), your user into `k8s-cluster-admins`. Delete the policy `Default` (everyone to everyone)
- [ ] **Step 7 [operator]:** Join the PC, then every other device, and put each into `k8s-users` and `k8s-dns-clients`:

```powershell
netbird down
netbird up --management-url https://vpn.rjst.de
Resolve-DnsName vault.pcloud.rjst.de
curl.exe -I https://vault.pcloud.rjst.de
netbird kubernetes write-kubeconfig nodecw
kubectl --context nodecw get nodes
```

Expected: the ClusterIP of `gw-vault`, an answer from Vault with a valid certificate, three nodes. On a phone: open Vault in the browser and note in `docs/netbird.md` whether Android and iOS use the match domain

- [x] **Step 8 [operator]:** Update test: delete the pod `netbird-server` while the PC is connected. Expected: the client reconnects by itself. Seen with the restart of `nodecw02` instead (Task 6): it does. Vault is gone meanwhile, the router pods are only reached through the relay

### Task 6: Nodes in NetBird

**Files:** Modify `ansible/group_vars/all/main.yml`, `ansible/roles/netbird/tasks/main.yml`, `docs/ansible.md`

**Interfaces:** Consumes the group `k8s-nodes` and the policy to TCP 22 of Task 5.

- `netbird_hosts: "{{ k3s_hosts }}"`, `netbird_management_url: https://vpn.rjst.de`. The hint of the role for the join names `--disable-dns --disable-client-routes` as well
- The role `firewall` leaves an active UFW active while a node has not joined yet, SSH on the public address stays open

- [x] **Step 1:** Change the files, syntax check, `tests/k3s_nodes.yml` for all nodes. Expected: pass
- [x] **Step 2:** Commit `feat(ansible): join the nodes to NetBird`
- [x] **Step 3 [operator]:** Port 51821/UDP in the panel of the hoster for all nodes, a setup key for three uses with the automatic group `k8s-nodes` in the dashboard, push
- [x] **Step 4 [operator]:** One node after the other over its public address, `nodecw02` last: run the playbook, write the key into a file that only root can read, then join and delete the file:

```bash
netbird up --setup-key-file /root/netbird-setup-key --management-url https://vpn.rjst.de --wireguard-port 51821 --disable-dns --disable-client-routes
rm /root/netbird-setup-key
```

Expected after each: `netbird status` is connected, `/etc/resolv.conf` is unchanged, `ip route` has no route to `10.43.0.0/16` over `wt0`, the node is `Ready`, `ufw status` is active

- [ ] **Step 5 [operator]:** From the PC: `ssh root@nodecw01.rjst.internal` and the other two (the DNS domain of NetBird is `rjst.internal`). Expected: login, `netbird status -d` shows `P2P`. Then revoke the setup key and switch off the expiry of the login for the three peers
- [x] **Step 6 [operator]:** Restart `nodecw02`, the node of the server. Expected: the node is `Ready` and its pods run before NetBird answers, afterwards all three nodes connect by themselves

### Task 7: Documentation and cleanup

**Files:** Rewrite `docs/netbird.md`. Modify `docs/{kubernetes,ansible,vault,backup-services}.md`, `README.md`, `AGENTS.md`, `renovate.json`, `docs/concepts/k3s-three-nodes.md` (nodes in NetBird, backup), the roadmap (part 3 done; part 4: `gw-forgejo` with a fixed ClusterIP and the entry in `/etc/hosts` of the nodes; part 7: without the gateways that are spread already). Delete `docker/`, `scripts/netbird/`

- `docs/netbird.md` describes: update (run `netbird-backup`, then merge), way back after an update (revert, `RESTORE_SNAPSHOT` on the snapshot before it, delete the volume), move to another node (`nodeSelector`, delete the volume, A record, port 3478 in UFW and panel), the results of the tests
- `renovate.json`: server and dashboard stay in one group, now for `kube-netbird-server.yaml`. The rules for plain tags, Traefik and CrowdSec go

- [x] **Step 1:** Delete and adapt
- [x] **Step 2:** `grep -rniE "docker/netbird|scripts/netbird|proxy\.rjst\.de|crowdsec" --exclude-dir=concepts --exclude-dir=superpowers .` Expected: only `kubernetes/parked/`
- [x] **Step 3:** Ansible syntax check and `tests/k3s_nodes.yml` for all nodes, `yamllint`, all tests of this plan. Expected: pass
- [x] **Step 4:** Commit `chore: remove the former NetBird server`
- [ ] **Step 5 [operator]:** Push. Ansible `--check --diff` on one node. Expected: no change to the firewall. Then remove from Vault: `docker/netbird`

## Gate to part 4

- Vault opens on a device by its name, `kubectl` and SSH to every node work through NetBird
- Every public host answers on all three nodes with a valid certificate
- A pod on **each** node reaches `https://vpn.rjst.de`, also on `nodecw02`, where the request goes back to its own node
- One night with `netbird-backup` in it and without a failed job
