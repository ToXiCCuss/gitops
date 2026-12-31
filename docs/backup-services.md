# Backup services

Setup details per service. Overview, schedule and restore: [backups.md](backups.md).

## Database dumps

CronJob `postgresql-backup` in the namespace `postgresql` (`kubernetes/databases/kubectl/kube-postgresql-backup.yaml`), every six hours, runs `scripts/postgresql/backup_databases.sh`. Repository `databases/restic`. Tested by `tests/postgresql/backup-test.sh`.

The server of dev has the same CronJob in the namespace `postgresql-dev` (`kube-postgresql-dev-backup.yaml`), 15 minutes earlier, with the repository `databases/restic-dev` and the same password: a restore loads the newest snapshot of its repository, so two servers must not share one.

| Snapshot (tag) | Content |
|---|---|
| `postgresql-roles` | `/roles/roles.sql`: all roles with the hashes of their passwords |
| `postgresql` | `/dump/postgresql/<database>.sql`, one file per database. It asks the server which exist, so a new database is in the next run |

- Retention per tag: the last 8, 14 daily, 8 weekly, 6 monthly. `prune` rewrites a pack when more than 10 % of it is unused
- A database that cannot be dumped fails the job. The others are backed up anyway under the tag `postgresql-incomplete`, which a restore does not load by itself, and no old snapshot is removed
- It refuses a server without databases or with an unfinished restore (`<name>_restoring`): the restore loads the newest snapshot, which would be an empty or half one
- Every job removes the locks that a killed job left in the repository (`restic unlock`, only locks older than 30 minutes). Until then a backup can fail once
- `apk add` and `git clone` wait forever for a connection that stands still. Every job ends them after 60 seconds, tries three times and then fails
- Password of the repository: Vault `argocd/restic-backup#RESTIC_PASSWORD_DATABASES`, S3 keys of the identity `restic-backup`
- Restore: [databases.md](databases.md#restore-into-the-cluster)

```bash
kubectl -n postgresql create job --from=cronjob/postgresql-backup postgresql-backup-now
kubectl -n postgresql logs -f job/postgresql-backup-now        # ends with "backup finished"
```

## Repository check

CronJob `check-backup` in the namespace `storage`, nightly, runs `scripts/storage/check_repositories.sh`: `restic check` of `databases/restic`, `databases/restic-dev`, `vault/raft`, `forgejo/restic`, `netbird/restic` and `valheim/restic` with 10 % of the data, chosen at random. A damaged repository is named and fails the job, the others are checked anyway. Tested by `tests/storage/offsite-test.sh`.

## Offsite sync

CronJob `offsite-sync-backup` in the namespace `storage`, 30 minutes after each dump of prod and 45 after the one of dev, runs `scripts/storage/offsite_sync.sh`: `rclone sync` of all buckets to `pCloud:/Backups/nodecw`, then `rclone check` by size (S3 and pCloud have no hash in common). Tested by `tests/storage/offsite-test.sh`.

- Deleted and overwritten files move to `pCloud:/Backups-deleted/nodecw/<time of the run>` and stay 30 days. The date of the folder counts, not the age of the files. To get them back: [backups.md](backups.md#files-deleted-or-overwritten-in-the-s3)
- It refuses to run when a bucket or a restic repository of `storage/identities.json` is missing, when a bucket is empty but its copy is not, and during a restore: otherwise a damaged S3 would empty the copy it is restored from. A bucket that is empty on purpose: delete its folder in pCloud by hand
- S3 keys of the identity `offsite-sync`, which can only read. Access to pCloud: Vault `argocd/offsite-sync#rclone_conf`
- `pCloud:/Backups/before-wipe` is the last state of the old servers (2026-12-27). Nothing writes there

```bash
kubectl -n storage create job --from=cronjob/offsite-sync-backup offsite-sync-now
kubectl -n storage logs -f job/offsite-sync-now                # ends with "sync finished"
```

## RustFS

The S3 of the cluster: all backups and the files of `er-launcher` and `rt-games-launcher`. One replica with a local volume on `nodecw03` (`kubernetes/storage/`), address `http://rustfs.storage.svc.cluster.local:9000`, console `https://s3-admin.pcloud.rjst.de` ([below](#console)). **The only other copy is the one in pCloud.** Tested by `tests/storage/rustfs-test.sh`.

| CronJob (namespace `storage`) | Runs | Purpose |
|---|---|---|
| `rustfs-setup` | hourly | makes RustFS match `storage/identities.json`: buckets, users, policies. Generates missing S3 keys in Vault (`argocd/s3/<name>`), never changes an existing one, and checks the rights of every identity |
| `rustfs-restore` | only by hand | fills empty buckets from pCloud |

```bash
kubectl -n storage create job --from=cronjob/rustfs-setup rustfs-setup-now
kubectl -n storage logs -f job/rustfs-setup-now
```

- **New restic repository:** also under `repositories`, so that the sync and the restore insist on it. Create it once by hand with `restic init`, no job does that: a new repository would hide that the old one is lost
- **New bucket or identity:** `storage/identities.json`. With `vaultCopy` (`path`, `accessKey`, `secretKey`) the keys are merged into the secret of the app; the policy `rustfs-setup` (`kube-vault-config.yaml`) needs the same path
- **Delete:** a bucket under `removedBuckets` is deleted with all objects (irreversible), a name under `removedIdentities` loses its user and policy
- **Access:** NetworkPolicy `kubernetes/storage/kubectl/kube-network-policy.yaml`: only the listed namespaces connect, a new app with a bucket needs its namespace there
- **Public:** `https://s3.cloud.rjst.de` serves the buckets `er-launcher`, `er-launcher-dev`, `rt-games-launcher` and `rt-games-launcher-dev` to the Internet (`kube-public-launcher-files.yaml`), for the presigned links of `er-launcher-service` and `rt-games-launcher-service`. Every request still needs a signature; other paths get a 404 from the gateway. A new public bucket needs its path there
- **Root key:** Vault `argocd/rustfs` (`RUSTFS_ACCESS_KEY` only letters and digits, `RUSTFS_SECRET_KEY`), restart `rustfs-0` after a change.
- **CORS:** `RUSTFS_CORS_ALLOWED_ORIGINS` lists the origins whose pages may call the S3 from a browser. It grants no access, every request still needs a signature

### Metrics

Dashboard **RustFS** (folder Infrastructure): size and objects by bucket, requests, errors, free space. RustFS cannot be scraped, it sends its metrics to Alloy (port 4318), which passes them on to both Prometheus.

- Alloy keeps only the metrics of the dashboard, RustFS has thousands of series. A new one has to be added to `prometheus.relabel "rustfs"` in `monitoring/helm/alloy.yaml` first
- With a metrics endpoint RustFS no longer writes logs to stdout by itself, so `RUSTFS_OBS_LOG_STDOUT_ENABLED` has to stay, otherwise Loki gets nothing
- No alert of its own: `WorkloadIncomplete` (RustFS down), `DiskAlmostFull` and the alerts of the [backups](backups.md) cover it

### Console

`https://s3-admin.pcloud.rjst.de`, only through NetBird (`kubernetes/storage/kubectl/kube-gw-rustfs.yaml`). Login with Keycloak, client `rustfs`; the roles are policies of RustFS: `consoleAdmin` everything, `readwrite` and `readonly` on the buckets. Without a role the login is refused.

- **The login with Keycloak is broken in RustFS 1.1.0** ("OIDC login was not started by this browser"): the server drops its own cookie. [Fixed upstream](https://github.com/rustfs/rustfs/issues/10666), in no release yet. Until the update use the key login with the root key (Vault `argocd/rustfs`)
- RustFS starts without Keycloak and finds it within a minute after it answers
- Buckets, users and policies are declared in `storage/identities.json`. Change nothing of them in the console, and nothing in the backup buckets

### Restore from pCloud

After a new cluster or a lost volume. Needs Vault and the key `rclone_conf` in Vault `argocd/offsite-sync` (the whole `rclone.conf` with the remote `pCloud`). On a node with the file, the root token is asked without echo:

```bash
{ read -rsp 'Root token: ' token; echo >&2; echo "$token"; cat /root/.config/rclone/rclone.conf; } |
  kubectl -n vault exec -i vault-0 -- sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; vault kv patch argocd/offsite-sync rclone_conf=-'
```

Then run `rustfs-setup` once, and:

```bash
kubectl -n storage create job --from=cronjob/rustfs-restore rustfs-restore-now
kubectl -n storage logs -f job/rustfs-restore-now
```

- `RESTORE_SOURCE` in `kube-rustfs-restore.yaml` names the folder in pCloud, one folder per bucket: the copy of the offsite sync
- It refuses when a bucket holds anything or the source lacks a restic repository, before the first file is copied. An aborted run can be started again. The offsite sync waits until all buckets are complete
- pCloud access expired: `rclone config reconnect pCloud:` on a node, through `ssh -L 53682:127.0.0.1:53682 root@<node>` so that the browser of the PC can answer. Then store the file again, in the password manager too

## Vault backup

CronJob `vault-backup` in the namespace `vault` (`kubernetes/infra/kubectl/kube-vault-backup.yaml`), nightly: fetches the Raft snapshot from the active member and stores it with restic in `vault/raft`. Retention 14 daily, 8 weekly, 12 monthly. Tested by `tests/vault/restore-test.sh`.

- It logs in with its ServiceAccount (role `vault_snapshot`, `kube-vault-config.yaml`), which can do nothing but read the snapshot
- Password of the repository: Vault `argocd/restic-backup#RESTIC_PASSWORD_VAULT`, S3 keys of the identity `vault`
- **A snapshot needs the unseal keys and the root token of the time it was made.** They are only in the password manager
- Run now: `kubectl -n vault create job --from=cronjob/vault-backup vault-backup-now`
- Restore: [vault.md](vault.md#restore-into-the-cluster)

## NetBird backup

CronJob `netbird-backup` in the namespace `netbird-server` (`kubernetes/infra/kubectl/kube-netbird-backup.yaml`), nightly: copies the databases of the NetBird server with `VACUUM INTO` while it runs, plus its key files, into `netbird/restic`. Retention 14 daily, 8 weekly, 6 monthly. Tested by `tests/netbird/backup-test.sh`.

- Password of the repository: Vault `argocd/restic-backup#RESTIC_PASSWORD_NETBIRD`, S3 keys of the identity `netbird`
- **A copy is only readable with the encryption key of the server** (Vault `argocd/netbird-server#store_encryption_key`), so that key is in the password manager too
- Run now: `kubectl -n netbird-server create job --from=cronjob/netbird-backup netbird-backup-now`
- Restore: the init container `restore` of the server fills an **empty** volume from the newest snapshot. If RustFS does not answer, or the repository or its snapshots are missing, the pod waits instead of starting empty. Only `RESTORE_SNAPSHOT: none` allows an empty start
- Back to an older snapshot, or to another node: [netbird.md](netbird.md#back-to-a-snapshot)
- The repository is created once by hand (`restic init`), the backup never does it

## Valheim backup

CronJob `valheim-backup` in the namespace `valheim` (`kubernetes/games/kubectl/kube-valheim-backup.yaml`), nightly: stores the newest copy that the server makes of its world every hour (`/config/backups`, kept for 3 days) in `valheim/restic`. Retention 14 daily, 8 weekly, 6 monthly. Tested by `tests/valheim/backup-test.sh`.

- It fails when the newest copy is older than about two hours or holds no complete save, for example because the server does not run
- Password of the repository: Vault `argocd/restic-backup#RESTIC_PASSWORD_VALHEIM`, S3 keys of the identity `valheim`
- Run now: `kubectl -n valheim create job --from=cronjob/valheim-backup valheim-backup-now`
- Restore, by hand: [valheim.md](valheim.md#back-to-an-older-state)
- The repository is created once by hand (`restic init`), the backup never does it
