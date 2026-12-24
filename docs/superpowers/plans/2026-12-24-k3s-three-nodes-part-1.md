# Three-Node Cluster Part 1: Prepare the Cluster - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `k8sdev01` runs on its public node address and `nodecw02` has joined as an agent that takes no apps yet, after the backups were proven to be restorable from pCloud alone.

**Architecture:** The Ansible roles learn more than one node: a map of node addresses decides `node-ip`, the join and the firewall rules between the nodes. The new server is first a test bench for the disk, the restore and a rehearsal of the address change, then it is reinstalled and joins. A taint keeps every app away from it until part 5.

**Tech Stack:** k3s v1.37.4+k3s1, Ansible (runs locally on each host from `/root/gitops/ansible`), UFW, Argo CD, RustFS, restic, rclone, fio

**Spec:** `docs/concepts/k3s-three-nodes.md`, order of all parts: `docs/superpowers/plans/2026-12-24-k3s-three-nodes-roadmap.md`

## Global Constraints

- Host names: `k8sdev01` (until part 7), `nodecw02`. OS of new hosts: Debian 13
- Cluster ports 6443, 2379-2380, 10250 TCP and 51820 UDP are open only for the other nodes
- SSH with key only is open on the public IP of every host (emergency access without NetBird)
- etcd: `heartbeat-interval=1000`, `election-timeout=10000`. Leader election stays 60/45/5 s
- `flannel-backend: wireguard-native` stays, no `traefik`, no `servicelb`
- No secret in Git, in logs or in the chat. Tokens are placed by hand
- **[operator]** marks steps that touch a host, the cluster, Vault, ZAP or a merge: they need the operator's approval or hand
- Files in English, commits in Conventional Commits, one pull request per task that changes files, nothing is pushed or merged without a request

## Review Focus

- `nodecw02` reboots while `k8sdev01` is down: the agent must reconnect on its own afterwards (test in Task 7)
- The playbook runs on `k8sdev01` before the address change was done by hand: it must refuse and change nothing (test in Task 4)
- The playbook runs on `nodecw02` without the token file: it must stop with a clear message before k3s is installed (test in Task 7)
- A public IP is changed by ZAP later: `docs/ansible.md` must say that the address procedure is needed again (Task 6)
- RustFS is down when an etcd snapshot is due: the local snapshot must still be written (test in Task 2)

---

### Task 1: Facts and capacity

**Files:**
- Modify: `docs/setup.md` (table "Überblick", German file)

**Interfaces:**
- Produces: `IP_K8SDEV01` (public IPv4 of `k8sdev01`) for Tasks 4 to 7, go or no-go for one Colossus carrying both servers

- [ ] **Step 1 [operator]: Read the hardware of both hosts**

Run on `k8sdev01` and `docker01`: `nproc; free -g; lsblk; df -h /; ip -4 route get 1.1.1.1`
Expected: 16 CPUs, about 62 GB RAM, 640 GB disk. `src` in the last line is the public IP. If `df` still shows the old size (200 or 300 GB), the partition was not grown after the upgrade: grow it before Task 6.

- [ ] **Step 2 [operator]: Read the 7-day peaks in Grafana (Explore, Prometheus)**

```promql
max_over_time((node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes)[7d:5m]) / 2^30
max_over_time((sum by (instance) (rate(node_cpu_seconds_total{mode!="idle"}[5m])))[7d:5m])
node_filesystem_size_bytes{mountpoint="/"} / 2^30 - node_filesystem_avail_bytes{mountpoint="/"} / 2^30
```

Go: the sum of both hosts is at most 45 GB RAM, 12 cores and 450 GB disk (about 70 % of one Colossus). No-go: stop and discuss what stays on `docker01` longer.

- [ ] **Step 3: Correct the hardware columns of both hosts in `docs/setup.md`** with the values of Step 1

- [ ] **Step 4: Commit** `docs: update the hardware of both servers`

### Task 2: etcd snapshots leave the node

etcd snapshots contain every Kubernetes Secret in plain text. They go to RustFS on `docker01`, but **not** to pCloud: after a total loss the cluster is rebuilt from Git and the Vault backup.

**Files:**
- Modify: `docker/rustfs/identities.json`
- Create: `kubernetes/secrets/k3s-etcd-snapshot-s3-config.yaml`
- Modify: `ansible/group_vars/all/main.yml` (`host_config.k8sdev01.k3s_config`)
- Modify: `docs/backups.md` ("Not covered", restore), `docs/ansible.md` (row "Etcd")

**Interfaces:**
- Produces: bucket and identity `k3s-etcd`, Secret `kube-system/k3s-etcd-snapshot-s3-config`

- [ ] **Step 1: Declare bucket and identity in `identities.json`**

Bucket `k3s-etcd`, identity `{ "name": "k3s-etcd", "access": "readwrite", "buckets": ["k3s-etcd"] }`. Do **not** add the bucket to `offsite-sync` or `restic-backup`.

Run: `jq -e '(.buckets | index("k3s-etcd")) and ([.identities[] | select(.name == "offsite-sync") | .buckets[]] | index("k3s-etcd") | not)' docker/rustfs/identities.json`
Expected: `true`

- [ ] **Step 2 [operator]: Create bucket and keys**

After the merge, on `docker01`: `cd /root/gitops && git pull && sudo scripts/docker/setup-rustfs.sh --dry-run`, then without `--dry-run`. Expected: the test of the identity `k3s-etcd` passes. Then check that the next offsite sync ends without an error: `docker logs offsite-sync --since 24h`.

- [ ] **Step 3 [operator]: Copy the keys for the cluster, before the pull request of Step 4 is merged**

`vault kv put argocd/k3s-etcd-snapshot s3_access_key=... s3_secret_key=...` with the values of `docker/s3/k3s-etcd`. Without this path the whole Application `secrets` does not render.

- [ ] **Step 4: Create the Secret manifest**

Take over `gitops-prod/kubernetes/secrets/k3s-etcd-snapshot-s3-config.yaml` with `etcd-s3-folder: gitops` and a comment that fits this repository.

Run: `kubeconform -strict -ignore-missing-schemas kubernetes/secrets/k3s-etcd-snapshot-s3-config.yaml && yamllint kubernetes/secrets/k3s-etcd-snapshot-s3-config.yaml`
Expected: no error

- [ ] **Step 5: Add to `k3s_config` of `k8sdev01`:** `etcd-s3: true`, `etcd-s3-config-secret: k3s-etcd-snapshot-s3-config`

- [ ] **Step 6: Update both docs**, including the reason why the bucket is not in pCloud, then commit `feat(k3s): store the etcd snapshots on RustFS`

- [ ] **Step 7 [operator]: Apply and test on `k8sdev01`**

`ansible-playbook -i inventory.ini site.yml --tags k3s --check --diff` shows only the two new keys, then apply (k3s restarts once). Then `k3s etcd-snapshot save --name test-s3` and `k3s etcd-snapshot list`.
Expected: `test-s3` is listed twice, as `file://` and as `s3://`.

- [ ] **Step 8 [operator]: Test with RustFS stopped**

On `docker01` `docker stop rustfs`, on `k8sdev01` `k3s etcd-snapshot save --name test-no-s3`, then `docker start rustfs`.
Expected: the local file exists in `/var/lib/rancher/k3s/server/db/snapshots`, only the upload failed.

- [ ] **Step 9 [operator]: Save the server token** (`/var/lib/rancher/k3s/server/token`) in the password manager. A snapshot cannot be restored without it.

### Task 3: New server as test bench

**Files:**
- Create: `docs/concepts/k3s-three-nodes-measurements.md` (disk, restore, rehearsal: date, command, result)

**Interfaces:**
- Consumes: pCloud `rclone.conf`, restic passwords and Vault unseal keys from the password manager
- Produces: `IP_NODECW02`, go or no-go for the disk, a proven restore, corrected steps for Task 6

- [ ] **Step 1 [operator]: Order the third Colossus** at the same location as the other two, monthly and not Lifetime, Debian 13, SSH key of the operator

- [ ] **Step 2 [operator]: Measure the disk**, three times over a day

```bash
apt-get install -y fio
fio --name=etcd --ioengine=sync --rw=write --bs=2300 --size=22m --fdatasync=1 --directory=/var/tmp
fio --name=qd1 --ioengine=sync --rw=write --bs=4k --size=1g --fdatasync=1 --runtime=60 --time_based --directory=/var/tmp
```

Go: `fdatasync` p99 at most 45 ms (the worst value known from the other servers) and max below 10 s (the election timeout). No-go: ask ZAP for another host before anything else.

- [ ] **Step 3 [operator]: Measure the way to `k8sdev01`:** `ping -c 100 IP_K8SDEV01`. Go: average below 5 ms, no loss.

- [ ] **Step 4 [operator]: Restore every repository from pCloud only**

Install `restic` and `rclone`, take `rclone.conf` and the passwords from the password manager, nothing from the servers.

```bash
for repository in backups/docker databases/restic vault/raft netbird/restic forgejo/restic; do
  restic -r "rclone:pCloud:/Backups/s3/$repository" restore latest --target "/root/restore/$repository"
done
```

restic asks for the password of each repository. Expected: five restores without an error, each snapshot at most two days old (`netbird` as old as the last manual run: make a new one first with `netbird_backup.sh`).

- [ ] **Step 5 [operator]: Prove that the data is usable**

| Data | Check | Expected |
|---|---|---|
| PostgreSQL | install PostgreSQL 18 with `pg_partman` and `pg_cron` from the PGDG repository, create the roles of `postgresql/globals.sql`, load `keycloak.sql` and `forgejo.sql` with `ON_ERROR_STOP=on` | no error; the number of rows in `user_entity` (keycloak) and `repository` (forgejo) matches the live databases |
| Vault | local `vault server` with an empty Raft store, `vault operator raft snapshot restore -force`, unseal with the keys from the password manager | `vault kv list argocd` shows the known names |
| Forgejo | file tree of the snapshot | the bare repositories are there, `git fsck` of one is clean |
| NetBird | `sqlite3 store.db 'PRAGMA integrity_check'` | `ok` |
| Valheim | `find` from `docs/backups.md`, section "Game servers" | newest world files are not empty |

No-go: any failed line is fixed and repeated before Task 6.

- [ ] **Step 6 [operator]: Rehearse the address change** on this server

Copy the k3s role settings by hand: k3s v1.37.4+k3s1 with `cluster-init`, `node-ip: 10.254.0.1` on `dummy0`, `flannel-backend: wireguard-native`, one test Deployment with a `local-path` volume. Then follow `docs/ansible.md`, "Change the node address", in the direction dummy address to public IP, with the `etcd-arg` values of the Global Constraints added in the same step.
Expected: the node is `Ready` with the public IP as `INTERNAL-IP`, the Deployment runs and its volume still has its data. Write down the duration and every deviation from the documented steps.

- [ ] **Step 7: Write the results into the measurements file**, commit `docs: record the measurements of the third server`

- [ ] **Step 8 [operator]: Reinstall the server** in the ZAP panel (Debian 13): it held restored secrets in plain text and a test cluster

### Task 4: Ansible knows more than one node

**Files:**
- Modify: `ansible/group_vars/all/main.yml`
- Modify: `ansible/roles/k3s/defaults/main.yml`, `tasks/main.yml`, `handlers/main.yml`
- Create: `ansible/tests/k3s_nodes.yml`

**Interfaces:**
- Consumes: `IP_K8SDEV01` (Task 1), `IP_NODECW02` (Task 3)
- Produces in `group_vars`:
  - `k3s_node_addresses`: map of host name to public IPv4, with `k8sdev01` and `nodecw02`
  - `k3s_first_server: k8sdev01`, `k3s_agent_hosts: [nodecw02]`
  - `k3s_node_ip`: address of `_scope_host` from the map
  - `k3s_is_agent`: bool, `_scope_host in k3s_agent_hosts`
  - `k3s_service`: `k3s-agent` for agents, otherwise `k3s`
  - `k3s_join_config`: for agents `{server: https://<address of k3s_first_server>:6443, token-file: /etc/rancher/k3s/cluster-token}`, otherwise `{}`
  - `k3s_peer_ports` and `_k3s_peer_firewall_rules`: as in `gitops-prod/ansible/group_vars/all/main.yml`, plus `10249/tcp` (kube-proxy metrics)
  - `firewall_rules`: rules of the host plus the peer rules (only for `k3s_hosts`)

- [ ] **Step 1: Write the failing test `ansible/tests/k3s_nodes.yml`**

A play on `localhost` without facts and without `become` that loads `../group_vars/all/main.yml` with `vars_files` and has one `assert` task per host, chosen with `-e _scope_host=<name>`:

```yaml
# k8sdev01
- k3s_node_ip == k3s_node_addresses['k8sdev01']
- not k3s_is_agent
- k3s_service == 'k3s'
- k3s_join_config == {}
- k3s_config['etcd-arg'] == ['heartbeat-interval=1000', 'election-timeout=10000']
- firewall_rules | selectattr('from_ip', 'defined') | selectattr('from_ip', 'equalto', k3s_node_addresses['nodecw02']) | list | length == k3s_peer_ports | length
- firewall_rules | selectattr('from_ip', 'undefined') | selectattr('port', 'equalto', 22) | list | length == 1
# nodecw02
- k3s_is_agent
- k3s_service == 'k3s-agent'
- k3s_join_config.server == 'https://' ~ k3s_node_addresses['k8sdev01'] ~ ':6443'
- "'cluster-init' not in k3s_config and 'etcd-arg' not in k3s_config and 'disable' not in k3s_config"
- k3s_config['node-taint'] == ['nodecw.rjst.de/joining=true:NoSchedule']
- firewall_rules | selectattr('from_ip', 'defined') | selectattr('from_ip', 'equalto', k3s_node_addresses['k8sdev01']) | list | length == k3s_peer_ports | length
# docker01
- firewall_rules | selectattr('from_ip', 'defined') | selectattr('from_ip', 'in', k3s_node_addresses.values() | list) | list | length == 0
```

- [ ] **Step 2: Run it**

There is no Ansible on the PC: run it in a container with Ansible or in a checkout of the branch on `docker01` (writes nothing).
Run: `for host in k8sdev01 nodecw02 docker01; do ansible-playbook -i inventory.ini tests/k3s_nodes.yml -e _scope_host=$host || break; done`
Expected: FAIL, `k3s_node_addresses` is undefined

- [ ] **Step 3: Implement the variables**

- `nodecw02` joins the lists `node_exporter_hosts`, `node_exporter_pvc_usage_hosts`, `firewall_hosts`, `netbird_hosts`, `k3s_hosts`
- `host_config` of `k8sdev01`, `docker01` and `nodecw02`: rule `{ port: 22, proto: tcp, comment: "SSH with key, emergency access without NetBird" }`
- `host_config.k8sdev01.k3s_config`: `etcd-arg` with the two values
- `host_config.nodecw02`: the rules for the pod CIDR, the service CIDR, 80 and 443 as on `k8sdev01`; `k3s_config` with `kube-proxy-arg: [metrics-bind-address=0.0.0.0]` and `node-taint` only, an agent does not know the server flags

- [ ] **Step 4: Implement the role**

- `k3s_node_ip` and `k3s_node_interface` leave `defaults/main.yml`. The unit `k3s-node-address.service`, its template and the tag `k3s_node_address` are removed; new tasks stop, disable and delete the unit **after** the check of the `node-ip`
- `INSTALL_K3S_EXEC` is `agent` for agents, otherwise `server`
- Handler, final service task and the check of the unit flags use `k3s_service`
- Agents: an `assert` before the installation that `/etc/rancher/k3s/cluster-token` exists, message: `/etc/rancher/k3s/cluster-token is missing. Place the token of k8sdev01 by hand first (docs/ansible.md, 'Add a node').`
- `config.yaml` is `{'node-ip': k3s_node_ip}` combined with `k3s_join_config` and `k3s_config`
- The `assert` on a changed `node-ip` stays and moves **before** the installation and before every other change of the role

- [ ] **Step 5: Run the test of Step 2 again.** Expected: PASS for all three hosts. Then `ansible-playbook -i inventory.ini site.yml --syntax-check` and `yamllint ansible/group_vars ansible/roles/k3s ansible/tests`, no error

- [ ] **Step 6 [operator]: Prove the guard on `k8sdev01`**, still with the old address, in a checkout of the branch: `ansible-playbook -i inventory.ini site.yml --tags k3s --check`
Expected: it stops with "The node-ip in /etc/rancher/k3s/config.yaml differs from k3s_node_ip", nothing is changed

- [ ] **Step 7: Commit** `feat(ansible): support several k3s nodes`

### Task 5: Emergency access

- [ ] **Step 1 [operator]: Merge Task 4**, then on `docker01` and `k8sdev01` `git pull` and `ansible-playbook -i inventory.ini site.yml --tags firewall --check --diff`, then apply
Expected: the only new rules are SSH on both hosts and the peer rules for `nodecw02` on `k8sdev01`

- [ ] **Step 2 [operator]: Test from the PC with NetBird switched off:** `ssh root@<public IP>` for both hosts
Expected: login with the key. `ssh -o PubkeyAuthentication=no root@<public IP>` is refused without a password prompt

- [ ] **Step 3 [operator]: Open the ZAP console of both hosts once** and check that a login is possible

### Task 6: Node address of `k8sdev01`

Window: 30 minutes, all apps are down for some of it. Not at the time of the backups (02:00 to 06:00 UTC).

**Files:**
- Modify: `docs/ansible.md` (row "Node address", sections "Change the node address" and "Change the public IP")
- Modify: `kubernetes/monitoring/helm/prometheus.yaml` (four `endpoints` lists and the comment above the first)

**Interfaces:**
- Consumes: the corrected steps of Task 3 Step 6, `IP_K8SDEV01`

- [ ] **Step 1: Prepare the pull request**

- `prometheus.yaml`: `10.254.0.1` becomes `IP_K8SDEV01` in all four lists
- `docs/ansible.md`: the `node-ip` is the public IP; the procedure with the steps proven in the rehearsal; a changed public IP now needs the same procedure

Run: `grep -rn "10\.254\.0\.1" ansible kubernetes docs --include=*.y*ml --include=*.md | grep -v docs/concepts | grep -v docs/superpowers`
Expected: no line. Then `yamllint kubernetes/monitoring/helm/prometheus.yaml`. Commit `feat(k3s): use the public address as node address`

- [ ] **Step 2 [operator]: Before the window:** the gates of Task 3 are passed, `kubectl get applications -n argocd` shows all `Synced` and `Healthy`, a second SSH session over the public IP is open

- [ ] **Step 3 [operator]: Do the procedure**

Snapshot with the name `before-node-ip`, then the rehearsed steps with `IP_K8SDEV01` and the two `etcd-arg` values.
Expected: `kubectl get nodes -o wide` shows `IP_K8SDEV01` as `INTERNAL-IP`, `kubectl get --raw /healthz/etcd` answers `ok`
Stop rule: not `Ready` 20 minutes after the start, restore the snapshot with the old `node-ip`.

- [ ] **Step 4 [operator]: Merge the pull request, run the role**

`ansible-playbook -i inventory.ini site.yml --tags k3s --check --diff`: only the removal of the unit `k3s-node-address`. Apply, then `ip link delete dummy0` if it still exists.

- [ ] **Step 5 [operator]: Check**

- Vault is unsealed, all Applications are `Healthy`, no pod is stuck
- `curl -I https://rjst.de` from outside, `https://grafana.pcloud.rjst.de` through NetBird, login through Keycloak
- Prometheus, "Targets": `kube-etcd`, `kube-scheduler`, `kube-controller-manager` and `kube-proxy` are up
- From outside NetBird the ports 6443, 2379, 2380, 10250, 10257, 10259 and 2381 of `IP_K8SDEV01` time out (`Test-NetConnection` from the PC with NetBird off)
- Reboot the host once: everything comes back without help

### Task 7: `nodecw02` joins as agent

**Files:**
- Modify: `docs/ansible.md` (new section "Add a node"), `docs/setup.md` (table "Überblick"), `README.md` (host table)
- Modify: `kubernetes/monitoring/helm/prometheus.yaml` (`kubeProxy.endpoints`, target of the job `node-exporter`)

**Interfaces:**
- Consumes: roles of Task 4, `k3s_agent_hosts`

- [ ] **Step 1: Write the section "Add a node"** with the steps below, and the changes of the other files: `IP_NODECW02` in `kubeProxy.endpoints`, target `nodecw02.server.lan:9100` next to `k8sdev01`. Commit `feat(k3s): add nodecw02 as agent`

- [ ] **Step 2 [operator]: Base setup:** `hostnamectl set-hostname nodecw02`, install `ansible` and `git`, clone the repository to `/root/gitops`, run `site.yml` once
Expected: it stops at the `assert` for `/etc/rancher/k3s/cluster-token`, `/usr/local/bin/k3s` does not exist

- [ ] **Step 3 [operator]: Join NetBird** with a one-time setup key and `--wireguard-port 51821`. Put the peer into the group `k8s-users`, **not** into `k8s-dns-clients` (CoreDNS would loop, `docs/netbird.md`), and into the policies that let `k8sdev01` reach `docker01`

- [ ] **Step 4 [operator]: Place the token** of `/var/lib/rancher/k3s/server/node-token` (from `k8sdev01`) with `install -D -m 600 /dev/stdin /etc/rancher/k3s/cluster-token`, run `site.yml` again

- [ ] **Step 5 [operator]: Check the node**

`kubectl get nodes -o wide`: `nodecw02` is `Ready` with `IP_NODECW02`. `kubectl describe node nodecw02` shows the taint `nodecw.rjst.de/joining=true:NoSchedule`, and `kubectl get pods -A --field-selector spec.nodeName=nodecw02` lists no app.

- [ ] **Step 6 [operator]: Check the pod network with a temporary pod** on `nodecw02` (nodeName set, toleration for the taint, deleted afterwards)

| From the pod | Expected |
|---|---|
| `nslookup kubernetes.default` | answer from `10.43.0.10` |
| `curl -k https://kubernetes.default/healthz` | any answer from the API server |
| `nslookup docker01.server.lan` and `nc -zv docker01.server.lan 5432` | open |
| download of a file of 100 MB from a pod on `k8sdev01` | complete, no hang (MTU of the tunnel) |
| the public address of `k8sdev01`, port 10250, from the internet | times out |

- [ ] **Step 7 [operator]: Test the reconnect**

Stop k3s on `k8sdev01` (`systemctl stop k3s`, running pods keep running), reboot `nodecw02`, wait until it is up, start k3s again.
Expected: `nodecw02` is `Ready` within 5 minutes without help

- [ ] **Step 8 [operator]: Merge the pull request**, check in Prometheus that the new targets are up, and that `docs/setup.md` shows both nodes

- [ ] **Step 9: Gate of the roadmap.** After 3 days: no unplanned `K3sRestarted`, both nodes `Ready`. Then the plan of part 2 (PostgreSQL) is written.

## Rollback

| Task | Way back |
|---|---|
| 2 | `git revert`, run the role again |
| 5 | move the SSH rule to `firewall_rules_removed`, run the role |
| 6 | snapshot `before-node-ip` with the old `node-ip`, `git revert` |
| 7 | `kubectl delete node nodecw02`, `k3s-agent-uninstall.sh` on the server, `git revert` |
