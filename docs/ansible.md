# Ansible

Host setup for `docker01` (Docker host) and `k8sdev01` (k3s node). Run everything from `ansible/`.

## Run

| Step | Command |
|---|---|
| Install (Debian) | `sudo apt update && sudo apt install -y ansible git && git clone https://github.com/ToXiCCuss/gitops.git` |
| Collections | `cd gitops/ansible && ansible-galaxy collection install -r requirements.yml` |
| Dry run | `ansible-playbook -i inventory.ini site.yml --check --diff` |
| Apply | `ansible-playbook -i inventory.ini site.yml` |
| One role | add `--tags <firewall\|k3s\|node_exporter\|wireguard\|gitops_deploy\|postgresql_apply\|mariadb_apply>` |

- Playbook runs **locally on each host** (`/root/gitops/ansible`), the checkout comes via `git pull`
- Hosts cannot push to Git; edit on the workstation
- No secrets in Ansible (no ansible-vault)

## Roles and hosts

Host lists are in `group_vars/all/main.yml`; per-host settings under `host_config.<host>`.

| Role | Hosts | Purpose |
|---|---|---|
| `base` | all | timezone, inotify limits, journal limit (500M, 14 days), unattended-upgrades (no auto reboot), SSH key-only for root |
| `netbird` | `docker01`, `k8sdev01` | install client; join is manual |
| `firewall` | `docker01`, `k8sdev01` | UFW from `host_config.<host>.firewall_rules` |
| `node_exporter` | `docker01`, `k8sdev01` | exporter + textfile collector + update status |
| `docker` | `docker01` | Docker CE, `daemon.json`, restart of socket containers |
| `gitops_deploy` | `docker01` | timer that runs `deploy.sh` |
| `gameserver_access` | `docker01` | SFTP users with SSH keys for the game server folders in `/srv/gameservers` |
| `gameserver_backup` | `docker01` | one timer per game server that copies its saves for the restic run, see [backup-services.md](backup-services.md#game-servers) |
| `postgresql`, `postgres_exporter` | `docker01` | PostgreSQL 18 (`pg_cron`, `pg_partman`), exporter on 9187 |
| `postgresql_apply` | `docker01` | timer that runs `apply_declared.sh` |
| `mariadb`, `mariadb_exporter` | none (not deployed since 2026-12-09) | MariaDB, exporter on 9104 |
| `mariadb_apply` | none (not deployed) | timer that runs `scripts/mariadb/apply_declared.sh` |
| `database_tuning` | via `postgresql`, `mariadb` | sysctls, limits, THP |
| `wireguard` | hosts in `k3s_nodes` (none yet) | tunnel between the k3s nodes, see [below](#network-between-the-nodes) |
| `k3s` | `k8sdev01` | k3s server configuration |

## Firewall

- Rules: `host_config.<host>.firewall_rules`; `comment` required, `port`/`proto`/`from_ip`/`interface` optional (no port = all ports for `from_ip`)
- Default: deny incoming
- UFW only filters host processes (sshd, PostgreSQL, node_exporter, NetBird client); **Docker-published ports bypass it** (FORWARD chain)
- So on hosts in `docker_hosts` the role also writes the chain `DOCKER-USER` into `/etc/ufw/after.rules`: from the public interface (`firewall_public_interface`, default the interface of the default route) only the ports of the rules **with `port` and without `from_ip`** reach a container, every other published port is dropped. NetBird (`wt0`) and the Docker bridges are not filtered, so the NetBird reverse proxy, Prometheus and the Forgejo backup still reach Arcane, cAdvisor and RustFS. A new public container port needs an entry in `firewall_rules`
- Check from outside NetBird: `curl -m5 http://<public IP>:3552` must time out, `curl -I https://proxy.rjst.de` must answer; on the host `iptables -L DOCKER-USER -n -v`
- SSH (22) is public on every host, with a key only (role `base`): the way in when NetBird is down. Day to day use NetBird
- Hosts in `k3s_nodes` get their rules from `_k3s_node_firewall_rules`: everything on the interface `wg0`, from outside only SSH, 80, 443 and the WireGuard port
- On hosts in `netbird_hosts`: deny + enable **only while `netbird status` shows `Management: Connected`**, else a warning and the policy stays untouched (an active firewall stays active). Join NetBird first, then re-run
- Removing an entry from `firewall_rules` does not delete the rule: move it to `host_config.<host>.firewall_rules_removed` (same format, `port`/`proto`/`from_ip` must match), the playbook then deletes it. Drop the entry once it has run on the host
- Check: `--tags firewall --check --diff`, compare with `ufw status verbose`

```yaml
host_config:
  docker01:
    firewall_rules:
      - { port: 9000, proto: tcp, from_ip: 172.16.0.0/12, comment: "RustFS S3 from the Docker networks" }
```

### Firewall of the hoster

Second layer in front of UFW, **maintained by hand** in the panel of the hoster. UFW stays active: it is versioned here, and it loads the chain `DOCKER-USER`, without which every published Docker port is open.

Incoming, source any, everything else dropped; outgoing all allowed:

| Host | Port | Protocol | Purpose |
|---|---|---|---|
| `docker01` | 80, 443 | TCP | NetBird server and reverse proxy |
| `docker01` | 3478 | UDP | NetBird STUN |
| `docker01` | 51820 | UDP | NetBird reverse proxy (WireGuard) |
| `docker01` | 2456-2457 | UDP | Valheim |
| `k8sdev01` | 80, 443 | TCP | public Istio gateway |
| both | 22 | TCP | SSH with a key, emergency access without NetBird |
| both | 51821 | UDP | NetBird client (`netbird_wireguard_port`) |
| both | - | ICMP | ping, path MTU |

- A public port needs an entry in both places: `firewall_rules` and the panel. Rules with `from_ip` (Docker, pod and service networks) stay out of the panel, that traffic never leaves the host
- Before enabling: check that the firewall is stateful (a stateless one also drops the replies to outgoing connections: DNS, image pulls, Let's Encrypt), that it covers IPv6 if the host has a public IPv6 address, and that the console of the hoster works
- Start with `k8sdev01`: the NetBird server, and with it the access to both hosts, runs on `docker01`
- Check: from outside NetBird `curl -I https://proxy.rjst.de` and `curl -I https://rt-games.de`, on each host `curl -I https://github.com`, on your machine `netbird status -d` shows `P2P` for both hosts

## NetBird client

- Role installs the client from the NetBird repo
- **Join by hand once** (one-time setup key from the dashboard, no secret in Git):

```bash
netbird up --setup-key <key> --wireguard-port 51821 --management-url <url of the self-hosted server>
```

- Not connected: playbook only warns, firewall stays off
- WireGuard port `netbird_wireguard_port` (51821, `group_vars/all/main.yml`): 51820 is taken on both hosts (NetBird reverse proxy on `docker01`, flannel on `k8sdev01`). Otherwise the client takes a random port that UFW blocks, every connection goes through the relay on `docker01` and drops during a NetBird server upgrade. The firewall role opens the port; the hoster's cloud firewall must allow `51821/udp` too
- Client on another port: the **last play** of `site.yml` schedules `netbird down && netbird up --wireguard-port 51821` as transient unit `netbird-wireguard-port` 15 s later, so the run finishes first. **SSH through NetBird then drops for a few seconds**: reconnect. Not in `--check`. A client without the `Wireguard port` line in `netbird status -d` (older than 0.72) only gets a warning
- Check afterwards:

```bash
netbird status -d    # "Wireguard port: 51821"; on your machine the host shows "Connection type: P2P"
```

## k3s

| Item | Detail |
|---|---|
| Install | pinned `k3s_version`, official install script, `/etc/rancher/k3s/config.yaml` |
| Flags | `k3s_common_config` for all nodes. `k8sdev01` adds its own in `host_config.k8sdev01.k3s_config`, hosts in `k3s_nodes` get `k3s_server_config` (VXLAN in the tunnel, longer etcd timers, `tls-san`) |
| Nodes of the new cluster | `k3s_nodes` (empty until the server exists): decides `node-ip`, the tunnel, the join (`k3s_first_server` starts the cluster) and the firewall rules, see the [concept](concepts/k3s-three-nodes.md) |
| Image pulls | k3s pulls from the registry named in each image reference |
| Node address | `k8sdev01`: fixed `k3s_node_ip` (`10.254.0.1`) on the dummy interface `dummy0`, created by the unit `k3s-node-address.service` before every start of k3s. It is the `node-ip`, so a new **public** IP does not touch the cluster. The role refuses to change an existing `node-ip` (see [below](#change-the-node-address)) |
| Kernel | `/etc/sysctl.d/90-kubelet.conf` (`k3s_kernel_sysctls`): the parameters the kubelet expects (without `protect-kernel-defaults` it would set them itself, the file makes them persistent) |
| Etcd | embedded (`cluster-init`); snapshots only local in `/var/lib/rancher/k3s/server/db/snapshots`, **not backed up** |
| Leader election | `kube-scheduler`, `kube-controller-manager` and the cloud controller manager get 60 s lease, 45 s renew deadline, 5 s retry (default 15/10/2), see [below](#k3s-restarts-by-itself) |
| UFW | `k8sdev01` allows pod CIDR `10.42.0.0/16` and service CIDR `10.43.0.0/16`; rest closed |
| Istio | installed by hand, see [kubernetes.md](kubernetes.md#istio-installation) |
| Disabled | `traefik` (Istio is the ingress) and `servicelb`: a Service of type `LoadBalancer` stays `<pending>` instead of being published on the public IP past UFW. Several server nodes need the same `disable` list |

- Change a flag: edit `k3s_common_config` (all nodes) or the `k3s_config` of the host, `--tags k3s` (k3s restarts once, pods keep running)
- Upgrade: change `k3s_version`, dry run (`--tags k3s --check --diff`), then apply. Renovate only raises the version
- Retiring the Harbor mirrors: the `k3s` role removes `/etc/rancher/k3s/registries.yaml` when it contains exactly the former Ansible mirror configuration for Docker Hub and GHCR. The removal triggers a k3s restart. For a customized file, remove the old Harbor mirror entries manually, keep any registry credentials, and restart k3s

### Network between the nodes

Role `wireguard`, only for hosts in `k3s_nodes`. The interface `wg0` has a fixed address (`cluster_address`), etcd, the k3s API and the pod network use only this one. So a new **public** IP does not touch the cluster.

| Item | Detail |
|---|---|
| Keys | the role creates the private key on the host (`/etc/wireguard/wg0.key`, root only, never leaves it) and stops with the public key in the message. The public key is no secret and belongs into `k3s_nodes` |
| New node | add it to `k3s_nodes` without a key, run the playbook there, add the printed key, run the playbook on **every** node |
| Change of peers | reload, the interface stays. **Do not restart** `wg-quick@wg0`: the pod network goes with the interface until k3s restarts |
| Public IP of one node changes | heals by itself. Afterwards correct `public_address` in Git, run the playbook on every node, update the DNS records |
| Public IPs of several nodes change at once | these nodes do not find each other: correct `public_address` in Git and run the playbook with `--tags wireguard` on them |
| Check | `wg show wg0`: a handshake younger than 3 minutes for every peer |

### Join token

Only for hosts in `k3s_nodes`. Whoever has the token can add a control plane node and read every Secret, so it is not in Git and not in Vault, only in the password manager and on the nodes. The role stops before it installs anything if the file is missing.

```bash
openssl rand -hex 32                                              # first server only, save it in the password manager
install -D -m 600 /dev/stdin /etc/rancher/k3s/cluster-token       # paste the token, Ctrl-D
```

- The other servers need the **long form** `K10<CA hash>::server:<token>` from `/var/lib/rancher/k3s/server/token` of the first server. With the short one they would trust any server that answers, so the role refuses it

### Tests

They read variables and temporary files only and change nothing on the host. Run them after a change to the role `k3s` or to the node variables:

```bash
for host in k8sdev01 docker01 nodecw01 nodecw02; do ansible-playbook -i inventory.ini tests/k3s_nodes.yml -e _scope_host=$host || break; done
ansible-playbook -i inventory.ini tests/k3s_token.yml
```

### k3s restarts by itself

The disk of the vServer stands still for several seconds at times (up to 7 s measured in December 2026, the hoster cannot improve it) and etcd with it. A component that cannot renew its lease in time gives up, and because all of them run in one process, the whole k3s ends with `leaderelection lost` and systemd starts it again. The longer timeouts in `k3s_config` bridge such a stall.

- Tested in a local container with k3s `v1.37.3+k3s1` by freezing only the etcd file system: with the defaults k3s ended during a stall of 13 s, with the longer timeouts it kept running through 30 s
- The stall itself remains: the API answers slowly or not at all during that time, running pods are not affected
- Price: after a hard crash of k3s it can take up to 60 s until the old lease expires and new pods are scheduled again
- Alerts to Discord (`kubernetes/monitoring/kubectl/alert-rules.yaml`, group `k3s`): `K3sRestarted` (any start of k3s, also a planned one) and `EtcdDiskStalled` (a write took longer than 8 s; the leader election gives up after 45 s). Grafana dashboard "etcd": panels "Disk stalls" and "k3s uptime". Only the journal shows whether a restart was a crash
- Check on `k8sdev01`:

```bash
kubectl get lease -n kube-system    # HOLDER of the three components
journalctl -u k3s --since "7 days ago" | grep -E "leaderelection lost|slow fdatasync"
```

### Change the node address

Only needed **once** (the `node-ip` moves from the public IP to `k3s_node_ip`) or if the fixed address itself is ever changed. k3s does not start with a changed `node-ip`: the embedded etcd keeps the old peer address and k3s loops with "this server is not a member of the etcd cluster" (tested with k3s `v1.36.5+k3s1`). The role therefore stops with an error instead of rewriting `config.yaml`.

On `k8sdev01` as root. **All apps are down for a few minutes.**

1. Snapshot while k3s still runs (the local snapshots are not part of the backups): `k3s etcd-snapshot save --name vor-node-ip`
2. `systemctl stop k3s`. If k3s did not run (so no snapshot was possible) copy the etcd data cold instead: `cp -a /var/lib/rancher/k3s/server/db /root/k3s-db-vor-node-ip`
3. Create the address without touching k3s: `ansible-playbook -i inventory.ini site.yml --tags k3s_node_address`, check with `ip -4 addr show dummy0`
4. Set the new address in the config: `sed -i 's/^node-ip:.*/node-ip: 10.254.0.1/' /etc/rancher/k3s/config.yaml` (use the value of `k3s_node_ip`)
5. Reset the etcd membership: `k3s server --cluster-reset`. It reads `config.yaml`, keeps the data and exits after "restart without --cluster-reset flag now"
6. First start with the network policy controller off (otherwise k3s stops with "failed to find interface with specified node ip": the node object still holds the old IP until the kubelet has updated it): `echo 'disable-network-policy: true' >> /etc/rancher/k3s/config.yaml`, then `systemctl start k3s`. Wait until `kubectl get nodes -o wide` shows the new `INTERNAL-IP`
7. Remove the line again and restart: `sed -i '/^disable-network-policy:/d' /etc/rancher/k3s/config.yaml && systemctl restart k3s`
8. Check: `kubectl get nodes -o wide`, `kubectl get pods -A`, `kubectl get --raw /healthz/etcd`; then `ansible-playbook -i inventory.ini site.yml --tags k3s --check --diff` must show no change

Fallback if a step fails: restore the snapshot of step 1 (`k3s server --cluster-reset --cluster-reset-restore-path=<snapshot file in /var/lib/rancher/k3s/server/db/snapshots>`, see the k3s docs; not tested here). Steps 5-7 were tested in a local container with the pinned k3s version (the flag as command line argument, here as `config.yaml` key), not on the real host.

### Change the public IP

With the fixed node address the cluster does not care. Three steps:

1. Set the new IP (and gateway) in the network configuration of the host (depends on the hoster), check `ip -4 addr`, `ip route`, `ping -c 2 1.1.1.1`
2. `netbird status` must show `Management: Connected` (else `systemctl restart netbird`)
3. DNS: update the A records of the public hosts at Hetzner (public IP of `k8sdev01`, see [kubernetes.md](kubernetes.md#public-ingress-gateway)), check with `curl -I https://<host>`; check the cloud firewall of the hoster

Nothing to do for k3s, Prometheus, Ansible or Argo CD.

## Node exporter and update monitoring

- Debian package `prometheus-node-exporter` on `docker01` and `k8sdev01`, textfile dir `/var/lib/prometheus/node-exporter`
- No node-exporter pod in the Prometheus stack (same port 9100; host textfile metrics only exist on the host)
- Prometheus scrapes job `node-exporter` (`kubernetes/monitoring/helm/prometheus.yaml`)
- Mounts of kubelet and k3s are excluded (`node_exporter_mount_points_exclude`)

`node-update-status.timer` (hourly) writes `node-update-status.prom`:

| Metric | Meaning |
|---|---|
| `node_reboot_required_since_timestamp_seconds` | since when a reboot is needed, `0` if none (`/var/run/reboot-required` or a newer kernel image than the running one) |
| `node_pending_updates{type="all\|security"}` | packages `apt-get --simulate dist-upgrade` would install |
| `node_unattended_upgrades_last_run_timestamp_seconds` | last unattended-upgrades run |

- Security updates install automatically, **never reboot** (`unattended_upgrades_reboot: false`): a reboot of `k8sdev01` stops all apps for a moment
- Alerts to Discord (`alert-rules-os-updates.yaml`): `RebootRequired` (>7 days), `UnattendedUpgradesStalled` (no run for 3 days), `SecurityUpdatesPending` (3 days)
- Reboot `k8sdev01` yourself in a quiet moment (`sudo reboot`)
- Check: `systemctl status prometheus-node-exporter node-update-status.timer`, `curl -s localhost:9100/metrics | grep -E "node_pending_updates|node_reboot"`

### Volume usage (k8sdev01)

The kubelet reports the usage of the whole disk for every `local-path` volume (the volumes are plain directories), so `kubelet_volume_stats_*` is useless here. `node-pvc-usage.timer` (every 15 minutes, only the hosts of `node_exporter_pvc_usage_hosts`) writes `node-pvc-usage.prom` from the directories `/var/lib/rancher/k3s/storage/pvc-<uid>_<namespace>_<name>`:

| Metric | Meaning |
|---|---|
| `node_pvc_used_bytes{namespace,persistentvolumeclaim}` | bytes the volume takes on the disk (`du`) |

- Dashboard "Volumes" (`kubernetes/monitoring/kubectl/dashboard-volumes.yaml`), no alert
- A volume whose PVC was deleted but whose directory is still there stays listed until the directory is gone
- Check: `systemctl status node-pvc-usage.timer`, `curl -s localhost:9100/metrics | grep node_pvc_used_bytes`

## Scheduled jobs

All systemd timers set up by Ansible (no cron):

| Timer | Host | When | What |
|---|---|---|---|
| `gitops-deploy.timer` | `docker01` | every 3 hours 08:00-20:00 (`gitops_deploy_calendar`) and 3 minutes after every boot (`gitops_deploy_boot_delay`) | `deploy.sh --pull --metrics-file ...`, see [docker.md](docker.md#automatic-deploy) |
| `postgresql-apply.timer` | `docker01` | every 3 hours 08:30-20:30 (`postgresql_apply_calendar`) | `apply_declared.sh --pull --metrics-file ...`, see [databases.md](databases.md#automatic-apply) |
| `mariadb-apply.timer` | none (not deployed) | every 3 hours 08:45-20:45 (`mariadb_apply_calendar`) | `scripts/mariadb/apply_declared.sh --pull --metrics-file ...`, see [databases.md](databases.md#automatic-apply) |
| `gameserver-backup-<server>.timer` | `docker01` | 02:30 UTC (`gameserver_backup_calendar`) | `gameserver-backup.sh <server> ...`, see [backup-services.md](backup-services.md#game-servers) |
| `node-update-status.timer` | `docker01`, `k8sdev01` | 2 min after boot, then hourly | update metrics (above) |
| `node-pvc-usage.timer` | `k8sdev01` | 3 min after boot, then every 15 minutes | volume usage metrics (above) |
| unattended-upgrades | all | apt default | security updates, no reboot |

Backups, offsite sync and Vault backup run as containers/CronJobs, see [backups.md](backups.md).

## Database tuning

Included at the end of `postgresql` and `mariadb`, per database:

- `/etc/sysctl.d/70-<database>.conf`: `vm.swappiness=1`, `vm.dirty_*`, `net.core.somaxconn`, `net.ipv4.tcp_keepalive_time`, `fs.aio-max-nr`
- systemd drop-in `limits.conf`: `LimitNOFILE`, `OOMScoreAdjust=-900` (containers die first)
- THP via `/etc/tmpfiles.d/transparent-hugepage.conf`: `madvise` (host-wide)
- `limits.conf` is not used (systemd ignores it); service restarts once when the drop-in changes
- Values: role `defaults/main.yml`

PostgreSQL server settings (memory, planner, WAL) come from pgtune and live in `postgresql_settings` (role `postgresql`, `defaults/main.yml`). The role writes them to `/etc/postgresql/18/main/conf.d/60-gitops.conf` and restarts PostgreSQL when the file changes (short outage for Keycloak and the other containers on docker01). `io_method = io_uring` needs a PostgreSQL build with liburing and `kernel.io_uring_disabled = 0`, otherwise PostgreSQL does not start; check both on a new host (`SELECT enumvals FROM pg_settings WHERE name = 'io_method'`).

MariaDB server settings (InnoDB buffer pool, redo log, I/O, connections, temporary tables, `performance_schema` for the statement panels of the dashboard) live in `mariadb_settings` (role `mariadb`, `defaults/main.yml`) and are sized for the same budget as PostgreSQL: 8 GB RAM, 4 CPUs, SSD. The role writes them to `/etc/mysql/mariadb.conf.d/60-gitops.cnf` and restarts MariaDB when the file changes. Re-check them with MySQLTuner once there is real load (the run of 2026-11-28 saw no application tables). The same file sets `skip_name_resolve = ON`, so logins must use `%`, IPs or `localhost`, never host names.

## Game server access

Role `gameserver_access`: people upload to the game server folders over SFTP with their own SSH key. The compose projects of the game servers are deployed by `deploy.sh` as usual; this role only handles the files.

- Folders: `/srv/gameservers/<server>` (`gameserver_access_servers`), owner UID 1000 (the user in the LinuxGSM container, `debian` on docker01), group `gs-<server>` (GID from 20000), mode `2770` (setgid: new files stay in the group, others see nothing). `/srv/gameservers` itself belongs to root: it is the SFTP chroot and sshd refuses the login otherwise. `/root` is not used, it is `0700`.
- Users: `gameserver_access_users` in `group_vars/all/main.yml` (name, UID from 2000, servers, `ssh_keys`). The account has no shell and is in exactly the groups of its servers. The keys are in `/etc/ssh/authorized_keys.d/<name>` and `exclusive`: only what is in Git works. The list is the desired state: a person removed from it loses the account, its primary group and its keys on the next run (files stay). This applies to every member of the group `gameserver-sftp`, so do not add other accounts to it.
- ACL: a game server container creates its own folders with umask `022`, so the group could not write there (`Permission denied` in WinSCP). The role sets an ACL on every server folder (`g:gs-<server>:rwX`, also as default entry, so new files inherit it regardless of the umask). It applies only to what a program creates with a write mode for the group (usually `0666`/`0777`); a file it creates as `0644` explicitly stays read-only for the group.
- sshd: drop-in `60-gameserver-sftp.conf` with `Match Group gameserver-sftp`: chroot, `internal-sftp -u 0002` (uploads are group-writable), no forwarding, no TTY. The key-only settings of `base` still apply.
- Containers: the LinuxGSM image sets its user to `UID`/`GID` (`default.env`) and takes ownership of `/data` on every start. Set `GID` to the GID of `gs-<server>` (`UID=1000`), so the group of the folder survives and the people with SFTP access keep their rights. Other images that do not change the owner need `group_add: ["<gid>"]` instead.
- Adding a server or person: extend the lists, merge, run the playbook (`--tags gameserver_access`, dry run first, see [Run](#run)).
- The entry `example-person` (no key, so nobody can log in) is a placeholder: replace it. The only server so far is `vhserver` ([docker/vhserver](../docker/vhserver/docker-compose.yml)).
- To be checked after the first run: `sshd -T -C user=<name>,host=x,addr=127.0.0.1 | grep -iE 'chroot|forcecommand'` shows the Match block, and an `sftp` login sees only `/<server>` folders. The `Match` block must end with its file (it is the last one in the drop-in and nothing else in the main `sshd_config` may fall under it).
