# Ansible

Host setup of the k3s nodes `nodecw01` to `nodecw03`. Run everything from `ansible/`.

## Run

| Step | Command |
|---|---|
| Install (Debian) | `sudo apt update && sudo apt install -y ansible git && git clone https://github.com/ToXiCCuss/gitops.git` |
| Collections | `cd gitops/ansible && ansible-galaxy collection install -r requirements.yml` |
| Dry run | `ansible-playbook -i inventory.ini site.yml --check --diff` |
| Apply | `ansible-playbook -i inventory.ini site.yml` |
| One role | add `--tags <firewall\|k3s\|node_exporter\|wireguard>` |
| Overview | `/root/gitops/scripts/ansible/list_tools.sh`: the tools for working on a node and the commands above |

- Playbook runs **locally on each host** (`/root/gitops/ansible`), the checkout comes via `git pull`
- Hosts cannot push to Git; edit on the workstation
- No secrets in Ansible (no ansible-vault)

## Roles and hosts

Host lists are in `group_vars/all/main.yml`. A host in the map `k3s_nodes` gets every role; settings of a single host go under `host_config.<host>`.

| Role | Hosts | Purpose |
|---|---|---|
| `base` | all | timezone, inotify limits, journal limit (500M, 14 days), unattended-upgrades (no auto reboot) |
| `netbird` | `netbird_hosts` (all nodes) | install client; join is manual |
| `firewall` | all nodes | UFW from `_k3s_node_firewall_rules` and `host_config.<host>.firewall_rules` |
| `node_exporter` | all nodes | exporter + textfile collector + update status |
| `wireguard` | all nodes | tunnel between the k3s nodes, see [below](#network-between-the-nodes) |
| `k3s` | all nodes | k3s server and its configuration |
| `database_tuning` | via `k3s` | sysctls and THP for PostgreSQL |

## Firewall

- Rules of every node: `_k3s_node_firewall_rules` (everything on the interface `wg0`, from outside only the WireGuard port, SSH only on the interface `wt0` of NetBird). More for a single host: `host_config.<host>.firewall_rules`; `comment` required, `port`/`proto`/`from_ip`/`interface` optional (no port = all ports for `from_ip`)
- Default: deny incoming
- SSH (22) is open for NetBird only (`ssh root@nodecw01.rjst.internal`), with a key only. The key comes from the hoster, Ansible does not manage SSH: on a new node check with `sshd -T | grep -i passwordauthentication` that the password login is off. **When NetBird is down:** the console in the panel of the hoster, login `root` with its password
- On hosts in `netbird_hosts`: deny + enable **only while `netbird status` shows `Management: Connected`**, else a warning and the policy stays untouched (an active firewall stays active). Join NetBird first, then re-run
- Removing an entry from `firewall_rules` does not delete the rule: move it to `_k3s_node_firewall_rules_removed` or `host_config.<host>.firewall_rules_removed` (same format, `port`/`proto`/`from_ip` must match), the playbook then deletes it, but only while NetBird is connected. Drop the entry once it has run on the host
- Check: `--tags firewall --check --diff`, compare with `ufw status verbose`

### Firewall of the hoster

Second layer in front of UFW, **maintained by hand** in the panel of the hoster. UFW stays active, it is versioned here.

Active on all three nodes since 2026-12-31: the "Netzwerk-Firewall" of the server in the panel, default `DROP` incoming and `ACCEPT` outgoing. It is stateful and also filters IPv6. Not the "Edge-Firewall": that one is stateless and would drop the replies to outgoing connections.

Incoming on every node, source any, everything else dropped; outgoing all allowed:

| Port | Protocol | Purpose |
|---|---|---|
| 80, 443 | TCP | public Istio gateway |
| 51820 | UDP | WireGuard between the nodes |
| 51821 | UDP | NetBird client of the node, for direct connections |
| 3478 | UDP | STUN of the NetBird server, only on its node `nodecw02` ([netbird.md](netbird.md)) |
| 2456, 2457 | UDP | Valheim server, only on its node `nodecw01` ([valheim.md](valheim.md)) |
| - | ICMP | ping, path MTU |

- A public port of a program on the host needs an entry in both places: the rules here and the panel
- **UFW does not filter the `hostPort` of a pod**: the traffic is forwarded to the pod and never reaches the rules for the host (checked on 2026-12-31 for the gateway, STUN and Valheim: thousands of forwarded connections, none counted by UFW). From outside only the panel and a NetworkPolicy limit such a port, so it needs an entry in the panel only
- Rules with `from_ip` (pod and service networks) stay out of the panel, that traffic never leaves the host
- New node: first the rules, source and destination empty, then the default to `DROP`. The other way round locks the node out. Back: default to `ACCEPT` in the panel, which works without NetBird
- One node after the other, the one of the NetBird server last. Check after each: `wg show wg0` (handshakes of both peers), `curl -4I https://github.com`, `curl -6I https://www.google.com`

## NetBird client

- The three nodes are in NetBird for SSH only (group `k8s-nodes`, policy `k8s-users` -> `k8s-nodes`, TCP 22). The cluster must work without the VPN, whose server runs on it
- Role installs the client from the NetBird repo
- **Join by hand once.** Setup key from the dashboard with the automatic group `k8s-nodes`, in a file that only root can read, no secret in Git:

```bash
netbird up --setup-key-file /root/netbird-setup-key --management-url https://vpn.rjst.de --wireguard-port 51821 --disable-dns --disable-client-routes
rm /root/netbird-setup-key
```

- **Never leave out the last two options.** `--disable-dns`: CoreDNS forwards to the resolver of the node, which must not depend on NetBird or send names back to the cluster. `--disable-client-routes`: a node reaches the ClusterIPs directly, not through a routing peer
- Not connected: playbook only warns, an active firewall stays active
- WireGuard port `netbird_wireguard_port` (51821, `group_vars/all/main.yml`): 51820 is taken by the tunnel between the nodes. Otherwise the client takes a random port that UFW blocks and every connection goes through the relay. The firewall role opens the port; the firewall of the hoster must allow `51821/udp` too
- Client on another port: the **last play** of `site.yml` schedules `netbird down && netbird up --wireguard-port 51821` as transient unit `netbird-wireguard-port` 15 s later, so the run finishes first. **SSH through NetBird then drops for a few seconds**: reconnect. Not in `--check`. A client without the `Wireguard port` line in `netbird status -d` (older than 0.72) only gets a warning
- Check afterwards:

```bash
netbird status -d    # "Wireguard port: 51821"; on your machine the host shows "Connection type: P2P"
```

## k3s

| Item | Detail |
|---|---|
| Install | pinned `k3s_version`, official install script, `/etc/rancher/k3s/config.yaml` |
| Flags | `k3s_config`, the same on every node (VXLAN in the tunnel, longer etcd timers, `tls-san`). `node-ip` and the join come from `k3s_nodes` |
| Nodes | `k3s_nodes`: decides `node-ip`, the tunnel, the join (`k3s_first_server` starts the cluster) and the firewall rules, see the [concept](concepts/k3s-three-nodes.md) |
| Image pulls | k3s pulls from the registry named in each image reference. The nodes take no DNS from NetBird, so `/etc/hosts` holds `forgejo.pcloud.rjst.de` with the fixed address of the Service `gw-forgejo` (`k3s_registry_address`). The line is also in `/etc/cloud/templates/hosts.debian.tmpl`, because cloud-init rewrites `/etc/hosts` at every boot. Alone with `--tags k3s_registry` |
| Node address | `cluster_address` in the tunnel. **Never change it**: etcd knows the node by it, so the role refuses to change an existing `node-ip` |
| Kernel | `/etc/sysctl.d/90-kubelet.conf` (`k3s_kernel_sysctls`): the parameters the kubelet expects (without `protect-kernel-defaults` it would set them itself, the file makes them persistent) |
| Kernel for PostgreSQL | `/etc/sysctl.d/70-kubernetes-postgresql.conf` (`k3s_database_sysctls`) and THP `madvise`, see [Database tuning](#database-tuning). Alone with `--tags k3s_database_tuning` |
| Etcd | embedded (`cluster-init`); snapshots only local in `/var/lib/rancher/k3s/server/db/snapshots` of every node, twice a day, on purpose **not backed up** ([concept](concepts/k3s-three-nodes.md#backups)) |
| Lost node | pods without a local volume start on another node 60 s after the node counts as dead, not 300 s (`kube-apiserver-arg`). Applies to pods created after the change: restart older ones once |
| Leader election | `k3s_leader_election`: 60 s lease, 45 s renew deadline, 5 s retry for `kube-scheduler`, `kube-controller-manager`, the cloud controller manager (flags, default 15/10/2) and the k3s controllers `k3s` and `k3s-etcd` (`/etc/default/k3s`, default 45/30/2), see [below](#k3s-restarts-by-itself) |
| Istio | installed by hand, see [kubernetes.md](kubernetes.md#istio-installation) |
| Disabled | `traefik` (Istio is the ingress) and `servicelb`: a Service of type `LoadBalancer` stays `<pending>` instead of being published on the public IP past UFW. All servers need the same `disable` list |

- Change a flag: edit `k3s_config`, `--tags k3s` on one node after the other (k3s restarts once, pods keep running)
- Upgrade: change `k3s_version`, dry run (`--tags k3s --check --diff`), then apply on one node after the other. Renovate only raises the version

### Network between the nodes

Role `wireguard`. The interface `wg0` has a fixed address (`cluster_address`), etcd, the k3s API and the pod network use only this one. So a new **public** IP does not touch the cluster.

| Item | Detail |
|---|---|
| Keys | the role creates the private key on the host (`/etc/wireguard/wg0.key`, root only, never leaves it) and stops with the public key in the message. The public key is no secret and belongs into `k3s_nodes` |
| New node | add it to `k3s_nodes` without a key, run the playbook there, add the printed key, run the playbook on **every** node |
| Change of peers | reload, the interface stays. **Do not restart** `wg-quick@wg0`: the pod network goes with the interface until k3s restarts |
| Public IP of one node changes | heals by itself. Afterwards correct `public_address` in Git, run the playbook on every node, update the [DNS failover](dns-failover.md#change) and the DNS records |
| Public IPs of several nodes change at once | these nodes do not find each other: correct `public_address` in Git and run the playbook with `--tags wireguard` on them |
| Check | `wg show wg0`: a handshake younger than 3 minutes for every peer |

### Join token

Whoever has the token can add a control plane node and read every Secret, so it is not in Git and not in Vault, only in the password manager and on the nodes. The role stops before it installs anything if the file is missing.

```bash
openssl rand -hex 32                                              # first server only, save it in the password manager
install -D -m 600 /dev/stdin /etc/rancher/k3s/cluster-token       # paste the token, Ctrl-D
```

- The other servers need the **long form** `K10<CA hash>::server:<token>` from `/var/lib/rancher/k3s/server/token` of the first server. With the short one they would trust any server that answers, so the role refuses it

### Secrets encryption

`secrets-encryption: true` in `k3s_config`: k3s encrypts the Secrets in etcd and in its snapshots. The key is on every server (`/var/lib/rancher/k3s/server/cred/encryption-config.json`), so it helps against a copied snapshot or database, not against root on a node.

- **All servers need the same value.** The others compare theirs with `k3s_first_server` at the start and stop with `critical configuration value mismatch`, so this one always goes first and the others follow right after it
- State: `k3s secrets-encrypt status`, expected `Enabled`, `reencrypt_finished` and `All hashes match`

Switch it on in a running cluster (k3s `v1.37.4`, [k3s docs](https://docs.k3s.io/cli/secrets-encrypt)). Start only with three nodes `Ready`, continue after each restart only when the node is `Ready` again:

1. `nodecw01`: `k3s etcd-snapshot save --name before-encryption`, then `k3s secrets-encrypt enable`
2. `nodecw01`, then `nodecw02`, then `nodecw03`: playbook with `--tags k3s`, it restarts k3s
3. `nodecw01`: the status shows `Disabled`, stage `start`, `All hashes match`. Otherwise stop here
4. `nodecw01`: `k3s secrets-encrypt rotate-keys`, then wait until the status shows `reencrypt_finished` (about 5 Secrets per second). **No restart before that**
5. `nodecw01`, then `nodecw02`, then `nodecw03`: `systemctl restart k3s`
6. The status shows `Enabled`, `reencrypt_finished`, `All hashes match`
7. After a few days without problems delete the snapshots that still hold plain text: `k3s etcd-snapshot ls`, then on the node that has the file `k3s etcd-snapshot delete <name>`. The scheduled ones leave by themselves (k3s keeps five), `before-encryption` does not

### Tests

They read variables and temporary files only and change nothing on the host. Run them after a change to the role `k3s` or to the node variables:

```bash
for host in nodecw01 nodecw02 nodecw03; do ansible-playbook -i inventory.ini tests/k3s_nodes.yml -e _scope_host=$host || break; done
ansible-playbook -i inventory.ini tests/k3s_token.yml
```

### k3s restarts by itself

The disk of the vServer stands still for several seconds at times (up to 37 s measured in December 2026 on both former servers) and etcd with it. A component that cannot renew its lease in time gives up, and because all of them run in one process, the whole k3s ends with `leaderelection lost` and systemd starts it again. The longer timeouts in `k3s_leader_election` bridge such a stall.

- Tested in a local container with k3s `v1.37.3+k3s1` by freezing only the etcd file system: with the defaults k3s ended during a stall of 13 s, with 60/45/5 s it kept running through 30 s
- On 2026-12-25 a stall of 37 s ended k3s in spite of 60/45/5 s: the flags do not apply to the leases `k3s` and `k3s-etcd`, which gave up after their default of 30 s. k3s reads the times of these two only from `CATTLE_ELECTION_*`. Reproduced in a local container with `v1.37.4+k3s1`: 42 s with the old settings end k3s with `leaderelection lost for k3s-etcd`, with 120/90/10 s for all five it kept running through 75 s
- The stall itself remains: the API answers slowly or not at all during that time, running pods are not affected
- Price: when the server with the active `kube-controller-manager` is lost, nobody notices it before the lease expires. Measured on 2026-12-26 with three local servers: 173 s until `NotReady` with 120/90/10 s, 119 s with 60/45/5 s, 46 to 48 s when another server is lost. Hence 60/45/5 s for all five leases, above the longest stall of 37 s
- Alerts to Discord (`alert-rules.yaml`, group `k3s`): `EtcdMemberMissing` (fewer than three members), `EtcdLeaderChanged` and `K3sRestarted` (both also when planned). A stall alone raises no alert, nothing can be done about it; the leader election gives up after 45 s. Grafana dashboard "etcd": panels "Longest write to the WAL" (the spikes), "Disk stalls" (how many, red is longer than 8 s) and "k3s uptime". Only the journal shows whether a restart was a crash and the exact duration of a stall
- Check on a node:

```bash
kubectl get lease -n kube-system    # HOLDER of the five components (k3s, k3s-etcd and three of Kubernetes)
journalctl -u k3s --since "7 days ago" | grep -E "leaderelection lost|slow fdatasync"
```

## Node exporter and update monitoring

- Debian package `prometheus-node-exporter` on every node, textfile dir `/var/lib/prometheus/node-exporter`
- No node-exporter pod in the Prometheus stack (same port 9100; host textfile metrics only exist on the host)
- Prometheus scrapes them as job `node-exporter`, by the addresses of the tunnel between the nodes
- Mounts of kubelet and k3s are excluded (`node_exporter_mount_points_exclude`)

`node-update-status.timer` (hourly) writes `node-update-status.prom`:

| Metric | Meaning |
|---|---|
| `node_reboot_required_since_timestamp_seconds` | since when a reboot is needed, `0` if none (`/var/run/reboot-required` or a newer kernel image than the running one) |
| `node_pending_updates{type="all\|security"}` | packages `apt-get --simulate dist-upgrade` would install |
| `node_unattended_upgrades_last_run_timestamp_seconds` | last unattended-upgrades run |

- Security updates install automatically, **never reboot** (`unattended_upgrades_reboot: false`): reboot one node at a time and only when the other two are fine
- Alerts to Discord (`alert-rules.yaml`, group `updates`): `NodeRebootPending` (a reboot is needed for more than 7 days), `SecurityUpdatesPending` (not installed for 3 days) and `UnattendedUpgradesStale` (no run for 3 days). All values: dashboard **Status**, panel "OS updates per host"
- Reboot yourself, one node after the other: `kubectl get nodes` shows three times `Ready`, `kubectl -n postgresql get cluster` three ready instances and `kubectl -n vault get pods` no pod that is not ready, before the next one goes
- Check: `systemctl status prometheus-node-exporter node-update-status.timer`, `curl -s localhost:9100/metrics | grep -E "node_pending_updates|node_reboot"`

### Volume usage

The kubelet reports the usage of the whole disk for every `local-path` volume (the volumes are plain directories), so `kubelet_volume_stats_*` is useless here. `node-pvc-usage.timer` (every 15 minutes, only the hosts of `node_exporter_pvc_usage_hosts`) writes `node-pvc-usage.prom` from the directories `/var/lib/rancher/k3s/storage/pvc-<uid>_<namespace>_<name>`:

| Metric | Meaning |
|---|---|
| `node_pvc_used_bytes{namespace,persistentvolumeclaim}` | bytes the volume takes on the disk (`du`) |

- Dashboard "Volumes" (`dashboard-volumes.yaml`), no alert
- A volume whose PVC was deleted but whose directory is still there stays listed until the directory is gone
- Check: `systemctl status node-pvc-usage.timer`, `curl -s localhost:9100/metrics | grep node_pvc_used_bytes`

## Scheduled jobs

All systemd timers set up by Ansible (no cron):

| Timer | Host | When | What |
|---|---|---|---|
| `node-update-status.timer` | all | 2 min after boot, then hourly | update metrics (above) |
| `node-pvc-usage.timer` | all | 3 min after boot, then every 15 minutes | volume usage metrics (above) |
| unattended-upgrades | all | apt default | security updates, no reboot |

Backups and the offsite sync run as CronJobs, see [backups.md](backups.md).

## Database tuning

The role `k3s` includes `database_tuning` (`tasks/kernel.yml`) on every node:

- `/etc/sysctl.d/70-kubernetes-postgresql.conf` (`k3s_database_sysctls`): `vm.dirty_*`
- THP via `/etc/tmpfiles.d/transparent-hugepage.conf`: `madvise` (host-wide)

The rest is set in `kubernetes/databases/kubectl/kube-postgresql.yaml`: the server settings, `tcp_keepalives_*` (a pod does not get the `net.*` values of the host) and equal requests and limits (QoS class `Guaranteed`), so other pods are ended first when memory runs out.
