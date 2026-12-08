# Docker host

Compose projects in `docker/`, deployed by `scripts/docker/deploy.sh` on `docker01`.

| Project | Purpose |
|---|---|
| `restic-backup`, `offsite-sync`, `rustfs` | backups, see [backups.md](backups.md) |
| `netbird` | self-hosted NetBird server, see [netbird.md](netbird.md) |
| `keycloak`, `keycloak-config` | login, see [keycloak.md](keycloak.md) |
| `vhserver` | Valheim server (LinuxGSM), files over SFTP, see [ansible.md](ansible.md#game-server-access) |
| `arcane` | Docker web UI, see [Arcane](#arcane) |
| `cadvisor` | container metrics |
| `pokelit-bot` | game bot, see [Pokelit bot](#pokelit-bot) |

- Every service has the label `gitops.type`: `gameserver`, `backup`, `infra` or `app` (own application, `pokelit-bot`). A new service gets one too, on every service of a project with several (list style `- gitops.type=infra` where the labels are a list, as in `netbird`). The label sorts containers (`docker ps --filter label=gitops.type=backup`); nothing else reads it yet
- Compose recreates a container only when its own configuration changed, never when the content of a mounted file did. A project that mounts a script (`restic-backup`: `backup.sh`, `offsite-sync`: `sync.sh`) therefore has the label `gitops.files-hash: "${GITOPS_FILES_HASH:-}"`: `deploy.sh` sets the variable to a checksum of the files of the project folder, so a changed script recreates the container (a running backup of `restic-backup` stops with it, the nightly run is at 04:00 local time, the deploy window 08:00-20:00). Use `deploy.sh` for such projects, a bare `docker compose up -d` sets an empty hash and recreates the container. Another project that mounts files and should be recreated on a change gets the same label
- Images pinned by digest, updated by Renovate ([updates.md](updates.md)). Exceptions: `netbird` (plain tags) and `pokelit-bot` (own image, the tag is the bot's commit)
- Per project: `default.env` (all variables, empty secrets; the secret file projects list no secrets there), `vault.env.example` (keys from Vault; `NAME=` required, `#NAME=` optional)
- Projects with secrets: `rustfs`, `restic-backup`, `offsite-sync`, `keycloak`, `keycloak-config`, `arcane`, `netbird`

## Network

- Projects with one container (`cadvisor`, `offsite-sync`, `restic-backup`, `rustfs`, `keycloak`, `keycloak-config`, `pokelit-bot`, `arcane`, `vhserver`) share the network `shared` (`172.28.0.0/24`). `deploy.sh` creates it when it is missing; the compose files declare it `external`. Containers reach each other by container name (`keycloak-config` reaches `http://keycloak:8080`)
- Their access to the host (PostgreSQL, MariaDB, S3) goes through `host.docker.internal`; Keycloak is reached by container name (`http://keycloak:8080`), because its published port 8180 is not open in UFW. The UFW rules allow `172.16.0.0/12`: a network outside of it (Docker takes `192.168.x` when `172.16.0.0/12` is used up) would lose that access
- `netbird` (fixed subnet `172.30.0.0/24`, Traefik `172.30.0.10`) stays as it is
- After the first deploy the old networks (`cadvisor_default`, `offsite-sync_default`, `restic-backup_default`, `rustfs_default`, `keycloak`) are empty: `scripts/docker/cleanup.sh` lists them, remove by hand with `docker network rm <name>`

## Arcane

Arcane can inspect running containers and work with named Docker volumes through the Docker socket. Its database and application data live in `/root/docker/arcane/data`. Docker deployments continue through `deploy.sh`. The Git checkout is outside the Arcane container.

1. Before merging, run `scripts/vault/Generate-Secrets.ps1` ([vault.md](vault.md#secrets)): it creates `ARCANE_ENCRYPTION_KEY` and `ARCANE_OIDC_CLIENT_SECRET` in `docker/arcane` and `ARCANE_CLIENT_SECRET` (the same value as the OIDC client secret) in `docker/keycloak-config`.
2. From `/root/gitops` on `docker01`, run `sudo scripts/docker/deploy.sh keycloak-config` and check `docker logs keycloak-config` for a successful import. Arcane is part of `ALL_PROJECTS`: the deploy timer starts it within 3 hours of the merge, or run `sudo scripts/docker/deploy.sh arcane` at once. Without the two Vault secrets the timer fails on `arcane` (see `DockerDeployNeverReported`).
3. NetBird dashboard: reverse proxy service `arcane.proxy.rjst.de` to port `3552` of the Docker host, restricted to your peers, then open `https://arcane.proxy.rjst.de`. A container cannot reach `https://auth.proxy.rjst.de` (`403`), so Arcane calls Keycloak's token, userinfo and JWKS endpoints on `http://keycloak:8080` over the shared network (set in `default.env`, like RustFS in [backup-services.md](backup-services.md)); the browser uses the public authorization endpoint.
4. Roles come from Keycloak, like for the other apps: give a user the client role `admin` of the client `arcane` (Users > Role mapping). `ARCANE_OIDC_ROLE_MAPPINGS` in `docker/arcane/default.env` turns it into the Arcane role `role_admin` on every startup; these mappings are read-only in the Arcane UI. Admin means control of the Docker socket, so grant it only to people who may be root on `docker01`. For scoped roles (a project or volume) map further claim values under **System → Groups** in Arcane.
5. For the initial setup and recovery, sign in as `arcane` with the initial password from `/app/data/initial-admin-password` in the container and set a new password. Then test a Keycloak login with a user that has the role.

Before the first deploy with the bind mount, including a fresh install, create the data directory on `docker01` with `sudo install -d -m 0700 -o 65532 -g 65532 /root/docker/arcane/data`. When moving from `arcane_data`, start with this directory empty and follow step 5. Keep `arcane_data` for rollback until the new instance is healthy and Keycloak login works.

## Pokelit bot

Own Node.js app with a headed Chromium (not a Spring app, so not built by Jenkins). The source is **not** in this repository: the image is built from `github.com/ToXiCCuss/pokelit-bot` with `npm run release` (on a developer machine) and pushed to the **private** Docker Hub repository `toxiccuss/plbot`, tagged with the bot's commit. The image holds the bot code, so the repository must stay private; the release script refuses to push while Docker Hub shows it publicly. The project is in `ALL_PROJECTS`: the timer deploys a new tag like any other change.

- Login of the game account (`BOT_LOGIN_NAME`, `BOT_LOGIN_PASSWORD`) is in Vault `docker/pokelit-bot`; `BOT_REGION` is in `default.env`
- **New code:** in the bot repository `npm run release`, then set the printed tag in `docker/pokelit-bot/docker-compose.yml` and merge. Push the image **before** the merge, or the next timer run fails on `pokelit-bot` (`DockerDeployFailed`). Rollback: `git revert` of the tag change
- **Pull login:** `deploy.sh` reads `docker/registry/dockerhub` from Vault (`REGISTRY_LOGINS`) and logs in with a temporary Docker config that is removed after the run, so no credentials stay on the host. The token is a Docker Hub personal access token of `toxiccuss` with **Read-only** scope (Account settings → Personal access tokens). A token that expires makes the deploy of a new tag fail; the running container is not affected:
  ```bash
  vault kv put docker/registry/dockerhub server=docker.io username=toxiccuss token=-   # paste the token, then Ctrl+D
  ```
- The Chromium profile lives in `/root/docker/pokelit-bot/profile`, the logs in `/root/docker/pokelit-bot/logs`
- Every release leaves a tagged image on `docker01`; `cleanup.sh` lists the old ones, remove them by hand with `docker rmi toxiccuss/plbot:<tag>`
- Renovate leaves the image alone (`renovate.json`): it cannot read the private repository

### Move from the image built on the host

Once, on `docker01`, before the first deploy with the Docker Hub image. Store the token in Vault first (see above), keep the old image until the bot runs:

```bash
sudo install -d -m 0700 /root/docker/pokelit-bot
sudo mv -T --no-clobber /opt/pokelit-bot/logs /root/docker/pokelit-bot/logs
cd /root/gitops && sudo scripts/docker/deploy.sh --pull pokelit-bot
sudo docker logs --tail 50 pokelit-bot
```

Then `/opt/pokelit-bot` and the image `pokelit-bot-pokelit-bot` are no longer used: remove them with `sudo rm -rf /opt/pokelit-bot` and `sudo docker rmi pokelit-bot-pokelit-bot`. Rollback before that: revert the compose change, move the logs back and deploy `pokelit-bot` again; the old image is still on the host.
- Look into the bot's browser (e.g. to set the partner): on `docker01` start VNC with `sudo docker exec pokelit-bot x11vnc -display :99 -forever -nopw -rfbport 5900 -bg`, tunnel it with `ssh -L 5900:localhost:5900 <user>@docker01` and connect a VNC client to `localhost:5900`. Stop it afterwards with `sudo docker exec pokelit-bot pkill x11vnc`. The port is bound to `127.0.0.1` only, because VNC runs without a password

### Move an existing Pokelit profile

On `docker01`, prepare the profile before the first deploy with the bind mount. This copies the complete directory from the stopped container with its ownership and permissions. The final rename publishes the copy only after it succeeds.

```bash
(
  set -euo pipefail
  base=/root/docker/pokelit-bot
  sudo test ! -e "$base/profile"
  sudo test ! -L "$base/profile"
  mount=$(sudo docker inspect --format '{{range .Mounts}}{{if eq .Destination "/app/profile"}}{{.Type}}:{{.Name}}{{end}}{{end}}' pokelit-bot)
  test "$mount" = volume:pokelit-bot_pokelit-profile
  sudo install -d -m 0700 "$base"
  stage=$(sudo mktemp -d -- "$base/.profile.XXXXXX")
  sudo docker stop --time 40 pokelit-bot
  sudo docker cp -a pokelit-bot:/app/profile "$stage/"
  sudo mv -T --no-clobber -- "$stage/profile" "$base/profile"
  sudo rmdir -- "$stage"
)
```

Then deploy from the updated Git checkout with `sudo scripts/docker/deploy.sh pokelit-bot` and verify that the bot can use its existing login. If the copy fails before deployment, start the previous container with `sudo docker start pokelit-bot`. Keep the named volume for rollback. After deployment, rollback for either project means reverting the Compose change in Git and deploying that project again. Any data written to the bind mount after switching stays in the host directory.

## Deploy

Idempotent: a project is only recreated when its compose file, image or environment changed.

```bash
sudo scripts/docker/deploy.sh                            # all projects, fixed order
sudo scripts/docker/deploy.sh restic-backup offsite-sync # only these
sudo scripts/docker/deploy.sh --pull rustfs              # git pull --ff-only first
sudo scripts/docker/deploy.sh --list
```

| Script | Purpose |
|---|---|
| `deploy.sh` | deploy; never removes anything |
| `undeploy.sh <project>...` | remove containers and networks (data and volumes stay); asks first, `--yes` skips |
| `cleanup.sh [--apply]` | dry run lists unused Docker resources; `--apply` removes only untagged unused images and build cache |
| `backup-now.sh [--background]` | all backups + offsite sync now (log: `/var/log/backup-now.log`) |
| `setup-backup-host.sh`, `setup-rustfs.sh`, `restore.sh` | see [backups.md](backups.md) |

- `cleanup.sh` only lists: tagged images without container, volumes (data), stopped containers, networks, `netbird-rollback/*`
- Containers mounting `/var/run/docker.sock` (`arcane`): Docker runs with `live-restore`, so a `dockerd` restart leaves them on the old socket. Role `docker` adds a drop-in `docker.service.d/restart-socket-containers.conf` that restarts `docker_socket_containers` after each start
- Move from the old management UI (once): `git pull`, `setup-backup-host.sh`, secrets into Vault, then deploy project by project with `--adopt` (removes the same-named container of another Compose project; short interruption, data stays), finally remove the old UI container

## Automatic deploy

Timer `gitops-deploy.timer` (role `gitops_deploy`) runs `deploy.sh --pull --metrics-file ...` in `/root/gitops` every 3 hours 08:00-20:00 (`gitops_deploy_calendar`), not at night. Only projects whose compose file, image or Vault secret changed are recreated. **Rollback = `git revert` on `master`.**

```bash
sudo ansible-playbook -i inventory.ini site.yml --tags gitops_deploy --check --diff   # in /root/gitops/ansible
sudo ansible-playbook -i inventory.ini site.yml --tags gitops_deploy
systemctl list-timers gitops-deploy.timer
journalctl -u gitops-deploy -n 100
sudo systemctl stop gitops-deploy.timer     # pause, e.g. while editing /root/gitops by hand
```

| Topic | Detail |
|---|---|
| Preconditions | AppRole files `/etc/gitops/role_id`, `secret_id`; without `role_id` the run is skipped |
| Pull fails | no error, no alert: `deploy.sh` logs a warning and deploys the checkout as it is (`gitops_deploy_pull_success` is `0` until the next successful pull) |
| Vault unreachable | projects with secrets are not deployed (no fallback); `DockerDeployFailed` after 30 min |
| Metrics | `/var/lib/prometheus/node-exporter/gitops-deploy.prom`: `gitops_deploy_project_success{project}`, `gitops_deploy_pull_success`, `gitops_deploy_last_success_timestamp_seconds`, `gitops_deploy_last_run_timestamp_seconds`, `gitops_deploy_revision_info{revision}` |
| Alerts | `kubernetes/monitoring/kubectl/alert-rules.yaml` (`gitops-deploy`) via Alertmanager to Discord |
| First rollout | merge to `master`, `git pull` on the host, run the Ansible command; `DockerDeployNeverReported` waits 2 h |
| Manual run | `deploy.sh` without `--metrics-file` does not touch the metrics |
| Not covered | `netbird` (SSH and Vault go through NetBird, see [netbird.md](netbird.md#server)) is not deployed by the timer, see [Memory limits](#memory-limits) |

## Memory limits

`deploy.resources.limits.memory` in the compose files under `docker/` caps each long-running container of the compose projects in this repo, so a leak in one of them cannot starve the host. Other workloads on docker01 that are not deployed from here have no limit from this repo, and several containers growing at once can still exhaust the host RAM. Exceptions: the one-shot job `keycloak-config` has no limit, and the limit of `cadvisor` (256M) predates this rule. Each value is the 7-day peak of the container times 1.5 (times 2 for `pokelit-bot` and `vhserver`, their memory grows with load: browser pages and players), rounded up to 64M, at least 128M (measured 2026-12). Re-measure when an alert fires and raise the limit if the new peak is legitimate:

```promql
max_over_time(container_memory_working_set_bytes{job="cadvisor-docker"}[7d])
```

Alerts (`alert-rules.yaml`, group `docker-containers`, via Alertmanager to Discord): `DockerContainerNearMemoryLimit` (working set above 90 % of the limit for 15 min; containers without a limit, such as `keycloak-config`, are skipped) and `DockerContainerOOM` (an OOM kill in the last 10 min).

A changed limit recreates the container. **The timer does not deploy `netbird`** (not in `ALL_PROJECTS` of `scripts/docker/deploy.sh`), so its limit only applies after `sudo scripts/docker/deploy.sh netbird`. Recreating NetBird briefly drops the VPN (SSH and Vault go through it), so run it from a session that survives that.

## Secrets from Vault

Secrets live in Vault (KV `docker`, secret `docker/<project>`), never in repo or host files. There is no `override.env`.

```mermaid
sequenceDiagram
  participant D as deploy.sh
  participant V as Vault
  participant C as Compose
  D->>V: AppRole login (role_id, secret_id)
  V-->>D: token
  D->>V: read docker/project
  V-->>D: keys
  D->>D: check required keys of vault.env.example
  D->>D: write /run/gitops/project/vault.env (tmpfs, 600)
  D->>C: docker compose up
  D->>D: remove vault.env (env_file projects only)
```

| Topic | Detail |
|---|---|
| Login | AppRole `docker01` (policy `docker`, in `infra/kubectl/kube-vault-config.yaml`); files `/etc/gitops/role_id`, `secret_id` (600) |
| Setup | KV engine `docker` and the files: [vault.md](vault.md#approle-logins-of-the-hosts) |
| **No CIDR binding** | Vault sees a pod address (`10.42.x.x`), else "source address unauthorized by CIDR restrictions" |
| Compose (env_file) | default: reads `default.env` and `vault.env` (later wins; `vault.env` optional only so `docker compose logs` works). The values are environment variables of the container: visible in `docker inspect`, `docker exec env` and Arcane, and stored in the container configuration on disk |
| Compose (secret file) | the projects in `SECRETS_AS_FILE` of `deploy.sh` (`restic-backup`, `offsite-sync`): `vault.env` is a Compose secret, the container sees it as `/run/secrets/vault_env` and its script sources it (`common.sh`, `sync.sh`). Not part of the container environment, so not in `docker inspect`, `docker exec env` or Arcane. `default.env` holds no secret names for them |
| Secret file stays | `/run/gitops/<project>/vault.env` is not removed for these projects: Docker mounts it at every start of the container, also after a crash. It is RAM only (tmpfs, 600, root) |
| After a reboot | `/run` is empty: `restic-backup` and `offsite-sync` do not start until `sudo scripts/docker/deploy.sh` ran again (or the next timer run, 08:00-20:00). Prometheus alerts on the missing run. No automatic start at boot (decision) |
| S3 keys | `restic-backup`, `offsite-sync` get theirs from `docker/s3/<identity>` (added by `deploy.sh`) |
| Needs | `curl`, `jq` on the host |
| Values | no single quote or control character (line break); `deploy.sh` refuses them |
| Vault down / secret missing | project not deployed, running containers untouched, no fallback |
| Deploy only with `deploy.sh` | a manual `docker compose up` has no `vault.env`: env_file projects start without secrets, secret file projects do not start |

New or changed secret:

1. `vault kv patch docker/<project> NAME=value` with an admin token (`vault kv put` replaces the whole secret). A new variable in the example file is reported by `deploy.sh` after `git pull`
2. `sudo scripts/docker/deploy.sh <project>`: Compose sees the changed environment (secret file projects: the label `gitops.secrets-hash`) and recreates the container (data lives in host folders)

Example: `vault kv put docker/keycloak KC_DB_USERNAME=... KC_DB_PASSWORD=... KC_BOOTSTRAP_ADMIN_PASSWORD=...`, then `sudo scripts/docker/deploy.sh keycloak`.

- **Total Vault loss:** restore Vault first ([backups.md](backups.md#restore)), then deploy projects. Restic passwords of the Vault repository and the pCloud `rclone.conf` are in the password manager (pCloud backups need neither S3 nor Vault)
