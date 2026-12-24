# Concept: rootless Podman on docker01

Status: not pursued (2026-12-24), replaced by [k3s-three-nodes.md](k3s-three-nodes.md). Nothing was implemented. Everything marked **verify** has only been derived from the repository and must be tested on the host before it is relied on.

## Context

`docker01` runs the Compose projects of `docker/` with rootful Docker (Ansible role `docker`, [docker.md](../docker.md)). Two containers (`arcane`, `netbird-socket-proxy`) mount `/var/run/docker.sock`, which is root on the host. Published ports bypass UFW (DNAT into the FORWARD chain), so the role `firewall` maintains its own chain `DOCKER-USER` ([ansible.md](../ansible.md#firewall)).

## Goal

- Run the containers of `docker01` with rootless Podman under a dedicated, unprivileged user, so that a container escape or the API socket no longer means root on the host
- Keep the deploy model: Git is the source of truth, `scripts/docker/deploy.sh` and the timer `gitops-deploy` deploy the projects, secrets come from Vault

## Non-goals

- k3s and kubedock: they run on containerd in the cluster and are not affected
- Replacing Compose with Quadlet or Kubernetes YAML
- Raising image versions (Renovate stays in charge)

## Decisions

| Decision | Proposal | Reason |
|---|---|---|
| User of the containers | dedicated system user `containers` with linger and its own range in `/etc/subuid` and `/etc/subgid` | separate from personal and SFTP users; linger lets its units run without a login |
| Data location | `/srv/containers/<project>` instead of `/root/docker/<project>` | a rootless user cannot reach `/root` |
| Compose tool | the Compose plugin of Docker against the user socket of Podman, not `podman-compose` | `podman-compose` lacks features the projects use: `depends_on: condition: service_healthy`, `secrets: file`, `ipv4_address`, `internal` networks, `env_file` with `required: false` |
| Network backend | pasta (default of Podman 5) | keeps the client source IP, `rootlessport` does not |
| NetBird | migrates last, or stays on rootful Docker | SSH and Vault run through NetBird, a failed move locks out the host |

## Design per area

### Ansible

- New role `podman` replaces the role `docker` on `docker01`: packages `podman`, `passt`, `netavark`, `aardvark-dns`, the Docker CLI with the Compose plugin (client only, no `dockerd`)
- User `containers`, subuid/subgid range, `loginctl enable-linger`
- User units `podman.socket` and `podman-restart.service`. **verify**: does `podman-restart.service` of Podman 5.4 (Debian 13) also start containers with `restart: unless-stopped`?
- sysctl `net.ipv4.ip_unprivileged_port_start=80` for Traefik on 80 and 443
- cgroup v2 delegation: `deploy.resources.limits` only work if systemd delegates `memory` and `cpu` to the user (`cpus: '0.50'` of cAdvisor). **verify**: `cat /sys/fs/cgroup/user.slice/user-<UID>.slice/user@<UID>.service/cgroup.controllers`, otherwise a drop-in with `Delegate=` for `user@.service`
- Log rotation: `containers.conf` of the user instead of `daemon.json`. The `live-restore` setting and the drop-in `restart-socket-containers.conf` are dropped: there is no daemon whose restart leaves containers on an old socket

### Firewall

- Published ports become ordinary sockets on the host, so the INPUT chain of UFW filters them. `docker-user.rules.j2` and its task are dropped
- New UFW rules: public 80/tcp, 443/tcp, 3478/udp, 51820/udp, 2456-2457/udp; only on `wt0` (NetBird): 3552 (Arcane), 8081 (cAdvisor or its replacement), 9000/9001 (RustFS)
- Check from outside NetBird as today: `curl -m5 http://<public IP>:3552` must time out

### Access to host services

- Today `restic-backup` and `offsite-sync` reach PostgreSQL and the S3 through `host.docker.internal`, and UFW and pg_hba allow `172.16.0.0/12` (`ansible/group_vars/all/main.yml:112-113`)
- With pasta a connection to the host no longer comes from the container subnet. **verify**: which source address PostgreSQL sees, then adapt the UFW rule and pg_hba
- RustFS is itself a container: `restic-backup` and `offsite-sync` reach it by container name over the network `shared` instead of the host port

### Ownership and UID mapping

- Container root is the user `containers` on the host, every other container UID maps into its subuid range
- `docker/rustfs/pre-deploy.sh` sets `chown 10001:10001`: becomes `podman unshare chown 10001:10001`
- `vhserver` uses `GID=20000` so that the SFTP group `gs-vhserver` keeps its rights on `/srv/gameservers/vhserver`. Rootless that GID maps to a subgid and the SFTP users lose access. Needed: a mapping that keeps GID 20000 (`--gidmap`, `userns_mode: keep-id` or a group the user `containers` belongs to). **verify** which variant works with LinuxGSM, which changes the ownership of `/data` on every start
- Files owned by real root appear as `nobody` in a container: `restic-backup` only reads them when they are world-readable (the repository checkout, Arcane data)
- The textfile folder `/var/lib/prometheus/node-exporter` must be writable for the user `containers` (`restic-backup`, `offsite-sync`)

### Deploy and secrets

- `deploy.sh` requires `EUID 0`, reads `/etc/gitops/role_id` and `/etc/gitops/secret_id` and writes `/run/gitops/<project>/vault.env`
- Proposal: it runs as the user `containers` with `XDG_RUNTIME_DIR=/run/user/<UID>`, the AppRole files become readable for that user only (mode 600), the secrets go to `/run/user/<UID>/gitops/<project>/vault.env` (tmpfs, like today)
- The timers `gitops-deploy` and `gameserver-backup` get `User=containers` and the environment of the user (or become user units)
- The check `docker compose version` in `deploy.sh` stays valid with the Docker CLI against `DOCKER_HOST=unix:///run/user/<UID>/podman/podman.sock`

### Monitoring

- cAdvisor does not work rootless: `privileged` gives no real host rights, `/dev/kmsg`, `/var/lib/docker` and `--docker_only` no longer fit
- Replacement: `prometheus-podman-exporter` as a container of the user. The alerts on `job="cadvisor-docker"` (`kubernetes/monitoring/kubectl/alert-rules.yaml:438-448`) and `dashboard-docker-cadvisor.yaml` are rebuilt on its metrics. **verify** that it exposes memory usage, memory limit and OOM events per container

### Arcane and socket proxy

- The socket moves to `/run/user/<UID>/podman/podman.sock` (Docker-compatible API)
- `arcane`: `cgroup: host` is probably not allowed rootless. **verify** that Arcane works with Podman at all
- `netbird-socket-proxy`: **verify** that the API paths of Podman match `-allowGET=/v1\.[0-9]{1,2}/...` and that the Docker provider of Traefik works against it

### DNS

- `rustfs` relies on the Docker DNS forwarding to the NetBird resolver of the host (`auth.pcloud.rjst.de`). **verify** with aardvark-dns and pasta; the `dns: 1.1.1.1` overrides of `restic-backup` and `offsite-sync` may become unnecessary

## Migration

Podman and Docker run side by side on `docker01` during the move, one project at a time:

1. Base: role `podman`, user, sysctl, cgroup delegation, UFW rules for the Podman ports
2. Monitoring: the cAdvisor replacement and `arcane`, so the metrics are there before the services move
3. `rustfs`, `restic-backup`, `offsite-sync`: test the way to PostgreSQL and RustFS and the secrets; data moves from `/root/docker` to `/srv/containers` with `podman unshare chown`
4. `vhserver`: GID mapping, test the SFTP access
5. `netbird` last, in a maintenance window with access to the provider console, after the client IP has been proven with pasta. Named volumes (`netbird_data`, `netbird_traefik_letsencrypt`, `netbird_proxy_certs`, `crowdsec_db`) are copied from `/var/lib/docker/volumes` with a fresh `netbird_backup.sh` as fallback. Alternative: NetBird stays on rootful Docker
6. Remove Docker, the role `docker`, `docker-user.rules.j2` and the drop-in; update `docs/docker.md`, `docs/ansible.md`, `docs/backups.md`, `docs/backup-services.md`, `docs/netbird.md` and the scripts (`docker` commands, paths)

## Rollback

- Per project until step 6: stop it under Podman, deploy it again with Docker (`deploy.sh` of the previous revision); data under `/root/docker` stays until the project runs stable under Podman
- After step 6: `git revert` restores the role `docker`, Ansible installs Docker again, the data must be moved back

## Open questions

- Source address of container connections to PostgreSQL with pasta
- GID mapping of `vhserver` with LinuxGSM
- Restart of `unless-stopped` containers after a reboot
- Arcane and the socket proxy against the Podman API
- Metrics of `prometheus-podman-exporter` for the existing alerts
- Whether NetBird moves at all
