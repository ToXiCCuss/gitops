# Three-Node Cluster Part 1: Base of the New Cluster - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `nodecw01` runs a new, empty k3s cluster that Argo CD fills from the branch `project/nodecw`, and all backups were proven to be restorable from pCloud alone.

**Architecture:** The third server is first a test bench for disk and restore, then it is reinstalled as `nodecw01`. The Ansible roles learn the new nodes through a map of node addresses that decides `node-ip`, the join and the firewall rules between them. The old servers stay on `master`, the new cluster follows the branch `project/nodecw`; files that must not be deployed yet are in `kubernetes/parked/`.

**Tech Stack:** k3s v1.37.4+k3s1, Ansible (runs locally on each host from `/root/gitops/ansible`), UFW, Istio (`istioctl`), Argo CD (Helm), restic, rclone, fio

**Spec:** `docs/concepts/k3s-three-nodes.md`, order of all parts: `docs/superpowers/plans/2026-12-24-k3s-three-nodes-roadmap.md`

## Global Constraints

- Host names: `nodecw01` now, `nodecw02` and `nodecw03` in part 6. OS: Debian 13
- `node-ip` is the public IPv4. Cluster ports 6443, 2379-2380, 10250 TCP and 51820 UDP are open only for the other nodes
- SSH with key only is open on the public IP (emergency access without NetBird)
- etcd: `heartbeat-interval=1000`, `election-timeout=10000`. Leader election 60/45/5 s as on `k8sdev01`
- `flannel-backend: wireguard-native`, `disable: [traefik, servicelb]`
- Nothing changes on `k8sdev01` and `docker01` except the SSH rule of Task 4. Task 0 only reads, starts the backup jobs and stops Forgejo and Valheim for a short time
- No secret in Git, in logs or in the chat. Tokens are placed by hand
- **[operator]** marks steps that touch a host, a cluster, ZAP or a merge: they need the operator's approval or hand
- Files in English, Conventional Commits, one pull request per task that changes files, nothing is pushed or merged without a request

## Review Focus

- The playbook runs on `k8sdev01` after the change: it must report no change in the k3s role (test in Task 3)
- The playbook runs on `nodecw01` without the token file: it must stop before k3s is installed (test in Task 5)
- A file in `kubernetes/parked/` must not be deployed by any Application (test in Task 6)
- A node joins with the short token and trusts a foreign server: the role must refuse it (test in Task 3)
- `nodecw01` reboots: k3s, Istio and Argo CD must come back without help (test in Task 6)

---

### Task 0: Full backup of both servers

Comes before everything else. It changes no configuration, but Forgejo (1 to 2 minutes) and Valheim stop for a short time.

**Interfaces:**
- Produces: fresh snapshots of all five repositories in pCloud, a frozen copy that no sync overwrites, one encrypted archive per host with what no nightly backup holds

- [ ] **Step 1 [operator]: Check the password manager.** It must hold: restic passwords of `docker`, `databases`, `vault`, `netbird` and `forgejo`, the pCloud `rclone.conf`, Vault unseal keys and root token. Create one new passphrase for the archives of Step 2

- [ ] **Step 2 [operator]: Archive what no nightly backup holds** (host configuration, k3s with an etcd snapshot, NetBird identity). The archives contain secrets in plain text, so they are encrypted before they leave the host

```bash
# k8sdev01
k3s etcd-snapshot save --name before-move
export GPG_TTY=$(tty)
umask 077
tar -cz --ignore-failed-read /etc /var/lib/netbird /var/lib/rancher/k3s/server/token /var/lib/rancher/k3s/server/tls /var/lib/rancher/k3s/server/db/snapshots \
  | gpg --symmetric --cipher-algo AES256 --output /root/k8sdev01-before-move.tar.gz.gpg

# docker01
export GPG_TTY=$(tty)
umask 077
tar -cz --ignore-failed-read /etc /var/lib/netbird /var/spool/cron \
  | gpg --symmetric --cipher-algo AES256 --output /root/docker01-before-move.tar.gz.gpg
```

Test on each host: `gpg --decrypt /root/<host>-before-move.tar.gz.gpg | tar -tz | wc -l` prints a number above 100, and on `k8sdev01` the list has a file below `db/snapshots/`. Copy both files to the PC with `scp`. They go to pCloud in Step 5

- [ ] **Step 3 [operator]: Run every backup now, in this order.** The offsite sync is the last step of `backup-now.sh`, so everything else must be finished before it. Not between 02:00 and 06:00 UTC, when the nightly jobs run

```bash
# context of k8sdev01, check it first: kubectl config current-context
kubectl -n forgejo create job forgejo-backup-before-move --from=cronjob/forgejo-backup
kubectl -n vault create job vault-backup-before-move --from=cronjob/vault-backup
kubectl -n forgejo wait --for=condition=complete --timeout=60m job/forgejo-backup-before-move
kubectl -n vault wait --for=condition=complete --timeout=15m job/vault-backup-before-move

# docker01. NetBird is only backed up by hand, so its last snapshot can be weeks old
sudo netbird_backup.sh --background      # wait for the end: tail -f /var/log/netbird-backup.log
sudo scripts/docker/backup-now.sh --background      # tail -f /var/log/backup-now.log
```

Expected: both Jobs complete, the last line of `backup-now.log` is `Backups and offsite sync are done`

- [ ] **Step 4 [operator]: Check the snapshots in pCloud**, for `docker`, `databases`, `vault`, `netbird` and `forgejo`: `sudo scripts/docker/restore.sh --from pcloud snapshots <repository>`
Expected: the newest snapshot of each one is from today

- [ ] **Step 5 [operator]: Freeze this state.** The offsite sync mirrors the S3, so a later mistake there also reaches `Backups/s3`, and replaced files are gone after 30 days. First compare the free space with the size

```bash
docker exec offsite-sync rclone about pCloud:
docker exec offsite-sync rclone size pCloud:/Backups/s3
docker exec offsite-sync rclone copy pCloud:/Backups/s3 pCloud:/Backups/before-move
docker exec offsite-sync rclone check pCloud:/Backups/s3 pCloud:/Backups/before-move --one-way
docker cp /root/docker01-before-move.tar.gz.gpg offsite-sync:/tmp/
docker exec offsite-sync rclone copy /tmp/docker01-before-move.tar.gz.gpg pCloud:/Backups/before-move/hosts
docker exec offsite-sync rm /tmp/docker01-before-move.tar.gz.gpg
```

Upload the archive of `k8sdev01` from the PC to the same folder. Expected: `0 differences found`, both archives in `hosts`. `before-move` is deleted at the end of part 7, not earlier

- [ ] **Step 6 [operator]: Clean up:** delete both archives in `/root` of the hosts and the two Jobs `*-before-move`

That the data can be restored is proven in Task 2. What the inventory of Task 1 finds in no backup is added to `before-move` then.

### Task 1: Facts, capacity and inventory

**Files:**
- Modify: `docs/setup.md` (table "Überblick", German file)
- Create: `docs/concepts/k3s-three-nodes-inventory.md`

**Interfaces:**
- Produces: go or no-go for one Colossus carrying everything, the inventory for the runbook of part 5

- [ ] **Step 1 [operator]: Read the hardware of both hosts:** `nproc; free -g; lsblk; df -h /`
Expected: 16 CPUs, about 62 GB RAM, 640 GB disk (the docs still show the size before the upgrade)

- [ ] **Step 2 [operator]: Read the 7-day peaks in Grafana (Explore, Prometheus)**

```promql
max_over_time((node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes)[7d:5m]) / 2^30
max_over_time((sum by (instance) (rate(node_cpu_seconds_total{mode!="idle"}[5m])))[7d:5m])
(node_filesystem_size_bytes{mountpoint="/"} - node_filesystem_avail_bytes{mountpoint="/"}) / 2^30
```

Go: the sum of both hosts is at most 45 GB RAM, 12 cores and 450 GB disk (about 70 % of one Colossus). No-go: stop and discuss what is left out until part 6.

- [ ] **Step 3 [operator]: List what may be in no backup**

| Where | Command | Looked for |
|---|---|---|
| `k8sdev01` | `kubectl get pvc -A` | volumes besides Forgejo |
| `k8sdev01` | `kubectl get secrets -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,TYPE:.type,TRACKING:.metadata.annotations.argocd\.argoproj\.io/tracking-id,LABEL:.metadata.labels.app\.kubernetes\.io/instance` | Secrets that neither Argo CD, Helm nor an operator owns. Names only, never values |
| `k8sdev01` | `helm list -A`, `kubectl get ns` | releases and namespaces that are not in Git |
| `docker01` | `ls -la /root /root/docker /srv /etc/gitops`, `docker volume ls`, `systemctl list-timers`, `crontab -l` | files, volumes and jobs outside of the backup |
| `docker01` | `sudo -u postgres psql -l` and `\dx` per database | databases and extensions |
| NetBird dashboard (`proxy.rjst.de`) | pages Peers, Users, Policies, Groups, Networks, DNS, Reverse Proxy, Setup Keys | everything `docs/netbird.md` does not name: the new NetBird starts empty. Names only, no keys |

- [ ] **Step 4: Write the inventory file:** one row per item with the columns item, where, in which backup, what happens in the new cluster (restored, created again, dropped). No empty cell in the last column: ask the operator where it is unclear

- [ ] **Step 5: Correct the hardware columns in `docs/setup.md`**, commit `docs: add the inventory for the move to the new cluster`

### Task 2: New server as test bench

**Files:**
- Create: `docs/concepts/k3s-three-nodes-measurements.md` (date, command, result)

**Interfaces:**
- Consumes: pCloud `rclone.conf`, restic passwords and Vault unseal keys from the password manager
- Produces: public IPv4 of `nodecw01`, go or no-go for the disk, a proven restore

- [ ] **Step 1 [operator]: Order the third Colossus** at the same location as the other two, monthly and not Lifetime, Debian 13, SSH key of the operator

- [ ] **Step 2 [operator]: Measure the disk**, three times over a day

```bash
apt-get install -y fio
fio --name=etcd --ioengine=sync --rw=write --bs=2300 --size=22m --fdatasync=1 --directory=/var/tmp
fio --name=qd1 --ioengine=sync --rw=write --bs=4k --size=1g --fdatasync=1 --runtime=60 --time_based --directory=/var/tmp
```

Go: `fdatasync` p99 at most 45 ms (the worst value known from the other servers) and max below 10 s (the election timeout). No-go: ask ZAP for another host before anything else.

- [ ] **Step 3 [operator]: Measure the way to both old servers:** `ping -c 100 <public IP>`. Go: average below 5 ms, no loss

- [ ] **Step 4 [operator]: Restore every repository from pCloud only**

Install `restic` and `rclone` on the new server and take `rclone.conf` and the passwords from the password manager, nothing from the old servers.

```bash
for repository in backups/docker databases/restic vault/raft netbird/restic forgejo/restic; do
  restic -r "rclone:pCloud:/Backups/before-move/$repository" restore latest --target "/root/restore/$repository"
done
```

Expected: five restores without an error, each snapshot from the day of Task 0

- [ ] **Step 5 [operator]: Prove that the data is usable**

| Data | Check | Expected |
|---|---|---|
| PostgreSQL | PostgreSQL 18 with `pg_partman` and `pg_cron` from the PGDG repository, roles of `postgresql/globals.sql`, then load **every** dump with `ON_ERROR_STOP=on` | no error; row counts of `user_entity` (keycloak) and `repository` (forgejo) match the live databases |
| Vault | local `vault server` with an empty Raft store, `vault operator raft snapshot restore -force`, unseal with the keys from the password manager | `vault kv list argocd` shows the known names |
| Forgejo | bare repositories in the snapshot | `git fsck` of one repository is clean |
| NetBird | `sqlite3 store.db 'PRAGMA integrity_check'` | `ok` |
| Valheim | `find` from `docs/backups.md`, section "Game servers" | newest world files are not empty |
| Files of `er-launcher` | `rclone size pCloud:/Backups/before-move/er-launcher` | same number of objects as the bucket in RustFS on the day of Task 0 |

No-go: a failed line is fixed and repeated before Task 5.

- [ ] **Step 6: Write the results and the time each restore took into the measurements file**, commit `docs: record the measurements of the third server`

- [ ] **Step 7 [operator]: Reinstall the server** in the ZAP panel (Debian 13): it held restored secrets in plain text

### Task 3: Ansible knows the new nodes

**Files:**
- Modify: `ansible/group_vars/all/main.yml`
- Modify: `ansible/roles/k3s/defaults/main.yml`, `ansible/roles/k3s/tasks/main.yml`
- Create: `ansible/tests/k3s_nodes.yml`, `ansible/tests/k3s_token.yml`

**Interfaces:**
- Consumes: public IPv4 of `nodecw01` (Task 2), only in Step 8
- Produces in `group_vars`:
  - `k3s_node_addresses`: map of host name to public IPv4, only the new nodes (now `nodecw01`)
  - `k3s_first_server: nodecw01`
  - `k3s_node_ip`: address of `_scope_host` from the map, for any other host `10.254.0.1` (`k8sdev01` keeps its dummy address)
  - `k3s_join_config`: `{}` for hosts outside the map; `{cluster-init: true, token-file: /etc/rancher/k3s/cluster-token}` for the first server; `{server: https://<address of the first server>:6443, token-file: ...}` for the others
  - `k3s_server_config`: the flags all new nodes share
  - `k3s_peer_ports` and `_k3s_peer_firewall_rules`: as in `gitops-prod/ansible/group_vars/all/main.yml`

- [x] **Step 1: Write the failing test `ansible/tests/k3s_nodes.yml`**

A play on `localhost` without facts and without `become` that gets the variables through the inventory and has one `assert` task per host, chosen with `-e _scope_host=<name>`. The play sets example addresses (`192.0.2.11` to `.13`), so the test does not depend on real values.

```yaml
# k8sdev01: unchanged
- k3s_node_ip == '10.254.0.1'
- k3s_join_config == {}
- k3s_config['cluster-init'] and 'etcd-arg' not in k3s_config
- firewall_rules | selectattr('from_ip', 'defined') | selectattr('from_ip', 'search', '^192\.0\.2\.') | list | length == 0
# nodecw01
- k3s_node_ip == '192.0.2.11'
- k3s_join_config == {'cluster-init': true, 'token-file': '/etc/rancher/k3s/cluster-token'}
- k3s_config['etcd-arg'] == ['heartbeat-interval=1000', 'election-timeout=10000']
- k3s_config['flannel-backend'] == 'wireguard-native' and k3s_config['disable'] == ['traefik', 'servicelb']
- "'leader-elect-lease-duration=60s' in k3s_config['kube-scheduler-arg']"
- firewall_rules | selectattr('from_ip', 'defined') | selectattr('from_ip', 'in', ['192.0.2.12', '192.0.2.13']) | list | length == 2 * (k3s_peer_ports | length)
- firewall_rules | selectattr('from_ip', 'undefined') | map(attribute='port') | map('int') | sort | list == [22, 80, 443]
# nodecw02
- k3s_join_config == {'server': 'https://192.0.2.11:6443', 'token-file': '/etc/rancher/k3s/cluster-token'}
- "'cluster-init' not in k3s_config"
```

- [x] **Step 2: Run it.** There is no Ansible on the PC: use a container with Ansible or a checkout of the branch on `docker01` (writes nothing)

Run: `for host in k8sdev01 nodecw01 nodecw02; do ansible-playbook -i inventory.ini tests/k3s_nodes.yml -e _scope_host=$host || break; done`
Expected: FAIL, `k3s_join_config` is undefined

- [x] **Step 3: Implement the variables**

- `k3s_node_addresses` stays empty and `nodecw01` is in no host list yet: without its address the role would treat it like `k8sdev01`. Both come together in Step 8. It joins `netbird_hosts` in part 3, when the new NetBird server runs
- `k3s_server_config` has the flags of `host_config.k8sdev01.k3s_config` without `cluster-init`, plus the two `etcd-arg` values and `tls-san` with all addresses of the map. `k3s_config` of every host in the map is `k3s_server_config`
- Rules of the new nodes: pod CIDR, service CIDR, 80, 443 as on `k8sdev01`, and `{ port: 22, proto: tcp, comment: "SSH with key, emergency access without NetBird" }`. The SSH rule also goes to `k8sdev01` and `docker01`

- [x] **Step 4: Implement the role**

- `k3s_node_ip` leaves `defaults/main.yml`. The tasks of the unit `k3s-node-address` only run for hosts that are not in `k3s_node_addresses`
- Hosts in the map: an `assert` before the installation that the token file exists, message: `/etc/rancher/k3s/cluster-token is missing. Place the join token by hand first (docs/ansible.md, 'Join token').`
- Hosts in the map except the first server: a second `assert` that the token starts with `K10`, message: `The token has no CA hash. Use the content of /var/lib/rancher/k3s/server/token of the first server.` Both checks are in `ansible/roles/k3s/tasks/token.yml` with the variable `k3s_token_file`; the task that reads the file has `no_log: true`
- `ansible/tests/k3s_token.yml` includes that file with three temporary token files and expects: no file fails, a short token fails for `nodecw02` and passes for `nodecw01`, `K10aa::server:bb` passes for `nodecw02`
- `config.yaml` is `{'node-ip': k3s_node_ip}` combined with `k3s_join_config` and `k3s_config`

- [x] **Step 5: Run the test of Step 2 again and `tests/k3s_token.yml`.** Expected: PASS for all hosts and all token cases. Then `ansible-playbook -i inventory.ini site.yml --syntax-check` and `yamllint ansible/group_vars ansible/roles/k3s ansible/tests` without an error

- [ ] **Step 6 [operator]: Prove that `k8sdev01` does not change**, in a checkout of the branch there: `ansible-playbook -i inventory.ini site.yml --tags k3s --check --diff`
Expected: `changed=0` for the k3s role

- [x] **Step 7: Commit** `feat(ansible): support the nodes of the new cluster`

- [ ] **Step 8: After Task 2**, when the public IPv4 is known: `k3s_node_addresses: { nodecw01: <address> }` and `nodecw01` into `k3s_hosts`, `firewall_hosts`, `node_exporter_hosts` and `node_exporter_pvc_usage_hosts`, commit `feat(ansible): add nodecw01`. Steps 1 to 7 do not need the address

### Task 4: Emergency access to the old servers

- [ ] **Step 1 [operator]: After the merge of Task 3**, on `docker01` and `k8sdev01`: `git pull`, `ansible-playbook -i inventory.ini site.yml --tags firewall --check --diff`, then apply
Expected: the only new rule on each host is SSH. If the firewall in the ZAP panel is on, open 22 TCP there too

- [ ] **Step 2 [operator]: Test from the PC with NetBird switched off:** `ssh root@<public IP>` works with the key, `ssh -o PubkeyAuthentication=no root@<public IP>` is refused without a password prompt

- [ ] **Step 3 [operator]: Open the ZAP console of both hosts once** and check that a login is possible

### Task 5: k3s on `nodecw01`

**Files:**
- Modify: `docs/ansible.md` (new section "Add a node"; tables of roles, firewall and k3s), `docs/setup.md`, `README.md` (host table)

**Interfaces:**
- Consumes: roles of Task 3
- Produces: a running cluster, kubeconfig context `nodecw` on the operator's PC through an SSH tunnel

- [ ] **Step 1: Write the section "Add a node"** with the steps below, the rules of the concept ("Join token") and the table updates, commit `docs: describe how a node is added`

- [ ] **Step 2 [operator]: Base setup:** `hostnamectl set-hostname nodecw01`, install `ansible` and `git`, clone the repository to `/root/gitops`, run `site.yml` once
Expected: it stops at the `assert` for the token, `/usr/local/bin/k3s` does not exist

- [ ] **Step 3: No NetBird yet.** `nodecw01` does not join the old network (`proxy.rjst.de`): nothing in the new cluster may reach the old databases. Until part 3 the only access is SSH over the public IP. Check on the node: `command -v netbird` prints nothing

- [ ] **Step 4 [operator]: Create the token** with `openssl rand -hex 32`, save it in the password manager, place it with `install -D -m 600 /dev/stdin /etc/rancher/k3s/cluster-token` (paste, Ctrl-D, so it is not in the shell history), run `site.yml` again. Afterwards save the long form from `/var/lib/rancher/k3s/server/token` too: `nodecw02` and `nodecw03` join with it in part 6

- [ ] **Step 5 [operator]: Check**

| Check | Expected |
|---|---|
| `k3s kubectl get nodes -o wide` | `nodecw01` `Ready`, public IP as `INTERNAL-IP` |
| `k3s kubectl get --raw /healthz/etcd` | `ok` |
| `ps` of k3s and `config.yaml` | both `etcd-arg` values are set |
| from the PC without NetBird: 6443, 2379, 2380, 10250, 10257, 10259, 2381 | time out |
| from the PC without NetBird: SSH | works |
| `site.yml --check --diff` once more | `changed=0` |

- [ ] **Step 6 [operator]: Access from the PC:** copy the kubeconfig as context `nodecw` with the server `https://127.0.0.1:16443` and use `ssh -L 16443:127.0.0.1:6443 root@<public IP>`
Expected: `kubectl --context nodecw get nodes` works, the context of `k8sdev01` is unchanged and still the default

### Task 6: Istio, Argo CD and the branch `project/nodecw`

**Files** (all on `project/nodecw`, created from `master` after Tasks 3 to 5 are merged):
- Move: everything in `kubernetes/<domain>/helm/` and `kubernetes/<domain>/kubectl/`, `kubernetes/secrets/*.yaml` and `kubernetes/kube-vault.yaml` to `kubernetes/parked/` with the same path below it, except the two files of the next line
- Modify: `kubernetes/infra/kubectl/kube-coredns-custom.yaml`; `kube-gateway-api-crd.yaml` stays unchanged
- Modify: `kubernetes/infra/apps.yaml` (only `infra-kubectl` for now, `infra-helm` comes with its first chart), every `kubernetes/kube-app-*.yaml` and `kubernetes/*/apps.yaml` (`targetRevision`)
- Modify: `AGENTS.md` (section "Structure"), `docs/kubernetes.md` (section "Structure" and the line that says `parked/` no longer exists)

**Interfaces:**
- Consumes: context `nodecw`
- Produces: the root Application `infra` on `project/nodecw`. Parts 2 to 4 move files from `kubernetes/parked/` back to their place

- [ ] **Step 1: Create the branch and park the files** with `git mv`, so that their history and later merges from `master` follow them

- [ ] **Step 2: Change what differs**

- `targetRevision: master` becomes `targetRevision: project/nodecw` in every root and domain Application
- `kube-coredns-custom.yaml`: the forward for `server.lan` is removed, there is no NetBird on the node yet. Part 3 decides whether the new cluster still needs it
- `argocd-values.yaml`: check every value that names a host or an address. The login through Keycloak only works from part 4 on, until then the admin password of the installation is used

- [ ] **Step 3: Check the manifests**

Run: `kubeconform -strict -ignore-missing-schemas kubernetes/infra/kubectl && yamllint kubernetes/infra kubernetes/kube-app-*.yaml && ! grep -rn "targetRevision: master" kubernetes --include=apps.yaml --include=kube-app-*.yaml && ! grep -rn "path: kubernetes/parked" kubernetes`
Expected: exit code 0

- [ ] **Step 4: Update the docs:** which cluster follows which branch, what `kubernetes/parked/` is for, that `project/nodecw` is not merged into `master` before `k8sdev01` is wiped. Commit `feat(kubernetes): prepare the base of the new cluster`

- [ ] **Step 5 [operator]: Install Istio** in the context `nodecw` with the `istioctl` version that runs on `k8sdev01` and `istio/istio-operator.yaml`
Expected: `istioctl verify-install` passes, `curl -I http://<public IP of nodecw01>` gets an answer from the gateway (404 is right, there is no route yet)

- [ ] **Step 6 [operator]: Install Argo CD** as in `docs/kubernetes.md`, "1. Bootstrap Argo CD", with the chart version of `k8sdev01` and `argocd-values.yaml` of the branch

- [ ] **Step 7 [operator]: After the push of the branch** apply `kubernetes/kube-app-infra.yaml` in the context `nodecw`. Check the context twice: on `k8sdev01` the same command would switch the live cluster to the new branch and prune its apps
Expected: `kubectl --context nodecw get applications -n argocd` shows only `infra` and `infra-kubectl`, both `Synced` and `Healthy`. On `k8sdev01` `kubectl get applications -n argocd -o yaml | grep project/nodecw` prints nothing

- [ ] **Step 8 [operator]: Reboot `nodecw01`.** Expected: 10 minutes later the node is `Ready` and both Applications are `Healthy` without help

- [ ] **Step 9: Gate of the roadmap.** After 3 days: all restores of Task 2 passed, no crash of k3s in `journalctl -u k3s | grep "leaderelection lost"`. Then the plan of part 2 is written

## Rollback

| Task | Way back |
|---|---|
| 0 | nothing to undo, `before-move` stays |
| 3 | `git revert` |
| 4 | move the SSH rule to `firewall_rules_removed`, run the role |
| 5, 6 | reinstall `nodecw01`, `git revert`. The old servers are not affected |
