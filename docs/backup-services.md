# Backup services

Setup details per service. Overview, schedule and restore: [backups.md](backups.md).

## restic-backup

One container with one shell script (`docker/restic-backup/backup.sh`, no UI). Once a night (03:00 UTC, after `vault-backup`, before the offsite sync) it does everything on the local S3, so backup, forget, prune and check never fight over the repository lock.

| Repository | Steps | Notes |
|---|---|---|
| `docker` (`backups/docker`) | `backup`, `forget`, `prune`, `check` | key files (below). `forget` keeps 7d/4w/6m over **all** snapshots (`--group-by ''`, so old Backrest snapshots age out). `prune` removes a pack when >10% unused; `check` reads 10%. `forget`/`prune` skipped when the backup failed |
| `databases` (`databases/restic`) | `backup-postgresql`, `forget`, `prune`, `check` | one SQL file per database, see [Database dumps](#database-dumps). `forget` keeps 14d/8w/6m per engine (tag). `forget`/`prune` skipped when no dump was backed up |
| `vault` (`vault/raft`), `netbird` (`netbird/restic`) | `check` | written/pruned by `vault-backup` and `netbird_backup.sh`; must exist, a missing one fails the step |

| Setting | Value |
|---|---|
| Paths | `/userdata/gitops` (checkout `/root/gitops`, no secrets), `/userdata/docker/offsite-sync/rclone/rclone.conf` (`KEY_FILES` in `backup.sh`) |
| Excludes | `/userdata/gitops/.git` (history is on GitHub) |
| Schedule | daily 03:00 UTC (`BACKUP_HOUR`, `BACKUP_MINUTE`) |
| Retention | daily 7, weekly 4, monthly 6 |

- Data directories of running databases are **not** copied (a live copy is inconsistent); databases go as dumps
- Secrets in Vault `docker/restic-backup` (S3 keys added from `docker/s3/restic-backup`); `default.env` lists all variables (run time, `KEEP_*`, `DATABASES_KEEP_*`, DB hosts and logins, `CHECK_READ_DATA_SUBSET`)
- Order on a new host: `setup-backup-host.sh`, secret in Vault (`vault kv put docker/restic-backup ...`), `deploy.sh restic-backup`
- The `docker` and `databases` repositories are initialised by the first run; `vault`/`netbird` already exist
- Checkout (`/root/gitops`) and `/root/docker` are mounted read-only; writable only `/restore`, `/dump`, restic cache
- `rclone.conf` of the offsite sync is mounted read-only, used only to restore from pCloud
- Run now: `docker exec restic-backup sh /backup.sh now` (log must end with `Run finished`). Everything incl. offsite sync: `sudo scripts/docker/backup-now.sh` (`--background` survives a dropped SSH session, follow with `tail -f`); NetBird server separately via `netbird_backup.sh`
- Failed steps are posted to Discord (optional) and the run exits with an error

## Database dumps

`restic-backup` dumps the databases itself: it asks the server which exist, so a new database is in the next run. PostgreSQL 18 runs on the host, the container reaches it as `host.docker.internal`.

| Engine | Dumped | Not dumped |
|---|---|---|
| PostgreSQL | `pg_dumpall --globals-only --no-role-passwords` + `pg_dump` of every database that accepts connections (not templates) | data directory, role passwords (in Vault) |

- Dumps go to scratch folder `/dump` (`/root/docker/restic-backup/dump`, mode 700), are backed up as files, then the folder is emptied
- A failed dump is removed, others are still backed up, the step is reported failed (`restic_step_success{repository="databases"}`, `ResticStepFailed`). No pipe straight into restic: `/bin/sh` has no `pipefail`, a half-dead dump would look fine
- `pg_dump` must be version 18+ (Alpine `postgresql-client`)

### Setup

1. Create the backup login once (`scripts/postgresql/backup_user_create.sh`): `pg_read_all_data` + `CONNECT` on every database (the `ro` role of `user_create.sh` only sees `public` of one database and would miss e.g. schema `audit`). The password goes to Vault (`databases/postgresql/backup`); existing login keeps its password, `reset` sets a new one
2. `CONNECT` is needed because `db_create.sh` revokes it from `PUBLIC`. `db_create.sh` grants it on new databases (databases and logins are only created through GitOps, never by hand)
3. Containers of the Docker network must reach PostgreSQL 5432 and S3 9000 of the host. The Ansible `firewall` role allows `172.16.0.0/12`. Test from a container (`open` is right; timeout = blocked):

```bash
docker run --rm --add-host=host.docker.internal:host-gateway alpine nc -zv -w 5 host.docker.internal 5432
docker run --rm --add-host=host.docker.internal:host-gateway alpine nc -zv -w 5 host.docker.internal 9000
```

4. The host cannot read Vault passwords: copy them into the project secret (`vault kv patch` keeps other keys; new `RESTIC_PASSWORD_DATABASES`: `openssl rand -base64 24`, also into the password manager):

```bash
vault kv patch docker/restic-backup \
  POSTGRES_PASSWORD=$(vault kv get -field=password databases/postgresql/backup) \
  RESTIC_PASSWORD_DATABASES=<new password>
```

5. Identity `restic-backup` must write bucket `databases`: `sudo scripts/docker/setup-rustfs.sh`, then `sudo scripts/docker/setup-backup-host.sh` (folder `dump`) and `sudo scripts/docker/deploy.sh restic-backup` (recreated for the new mount)
6. Run once (`docker exec restic-backup sh /backup.sh now`), then restore a dump into a scratch database ([backups.md](backups.md#postgresql))

Status: PostgreSQL tested (complete run + restore into a scratch database).

## Offsite sync

Nightly `rclone sync` of the S3 to pCloud (05:00 UTC, `SYNC_HOUR`) followed by `rclone check`. Deleted/overwritten files move to `Backups-deleted/<date>`; a date folder is removed `RETENTION_DAYS` after that date (the age of the files does not count). **Only container holding pCloud credentials.** To get files back: [backups.md](backups.md#files-deleted-or-overwritten-in-the-s3).

- `rclone.conf` (pCloud remote) installed to `/root/docker/offsite-sync/rclone/rclone.conf` by `setup-backup-host.sh`
- S3 keys (read-only identity `offsite-sync`) from Vault `docker/s3/offsite-sync`; `DISCORD_WEBHOOK_URL` in Vault `docker/offsite-sync`
- `docker compose up -d` in the offsite-sync folder (or `deploy.sh offsite-sync`)

## RustFS

The S3 of the cluster: all backups and the files of `er-launcher`. One replica with a local volume on `nodecw03` (`kubernetes/storage/`), address `http://rustfs.storage.svc.cluster.local:9000`, console on port 9001. **The only other copy is the one in pCloud.** Tested by `tests/storage/rustfs-test.sh`.

| CronJob (namespace `storage`) | Runs | Purpose |
|---|---|---|
| `rustfs-setup` | hourly | makes RustFS match `storage/identities.json`: buckets, users, policies. Generates missing S3 keys in Vault (`docker/s3/<name>`), never changes an existing one, and checks the rights of every identity |
| `rustfs-restore` | only by hand | fills empty buckets from pCloud |

```bash
kubectl -n storage create job --from=cronjob/rustfs-setup rustfs-setup-now
kubectl -n storage logs -f job/rustfs-setup-now
```

- **New bucket or identity:** `storage/identities.json`. With `vaultCopy` (`path`, `accessKey`, `secretKey`) the keys are merged into the secret of the app; the policy `docker-s3-keys` (`kube-vault-config.yaml`) needs the same path
- **Delete:** a bucket under `removedBuckets` is deleted with all objects (irreversible), a name under `removedIdentities` loses its user and policy
- **Root key:** Vault `docker/rustfs` (`RUSTFS_ACCESS_KEY` only letters and digits, `RUSTFS_SECRET_KEY`), restart `rustfs-0` after a change. The console has no login with Keycloak until Keycloak runs in the cluster
- **CORS:** `RUSTFS_CORS_ALLOWED_ORIGINS` lists the origins whose pages may call the S3 from a browser. It grants no access, every request still needs a signature

### Restore from pCloud

After a new cluster or a lost volume. Needs Vault and the key `rclone_conf` in Vault `docker/offsite-sync` (the whole `rclone.conf` with the remote `pCloud`). On a node with the file, the root token is asked without echo:

```bash
{ read -rsp 'Root token: ' token; echo >&2; echo "$token"; cat /root/.config/rclone/rclone.conf; } |
  kubectl -n vault exec -i vault-0 -- sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; vault kv patch docker/offsite-sync rclone_conf=-'
```

Then run `rustfs-setup` once, and:

```bash
kubectl -n storage create job --from=cronjob/rustfs-restore rustfs-restore-now
kubectl -n storage logs -f job/rustfs-restore-now
```

- `RESTORE_SOURCE` in `kube-rustfs-restore.yaml` names the folder in pCloud, one folder per bucket
- It refuses when a bucket holds anything, before the first file is copied. An aborted run can be started again
- pCloud access expired: `rclone config reconnect pCloud:` on a node, through `ssh -L 53682:127.0.0.1:53682 root@<node>` so that the browser of the PC can answer. Then store the file again, in the password manager too

## Vault backup

CronJob `vault-backup` in namespace `vault` (`kubernetes/infra/kubectl/kube-vault-backup.yaml`), daily 02:30 UTC: fetches the Raft snapshot (`sys/storage/raft/snapshot`) from `http://vault.vault:8200`, writes it with restic to `vault/raft` on the RustFS of `docker01` (`docker01.server.lan:9000`, so the backup still lands outside the cluster) and applies the retention 14d/8w/12m. Snapshots carry the host `vault-backup` and `forget` groups by tag, so older snapshots of the former container (host `docker01`) fall under the same retention. Replaced the Docker container `docker/vault-backup` on 2026-11-20.

- Token: periodic, renewed by every run, valid as long as the backup runs at least once per period (32 days); create as in [backups.md](backups.md#setup-order)
- Vault secret `argocd/vault-backup`: `token`, `restic_password`, `s3_access_key`, `s3_secret_key` (keys of identity `vault`), rendered by AVP into the Secret `vault/vault-backup` (`kubernetes/secrets/vault-backup.yaml`); after a change a Hard Refresh of the Application `secrets`
- Failures: alerts `CronJobBackupFailed`, `CronJobBackupTooOld`, `CronJobBackupNeverReported` (Alertmanager -> Discord)
- Run now: `kubectl -n vault create job vault-backup-now --from=cronjob/vault-backup`
- Restore: `scripts/vault/vault_restore.sh` ([backups.md](backups.md#vault))

## NetBird backup

The NetBird server (`docker01`, `/root/netbird`, `NETBIRD_DIR` in `/etc/netbird-backup.cred`) is backed up by the scripts in `scripts/netbird/`:

| Script | Purpose |
|---|---|
| `netbird_backup.sh` | stops NetBird briefly, copies config, `/var/lib/netbird` (SQLite store, keys), CrowdSec data, certificates, restarts (also on errors), restic to `netbird/restic` on the local S3, retention 8 weekly / 6 monthly. **No schedule**: runs before each upgrade (tag `pre-upgrade`) and by hand, so everything changed since is lost on restore. Failures to Discord. Over NetBird use `sudo netbird_backup.sh --background` (the run drops the SSH session; log `/var/log/netbird-backup.log`) |
| `netbird_restore.sh` | restore ([backups.md](backups.md#netbird)) |
| `netbird_upgrade.sh` | pre-upgrade backup + local rollback point; takes **all** versions (also CrowdSec, Traefik, replaced one at a time with `--no-deps`) from `docker/netbird/docker-compose.yml` in `/root/gitops` (`GITOPS_DIR`); shows the diff and copies the file to `/root/netbird` only after the backup |
| `netbird_rollback.sh` | back to the rollback point |
| `netbird_backup_setup.sh` | installs the scripts to `/usr/local/bin`, writes `/etc/netbird-backup.cred`, removes the old cron job and logrotate file (it made NetBird stop rotating its own logs) |

- A PostgreSQL/MySQL store would need a separate backup

Set up on `docker01` (S3 on `127.0.0.1:9000`, no NetBird involved):

1. Identity and bucket `netbird` come from `identities.json` (`setup-rustfs.sh`); keys: `vault kv get docker/s3/netbird`
2. Discord webhook ([backups.md](backups.md#discord-alerts))
3. Setup (installs restic if missing, asks for S3 keys and restic password, initialises the repository):

```bash
cd scripts/netbird
sudo ./netbird_backup_setup.sh --discord-webhook <webhook url> --run
```

4. Restic password is in `/root/restic`: store it in the password manager
5. Test later with `sudo netbird_backup.sh`. Snapshots from before the move: `rclone:pCloud:/Backups/netbird` (set `RESTIC_REPOSITORY` for `netbird_restore.sh`)
