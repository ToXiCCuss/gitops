# Backups

All backups of the Docker host go to the local RustFS S3 first, then once a night to pCloud. Every service is its own Compose project (setup per service: [backup-services.md](backup-services.md)).

## Overview

```mermaid
flowchart LR
  vault[("Vault (Kubernetes)")]
  subgraph host["Docker host"]
    vault -->|"snapshot API, periodic token"| vaultbackup["vault-backup (restic)"]
    keys["Key files"] -->|read-only| resticbackup["restic-backup (restic)"]
    pg[("PostgreSQL, MariaDB")] -->|"pg_dump, mariadb-dump"| resticbackup
    resticbackup -->|"buckets backups, databases"| s3[("RustFS S3")]
    vaultbackup -->|bucket vault| s3
    netbird["NetBird server (netbird_backup.sh, restic)"] -->|bucket netbird| s3
    s3 -->|read-only identity| sync["offsite-sync (rclone, 05:00 UTC)"]
  end
  forgejobackup["forgejo-backup (CronJob in Kubernetes, restic)"] -->|bucket forgejo| s3
  sync -->|"rclone sync, deleted files go to Backups-deleted"| pcloud(["pCloud"])
```

| Service | Task | Notes |
|---|---|---|
| RustFS | local S3 staging | one identity per service (`docker/rustfs/identities.json`, keys in Vault); offsite sync is read-only |
| restic-backup | one nightly run: key files + SQL dumps of all PostgreSQL/MariaDB databases, forget, prune, check; also checks the Vault and NetBird repositories | repositories `backups/docker`, `databases/restic`; reports every step to Prometheus |
| vault-backup | daily Raft snapshot of Vault | periodic read-only token, repository `vault/raft`, own retention |
| NetBird backup | config + database of the NetBird server (`scripts/netbird/`) | repository `netbird/restic`, own retention, runs before each upgrade and by hand |
| forgejo-backup | CronJob: stops Forgejo, dump + data volume in one snapshot, starts it | repository `forgejo/restic`, see [apps.md](apps.md#forgejo) |
| Offsite sync | copies the whole S3 to pCloud and verifies | deleted/overwritten files stay 30 days in `Backups-deleted` |

- Everything writes to the S3 only; pCloud is written by the offsite sync alone
- **Not covered:** Kubernetes PVCs except Forgejo, etcd snapshots, Jenkins build history, Traces and Loki logs are also not covered
- MariaDB is only backed up once `MARIADB_PASSWORD` is in the Vault secret `docker/restic-backup`

## Retention, checks and schedule

| Data | Daily | Weekly | Monthly | Set in |
|---|---|---|---|---|
| Vault | 14 | 8 | 12 | `vault-backup` (`restic forget --prune` after each run) |
| SQL dumps | 14 | 8 | 6 | `restic-backup` (`DATABASES_KEEP_*`, per engine) |
| Key files | 7 | 4 | 6 | `restic-backup` (`KEEP_*`) |
| NetBird | 0 | 8 | 6 | `netbird_backup.sh` (`RESTIC_KEEP_*` in `/etc/netbird-backup.cred`) |
| Forgejo | 14 | 8 | 6 | `kubernetes/cicd/kubectl/forgejo-backup.yaml` (`KEEP_*`) |
| Deleted files in pCloud | 30 days | | | `RETENTION_DAYS` of the offsite sync |

| Check | How |
|---|---|
| Repository + data sample | `restic-backup` nightly on `docker`, `databases`, `vault`, `netbird` and `forgejo`: `restic check` with 10% read-data subset (`CHECK_READ_DATA_SUBSET`), whole repo read after ~10 nights |
| Offsite copy | `rclone check --one-way --size-only` S3 -> pCloud after each sync (no common hash); mismatch fails the sync |
| Failed jobs | Discord for offsite sync, `netbird_backup.sh`, optional `restic-backup`; Alertmanager -> Discord for the CronJobs `vault-backup` and `forgejo-backup` |
| Missing runs | Prometheus age alerts ([below](#backup-age-alerts)) |
| Restorable | by hand once per quarter, from **pCloud** |

| Time (UTC) | Job |
|---|---|
| 02:00 | forgejo-backup (Forgejo stopped 1-2 min) |
| 02:30 | vault-backup |
| 03:00 | restic-backup (key files, SQL dumps, forget, prune, checks of the repositories) |
| 05:00 | offsite sync + check (nothing writes to the S3 any more) |

## Discord alerts

Only failures are posted. A job that does not run at all sends nothing: look at `docker ps` now and then, and see [age alerts](#backup-age-alerts).

1. Create a channel only for alerts: **Edit Channel > Integrations > Webhooks > New Webhook**, copy the URL
2. The URL is a secret, keep it out of Git
3. Enter it where the job runs:

| Job | Where |
|---|---|
| `offsite-sync`, `restic-backup` | `DISCORD_WEBHOOK_URL` in Vault `docker/<project>` (`vault kv patch`), then `sudo scripts/docker/deploy.sh <project>` |
| `netbird_backup.sh` | `sudo ./netbird_backup_setup.sh --discord-webhook <url>` (writes `/etc/netbird-backup.cred`) |

4. Test, a message must appear:

```bash
curl -H 'Content-Type: application/json' -d '{"content":"test"}' '<webhook url>'
docker exec offsite-sync sh -c 'wget -q -O /dev/null --header "Content-Type: application/json" --post-data "{\"content\":\"offsite-sync test\"}" "$DISCORD_WEBHOOK_URL"'
```

- An old `PUSH_URL` in a Vault secret or `/etc/netbird-backup.cred` is ignored: delete the line

## Backup age alerts

`offsite-sync`, `restic-backup` write `backup_last_success_timestamp_seconds{backup="<job>"}` to `/var/lib/prometheus/node-exporter/<job>.prom` after each success (`restic-backup`: only when every step worked). Rules in `kubernetes/monitoring/kubectl/alert-rules.yaml` fire when the last success is older than 26 h or a job never reported.

| Metric | Written by | Alert |
|---|---|---|
| `backup_last_success_timestamp_seconds{backup}` | the three jobs | older than 26 h / never reported |
| `restic_step_success{repository,step}`, `restic_step_last_success_timestamp_seconds`, `restic_step_duration_seconds` | `restic-backup`, per step (`backup`, `forget`, `prune`, `check` of `docker`; `backup-postgresql`, `backup-mariadb`, `forget`, `prune`, `check` of `databases`; `check` of `vault`, `netbird`) in `restic-backup-<repository>-<step>.prom` | `ResticStepFailed` |
| `gameserver_backup_success{server}`, `gameserver_backup_last_run_timestamp_seconds`, plus `backup_last_success_timestamp_seconds{backup="gameserver-<server>"}` and `backup_last_duration_seconds` | `gameserver-backup.sh` (timer per game server), `gameserver-backup-<server>.prom` | `GameserverBackupFailed`, `BackupTooOld` (26 h), `GameserverBackupNeverReported` |
| `restic_repository_size_bytes`, `restic_repository_snapshots`, `restic_repository_newest_snapshot_timestamp_seconds` (UTC) | last step `stats`, `restic-backup-<repository>-repository.prom` | none; Backups dashboard tables/graph |

- `restic-backup` deletes `restic-backup-<repository>-<step>.prom` of a repository it no longer knows (`REPOSITORIES` in `backup.sh`) at the start of every run: the node_exporter would serve such a file with its last values for ever. A new repository goes into `REPOSITORIES`/`CHECK_ONLY_REPOSITORIES`, a retired one needs no manual cleanup
- Alerts go through Alertmanager to Discord (webhook in Vault `argocd/data/prometheus#discord_webhook_url`)
- `netbird_backup.sh` writes no metric (only its own Discord message; NetBird is backed up by hand with each update)
- Run log of `restic-backup`: `docker logs restic-backup`
- Check after first deploy: `curl -s localhost:9100/metrics | grep backup_last` on `docker01`

## Setup order

1. pCloud remote: on a machine with browser + rclone run `rclone authorize "pcloud"`, keep the token JSON (setup script asks for it and creates remote `pCloud` in `/root/.config/rclone/rclone.conf`; an existing remote is reused)
2. Discord webhook ([above](#discord-alerts))
3. Prepare the host (data directories, `rclone.conf`, pCloud check): `sudo scripts/docker/setup-backup-host.sh`
4. RustFS ([backup-services.md](backup-services.md#rustfs)): keys in Vault, deploy `rustfs`, `sudo scripts/docker/setup-rustfs.sh` (buckets `backups`, `databases`, `vault`, `netbird`, users, policies)
5. Secrets into Vault (`vault kv put docker/<project> ...`, admin token); `deploy.sh` lists what is missing:

| Secret | Keys |
|---|---|
| `docker/restic-backup` | `RESTIC_PASSWORD_DOCKER`, `RESTIC_PASSWORD_DATABASES` (new: `openssl rand -base64 24`, also into the password manager), `POSTGRES_PASSWORD`, optional `MARIADB_PASSWORD` ([dumps](backup-services.md#database-dumps)), `RESTIC_PASSWORD_VAULT`, `RESTIC_PASSWORD_NETBIRD` (= `RESTIC_PASSWORD` of `docker/vault-backup` = first line of `/root/restic`), optional `DISCORD_WEBHOOK_URL` |
| `docker/offsite-sync` | `DISCORD_WEBHOOK_URL` |
| `docker/vault-backup` | `VAULT_TOKEN`, `RESTIC_PASSWORD` (Vault repository); kept as the source of `argocd/vault-backup` (CronJob, [backup-services.md](backup-services.md#vault-backup)) and of `RESTIC_PASSWORD_VAULT` |

`VAULT_TOKEN` is a periodic token that may only read the Raft snapshot (policy `vault_snapshot`, `infra/kubectl/kube-vault-config.yaml`). Create it once with an admin token (shown once):

```bash
vault token create -policy=vault_snapshot -period=768h -orphan -field=token
vault kv patch docker/vault-backup VAULT_TOKEN=<token>
vault kv patch argocd/vault-backup token=<token>
```

- `docker01` must reach `https://vault.k8sdev.rjst.de`: it is a NetBird peer in group `k8s-users` (policy `k8s-users` -> `kubernetes-services`, see [netbird.md](netbird.md#configuration-for-kubernetes))

6. Deploy: `sudo scripts/docker/deploy.sh restic-backup offsite-sync`; the Vault backup is the CronJob `vault-backup` ([backup-services.md](backup-services.md#vault-backup))
7. Database backup logins ([dumps](backup-services.md#database-dumps)), test: `docker exec restic-backup sh /backup.sh now`
8. Restic passwords and `rclone.conf` into the password manager (without them pCloud backups are unreadable)

- Keycloak (`8180`) and the S3 port (`9000`) are published on all interfaces: restrict them to NetBird with a host firewall and NetBird policies
- Schedule backups between 01:00 and 03:00 so they finish before the sync

## Test the restore

A backup never restored is not a backup. After the first nightly sync, then quarterly, restore a volume or database from **pCloud**, not the local S3. Key files: `sudo scripts/docker/restore.sh --from pcloud restore docker`. Game server saves: the test in [Game servers](#game-servers) (it does not touch the running server).

## Rotate restic passwords

`scripts/vault/Rotate-ResticPasswords.ps1` (PowerShell 5.1 or 7, Vault CLI and SSH to the Docker host on your PC) changes the password of a restic repository without a moment in which the repository cannot be opened. A repository can have several keys, so the old one stays until everything uses the new one:

1. **Add**: a new key is added with the old password and tested (the repository opens with it, the old key is still there).
2. **Vault**: the new password is written to every place that holds it and read back. If that fails, the new key is removed again and the Vault values that were changed are restored.
3. **Consumers** get the new password (see the table).
4. **Remove**: the old key is removed, using the new password. The tool first checks that the container `restic-backup` really opens the repository with the new key.

Before the first run: `ssh root@docker01 true` must work without a question (the tool calls ssh with `BatchMode`), so accept the host key once and have your key in the `ssh-agent`.

```powershell
$env:VAULT_ADDR = 'https://vault.k8sdev.rjst.de'
vault login -method=oidc role=default
.\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01                                  # status of all repositories
.\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01 -Action Rotate -Deploy -DryRun   # the plan
.\scripts\vault\Rotate-ResticPasswords.ps1 -SshHost root@docker01 -Action Rotate -Deploy           # add, deploy, remove
# step by step: -Action Add, do the steps of the table, deploy restic-backup, then -Action Remove
```

| Repository | Places in Vault (all are changed) | Other consumers (the old key goes only after they have the new password) |
|---|---|---|
| `docker`, `databases` | `docker/restic-backup#RESTIC_PASSWORD_<NAME>` | only the container `restic-backup` (recreated by `-Deploy`) |
| `vault` | `docker/restic-backup#RESTIC_PASSWORD_VAULT`, `docker/vault-backup#RESTIC_PASSWORD`, `argocd/vault-backup#restic_password` | CronJob `vault-backup`: Hard Refresh of the Application `secrets` in Argo CD |
| `forgejo` | `docker/restic-backup#RESTIC_PASSWORD_FORGEJO`, `argocd/forgejo#backup.restic_password` | CronJob `forgejo-backup`: the same Hard Refresh |
| `netbird` | `docker/restic-backup#RESTIC_PASSWORD_NETBIRD` | `/root/restic` on the host: the tool replaces it (mode 600, in one step) |

- The container reads the passwords once at its start. Until it is recreated (`-Deploy` = `scripts/docker/deploy.sh restic-backup`), it uses the old one, so **Remove refuses** while the container is on the old key. A recreated container installs its tools first (`apk add restic ...`), so the tool waits until it can run restic (`-WaitForContainerSeconds`, default 180); if it cannot, the old keys stay and `-Action Remove` finishes the rotation later. For `vault` and `forgejo` it also asks you to confirm the Hard Refresh: **type `yes` in full, `y` is refused** (nothing is removed then; `-Action Remove` asks again). `-ConsumersUpdated` answers in advance, use it only after the tests. Every key is confirmed one by one (`-Yes` skips that, `-KeyId` names a key).
- **`vault` and `forgejo` in one run:** `-Action Rotate -Deploy -Repository vault, forgejo` adds both keys, recreates the container and then waits at the question "Is that done?". The old keys stay valid while it waits: do the Hard Refresh of the Application `secrets` (it renders both Secrets), start the CronJobs once by hand (`kubectl -n vault create job vault-backup-test --from=cronjob/vault-backup`, `kubectl -n forgejo create job forgejo-backup-test --from=cronjob/forgejo-backup`), read their logs, delete the test jobs, and type `yes` only when both ran without `wrong password or no key found`.
- **A place that does not exist is skipped, not created** (the tool says so). For `vault` that is `docker/vault-backup#RESTIC_PASSWORD` if you never had it; `Generate-Secrets.ps1` would create it with a new random value, which belongs to no repository.
- **Keys of other tools** (for example the old Backrest) are listed and only removed after your confirmation. Check that nothing else still uses the old password before you confirm.
- Nothing is changed when a place in Vault differs from the others, cannot be read by your login, or the Vault password does not open the repository. A repository with two keys is not rotated again until `-Action Remove` ran.
- Passwords go to restic through standard input only (never a command line, never `docker inspect`); the new one is a file in RAM (`/dev/shm`) for one call. The log never shows a password.
- The offsite sync copies the changed key files to pCloud at its next run. The removed key stays there for `RETENTION_DAYS` in `Backups-deleted` (30 days): until then the old password still opens that copy.
- Test afterwards: `docker exec restic-backup sh -c '. /common.sh && select_repository <name> s3 && restic snapshots --latest 1'`, a run of `scripts/docker/backup-now.sh`, and for `netbird` also `sudo /usr/local/bin/netbird_backup.sh` (it reads the new `/root/restic`).
- If a rotation stops half way, both keys are still valid: `-Action Status` shows the state (two keys, `*` on the one the Vault password opens), `-Action Remove` finishes it.
- Afterwards run `Sync-VaultToKeePassXC.ps1 -Direction ToKeePass`, so that the password manager gets the new passwords ([vault.md](vault.md#sync-with-keepassxc)).

## Restore

**Keep in the password manager** (not on the servers, nothing is readable without them):

- restic passwords of `docker`, `databases` (project `restic-backup`), `vault` (CronJob `vault-backup`), `netbird` (`/root/restic`)
- the pCloud `rclone.conf` (token)
- Vault unseal keys and root token (printed once by `vault operator init`)

| Data | Restore with |
|---|---|
| Key files (`rclone.conf`, `secret.key`; secrets are in Vault) | `scripts/docker/restore.sh`, repository `docker` |
| Game server saves (world, config) | `scripts/docker/restore.sh`, repository `docker`, see [Game servers](#game-servers) |
| PostgreSQL, MariaDB | `scripts/docker/restore.sh`, repository `databases` |
| Vault | `scripts/vault/vault_restore.sh` |
| NetBird server | `netbird_restore.sh` |
| Forgejo | CronJob `forgejo-restore`, see [apps.md](apps.md#forgejo) |
| Whole S3 lost | restic directly from pCloud |

`restore.sh` takes `docker`, `databases`, `vault`, `netbird`, `forgejo` (the last three can be browsed this way). Needs the running container `restic-backup`; with the S3 gone use `--from pcloud`.

### Key files

```bash
sudo scripts/docker/restore.sh snapshots docker
sudo scripts/docker/restore.sh files docker <snapshot>
sudo scripts/docker/restore.sh restore docker                       # default latest
sudo scripts/docker/restore.sh restore docker <snapshot> --include /userdata/docker/offsite-sync/rclone/rclone.conf
```

- Restores into a **new** folder `/root/docker/restic-backup/restore/<repository>-<snapshot>-<time>` (never overwrites); files hold secrets in plain text: delete afterwards
- Snapshot path `/userdata/docker` = host `/root/docker`, `/userdata/gitops` = `/root/gitops`
- Copy the file back (`/root/docker/offsite-sync/rclone/rclone.conf`), check owner/mode `600`, deploy the project with `deploy.sh`
- After a total RustFS loss: deploy it, run `setup-rustfs.sh` again (keys are in Vault), then fill it from pCloud ([below](#the-s3-is-lost))

### Game servers

The saves of the LinuxGSM servers are in the repository `docker` under `/userdata/docker/gameserver-backups/<server>/<time>/` (what is copied, when and why: [backup-services.md](backup-services.md#game-servers)). `<time>` is the UTC time of the copy, `20261128T023001Z`. Each copy holds the paths of `backup_paths`, for Valheim `.config/unity3d/IronGate/Valheim` (worlds in `worlds_local/<world>/`: `_main.<n>.db2`, `_main.<n>.fwl2`, `_main.<n>.chunks`, `_main.<n>.ok` and many `*.chunk` files; admin lists) and `config-lgsm` (the LinuxGSM config with `vhserver.cfg`, `secrets-vhserver.cfg` and the defaults).

**Test (quarterly, the server keeps running):** nothing is written to `/srv/gameservers`, so the live world is safe.

```bash
sudo scripts/docker/restore.sh --from pcloud snapshots docker
sudo scripts/docker/restore.sh --from pcloud files docker latest | grep gameserver-backups/vhserver
sudo scripts/docker/restore.sh --from pcloud restore docker latest --include /userdata/docker/gameserver-backups/vhserver
```

- The test passes if the restored folder (`/root/docker/restic-backup/restore/docker-<snapshot>-<time>`, the snapshot path `userdata/docker/gameserver-backups/vhserver/...` below it) holds a copy that is not older than two days and the newest `_main.<n>.db2` and `_main.<n>.fwl2` of the world are there and not empty (the world files are folders of `.chunk` files, so the size of the folder matters more than one file): `find <folder> -path "*worlds_local*" -type f -size +0 -ls`, and `config-lgsm/vhserver/vhserver.cfg` and `secrets-vhserver.cfg` exist
- `--from pcloud` also proves that the offsite sync works. Do not start a second server from the copy on the host: it would use the same ports
- Delete the restore folder afterwards, `config-lgsm` holds the server password in plain text

**Restore (world lost or broken):**

1. Restore the copy you want, as above (with `restore docker <snapshot> --include /userdata/docker/gameserver-backups/vhserver/<time>`, from `s3`, or `--from pcloud` if the S3 is lost) and note the folder
2. Stop the server so that it does not write while you copy: `docker stop vhserver`
3. Keep what is there, in case the copy is the wrong one: `mv /srv/gameservers/vhserver/.config/unity3d/IronGate/Valheim /srv/gameservers/vhserver/.config/unity3d/IronGate/Valheim.before-restore`
4. Copy the saves back and keep owner and group: `cp -a <restore folder>/userdata/docker/gameserver-backups/vhserver/<time>/. /srv/gameservers/vhserver/`
5. Give the group of the server write access again, in case the restore did not bring the ACL back (it is not checked here): `setfacl -R -m g:gs-vhserver:rwX /srv/gameservers/vhserver` and `setfacl -R -d -m g:gs-vhserver:rwX /srv/gameservers/vhserver`
6. Start it and read the log: `docker start vhserver`, `docker logs vhserver`. Join the world and check that it is the state you expect. Then delete the restore folder and `Valheim.before-restore`

A server that was lost with the host (game files gone): deploy it with `deploy.sh` first, the container downloads the game files, then restore the saves into the fresh `/srv/gameservers/<server>` (the Ansible role gameserver_access creates the folder and the group).

### PostgreSQL and MariaDB

Dumps are plain SQL, one file per database, repository `databases`: `postgresql/<database>.sql` and `postgresql/globals.sql` (roles without passwords, tablespaces; only a record, see below), tag `postgresql`; `mariadb/<database>.sql`, tag `mariadb`. Passwords are in Vault, not in the dumps.

```bash
sudo scripts/docker/restore.sh --tag postgresql snapshots databases
sudo scripts/docker/restore.sh --tag postgresql restore databases
sudo scripts/docker/restore.sh --tag postgresql restore databases <snapshot> --include /dump/postgresql/<database>.sql
```

On a new server the databases and logins come from Git, not from the backup:

1. Ansible ([ansible.md](ansible.md)): roles `postgresql` (PostgreSQL 18 with `pg_cron`, `pg_partman`), `postgres_exporter` (its login `prometheus`), `postgresql_apply`, `mariadb`, `mariadb_apply`
2. Databases and logins:
   - PostgreSQL: `sudo scripts/postgresql/apply_declared.sh --dry-run`, then without (or wait for the timer `postgresql-apply`). It creates every database of `databases/postgresql.yaml` with its roles, logins and people. The passwords are new and go to Vault: deploy the Docker apps again (`deploy.sh`) and refresh the Argo CD apps that read them, so they get the new ones
   - MariaDB: the same with `sudo scripts/mariadb/apply_declared.sh` and `databases/mariadb.yaml` (or the timer `mariadb-apply`)
   - Backup logins: `backup_user_create.sh` (both), password into `docker/restic-backup` ([backup-services.md](backup-services.md#setup))
3. Load the dump (restore into a scratch database first; extensions `pg_cron`/`pg_partman` must exist; the shell reads the file because user `postgres` cannot enter `/root`):

```bash
sudo -u postgres psql --set ON_ERROR_STOP=on --single-transaction --dbname <database> < <folder>/dump/postgresql/<database>.sql
mariadb <database> < <folder>/dump/mariadb/<database>.sql
```

- `--single-transaction`: a failing statement leaves the database as it was, not half loaded
- Then run `apply_declared.sh` again (or wait for the timer): a dump from before the [role model](databases.md#role-model-postgresql) (2026-12) brings back objects of `<db>_owner` and its default privileges, the run hands them to `<db>_role_owner`
- `globals.sql` is not restored (the roles come from `databases/postgresql.yaml`, Ansible and `backup_user_create.sh`). It only records which roles existed at the backup: if a dump fails with `role ... does not exist`, look the role up there and declare it
- Without the Docker host: same with `--from pcloud`, or `restic -r rclone:pCloud:/Backups/s3/databases/restic restore latest --tag postgresql --target <folder>` with the `databases` password

### Vault

1. Vault runs (Argo, `kube-vault.yaml`), initialised and unsealed ([vault.md](vault.md#initialize-fresh-vault-only))
2. Host with the `vault` CLI: `VAULT_ADDR`, `VAULT_TOKEN` (root token), and `/etc/vault-backup.cred` with `S3_ENDPOINT=...`, `AWS_ACCESS_KEY_ID=...`, `AWS_SECRET_ACCESS_KEY=...` (identity `vault` or `restic-backup`)
3. Put the Vault repository password into a file, run the script (lists snapshots, asks which):

```bash
sudo RESTIC_PASSWORD_FILE=/root/restic-vault scripts/vault/vault_restore.sh
```

- A snapshot replaces all Vault data. Into a Vault with other unseal keys (freshly initialised after a total loss) add `--force` (Vault skips its hash check); afterwards that Vault opens only with the unseal keys and root token of the backed-up Vault. Rolling back the same Vault needs no `--force`
- Snapshots from before the move: `rclone:pCloud:/Backups/vault_pb` (set `RESTIC_REPOSITORY`)

### NetBird

`netbird_restore.sh` works on the original server and on a new one (Docker + Compose installed, same domain pointing to it, TCP 80/443 and UDP 3478 open). Needs `/etc/netbird-backup.cred` (S3 keys of identity `netbird`) and `/root/restic` (both written by `netbird_backup_setup.sh`).

```bash
sudo netbird_restore.sh
```

- After a failed upgrade: `netbird_rollback.sh` returns to the rollback point from `netbird_upgrade.sh`

### Files deleted or overwritten in the S3

What a nightly sync removed or replaced in pCloud is in `pCloud:/Backups-deleted/<date of that sync>/<bucket>/<path>`, for `RETENTION_DAYS` (30 days).

1. Stop the sync before anything else, or the next night moves the files away again: `sudo systemctl stop gitops-deploy.timer` (it would start the container), then `docker stop offsite-sync`
2. Look what is there: `rclone lsf --dirs-only pCloud:/Backups-deleted`, then `rclone lsf -R pCloud:/Backups-deleted/<date>`
3. Copy it back over the copy in pCloud: `rclone copy pCloud:/Backups-deleted/<date> pCloud:/Backups/s3`. After several damaged nights copy every date since the damage, **newest first**, so that the oldest version wins
4. restic repository: `restic -r rclone:pCloud:/Backups/s3/<repository path> check` (paths below). Packs that `prune` had removed are only extra data
5. Refill the S3 from pCloud ([below](#the-s3-is-lost)), then `docker start offsite-sync` and `sudo systemctl start gitops-deploy.timer`

### The S3 is lost

If a sync ran after the loss, `Backups/s3` is incomplete: first do the steps above.

The offsite sync keeps a copy of each bucket in `pCloud:/Backups/s3/<bucket>/`. Restic repositories can be read from there directly (needs `rclone.conf` + restic password):

```bash
restic -r rclone:pCloud:/Backups/s3/backups/docker snapshots
restic -r rclone:pCloud:/Backups/s3/databases/restic restore latest --tag postgresql --target /restore/databases
restic -r rclone:pCloud:/Backups/s3/vault/raft restore latest --target /restore/vault
restic -r rclone:pCloud:/Backups/s3/netbird/restic restore latest --target /restore/netbird
```

- With `restic-backup` running: `sudo scripts/docker/restore.sh --from pcloud restore docker` (and `--tag postgresql restore databases`); reads the offsite sync's `rclone.conf`, needs no S3
- Refill a new RustFS: `rclone sync pCloud:/Backups/s3 RUSTFS:` (S3 remote `RUSTFS`, root key from Vault `docker/rustfs`)
