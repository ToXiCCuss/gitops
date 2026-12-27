# Backup services

Setup details per service. Overview, schedule and restore: [backups.md](backups.md).

## Database dumps

CronJob `postgresql-backup` in the namespace `postgresql` (`kubernetes/databases/kubectl/kube-postgresql-backup.yaml`), every six hours, runs `scripts/postgresql/backup_databases.sh`. Repository `databases/restic`. Tested by `tests/postgresql/backup-test.sh`.

| Snapshot (tag) | Content |
|---|---|
| `postgresql-roles` | `/roles/roles.sql`: all roles with the hashes of their passwords |
| `postgresql` | `/dump/postgresql/<database>.sql`, one file per database. It asks the server which exist, so a new database is in the next run |

- Retention per tag: the last 8, 14 daily, 8 weekly, 6 monthly. `prune` rewrites a pack when more than 10 % of it is unused
- A database that cannot be dumped fails the job. The others are backed up anyway, and no old snapshot is removed
- It refuses a server without databases or with an unfinished restore (`<name>_restoring`): the restore loads the newest snapshot, which would be an empty or half one
- Password of the repository: Vault `docker/restic-backup#RESTIC_PASSWORD_DATABASES`, S3 keys of the identity `restic-backup`
- Restore: [databases.md](databases.md#restore-into-the-cluster)

```bash
kubectl -n postgresql create job --from=cronjob/postgresql-backup postgresql-backup-now
kubectl -n postgresql logs -f job/postgresql-backup-now        # ends with "backup finished"
```

## Repository check

CronJob `check-backup` in the namespace `storage`, nightly, runs `scripts/storage/check_repositories.sh`: `restic check` of `databases/restic`, `vault/raft` and `forgejo/restic` with 10 % of the data, chosen at random. A damaged repository is named and fails the job, the others are checked anyway. Tested by `tests/storage/offsite-test.sh`.

## Offsite sync

CronJob `offsite-sync-backup` in the namespace `storage`, 30 minutes after each dump, runs `scripts/storage/offsite_sync.sh`: `rclone sync` of all buckets to `pCloud:/Backups/nodecw`, then `rclone check` by size (S3 and pCloud have no hash in common). Tested by `tests/storage/offsite-test.sh`.

- Deleted and overwritten files move to `pCloud:/Backups-deleted/nodecw/<date>` and stay 30 days. The date of the folder counts, not the age of the files. To get them back: [backups.md](backups.md#files-deleted-or-overwritten-in-the-s3)
- It refuses to run when a bucket of `storage/identities.json` or the repository of the databases is missing: an empty S3 would empty the copy it is restored from
- S3 keys of the identity `offsite-sync`, which can only read. Access to pCloud: Vault `docker/offsite-sync#rclone_conf`
- `pCloud:/Backups/before-wipe` is the last state of the old servers (2026-12-27). Nothing writes there

```bash
kubectl -n storage create job --from=cronjob/offsite-sync-backup offsite-sync-now
kubectl -n storage logs -f job/offsite-sync-now                # ends with "sync finished"
```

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

CronJob `vault-backup` in the namespace `vault` (`kubernetes/infra/kubectl/kube-vault-backup.yaml`), nightly: fetches the Raft snapshot from the active member and stores it with restic in `vault/raft`. Retention 14 daily, 8 weekly, 12 monthly. Tested by `tests/vault/restore-test.sh`.

- It logs in with its ServiceAccount (role `vault_snapshot`, `kube-vault-config.yaml`), which can do nothing but read the snapshot
- Password of the repository: Vault `docker/restic-backup#RESTIC_PASSWORD_VAULT`, S3 keys of the identity `vault`
- **A snapshot needs the unseal keys and the root token of the time it was made.** They are only in the password manager
- Run now: `kubectl -n vault create job --from=cronjob/vault-backup vault-backup-now`
- Restore: [vault.md](vault.md#restore-into-the-cluster)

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
