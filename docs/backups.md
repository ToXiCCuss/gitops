# Backups

All backups go to RustFS, the S3 in the cluster, first and from there to pCloud. Setup per service: [backup-services.md](backup-services.md).

## Overview

```mermaid
flowchart LR
  subgraph cluster["Cluster nodecw"]
    pg[("PostgreSQL, prod and dev")] -->|"postgresql-backup, every 6 h"| s3[("RustFS")]
    vault[("Vault")] -->|"vault-backup, nightly"| s3
    netbird[("NetBird")] -->|"netbird-backup, nightly"| s3
    forgejo[("Forgejo")] -->|"forgejo-backup, nightly"| s3
    valheim[("Valheim")] -->|"valheim-backup, nightly"| s3
    s3 -->|"check-backup, nightly"| check["restic check"]
    s3 -->|read-only identity| sync["offsite-sync-backup, every 6 h"]
  end
  sync -->|"rclone sync, deleted files go to Backups-deleted"| pcloud(["pCloud"])
```

| CronJob | UTC | Task | Repository, retention |
|---|---|---|---|
| `forgejo/forgejo-backup` | 02:00 | database and data volume of Forgejo, which stands still for 1 to 2 minutes | `forgejo/restic`: 14 daily, 8 weekly, 6 monthly |
| `valheim/valheim-backup` | 02:20 | newest hourly copy of the Valheim world | `valheim/restic`: 14 daily, 8 weekly, 6 monthly |
| `vault/vault-backup` | 02:30 | Raft snapshot of Vault | `vault/raft`: 14 daily, 8 weekly, 12 monthly |
| `netbird-server/netbird-backup` | 02:45 | databases and keys of the NetBird server | `netbird/restic`: 14 daily, 8 weekly, 6 monthly |
| `storage/check-backup` | 03:00 | `restic check` with 10 % of the data | `databases` (prod and dev), `vault`, `forgejo`, `netbird`, `valheim` |
| `postgresql/postgresql-backup` | 04:30, 10:30, 16:30, 22:30 | roles and all databases | `databases/restic`: last 8, 14 daily, 8 weekly, 6 monthly |
| `postgresql-dev/postgresql-backup` | 04:15, 10:15, 16:15, 22:15 | the same of the server for dev | `databases/restic-dev`: last 8, 14 daily, 8 weekly, 6 monthly |
| `storage/offsite-sync-backup` | 05:00, 11:00, 17:00, 23:00 | all buckets to `pCloud:/Backups/nodecw` | deleted files stay 30 days |

- Only the offsite sync writes to pCloud
- At most six hours of the databases are lost, plus the time of the sync when RustFS is lost too
- Alerts to Discord (`alert-rules-backups.yaml`), dashboard "Backups":
  - `BackupFailed`: a run failed and none succeeded since. Resolves with the next successful run
  - `BackupTooOld`, `BackupNeverSucceeded`: no success for 8 h (databases, offsite sync), 26 h (the nightly ones) or 3 h (`rustfs-setup`)
  - `BackupCronJobMissing`: a CronJob is gone or suspended
  - `ForgejoStopped`: Forgejo is stopped for 15 minutes, the start after its backup failed
  - `JobRunsTooLong`: any job that runs for more than 45 minutes, for example because it hangs
- **Not covered:** etcd (the cluster is built from Git), metrics, logs and traces
- Restorable: by hand once per quarter, from **pCloud**

## Test the restore

A backup never restored is not a backup. Once per quarter load the newest dump from **pCloud**, not from RustFS, into a PostgreSQL that is thrown away, and compare the number of rows with the live database. On a node with `rclone.conf`:

```bash
restic --no-lock -r rclone:pCloud:/Backups/nodecw/databases/restic restore latest --tag postgresql --target /tmp/restore-test
```

The dumps hold all data in plain text: delete the folder afterwards.

## Rotate restic passwords

A repository can have several passwords, so the old one stays until everything uses the new one. On a node, here for `databases`; the others are `vault/raft`, `forgejo/restic`, `netbird/restic` and `valheim/restic`:

```bash
secret() { kubectl -n storage get secret check-backup -o jsonpath="{.data.$1}" | base64 -d; }
export AWS_ACCESS_KEY_ID=$(secret AWS_ACCESS_KEY_ID) AWS_SECRET_ACCESS_KEY=$(secret AWS_SECRET_ACCESS_KEY)
export RESTIC_REPOSITORY=s3:http://$(kubectl -n storage get service rustfs -o jsonpath='{.spec.clusterIP}'):9000/databases/restic

restic key add          # asks for the old password, then twice for the new one
```

`databases/restic` and `databases/restic-dev` share one password: for `databases` run `restic key add` for both repositories before step 1, and step 3 as well.

1. Write the new password to Vault, `argocd/restic-backup#RESTIC_PASSWORD_DATABASES` (`_VAULT`, `_FORGEJO`; for Forgejo also `argocd/forgejo#backup.restic_password`), and into the password manager
2. Hard Refresh of the Application `secrets` in Argo CD, then run the backup job (for `databases` the one of both servers) and `check-backup` once by hand. All must succeed
3. Only then remove the old one, with the **new** password: `restic key list`, `restic key remove <ID of the old key>`

The copy in pCloud gets the change with the next sync. The old key stays in `Backups-deleted` for 30 days and opens the files there until then.

## Restore

**Keep in the password manager** (nothing is readable without them):

- restic passwords of `databases`, `vault`, `forgejo`, `netbird`, `valheim` (Vault `argocd/restic-backup`)
- encryption key of the NetBird server (Vault `argocd/netbird-server`)
- the pCloud `rclone.conf`
- Vault unseal keys and root token

**Everything is lost:** in this order, each step needs the ones before.

1. Cluster: [ansible.md](ansible.md) and [kubernetes.md](kubernetes.md)
2. Vault, directly from pCloud: [vault.md](vault.md#restore-into-the-cluster)
3. RustFS, from pCloud: [backup-services.md](backup-services.md#restore-from-pcloud)
4. PostgreSQL, from RustFS: [databases.md](databases.md#restore-into-the-cluster)
5. NetBird fills itself from RustFS at its start: [backup-services.md](backup-services.md#netbird-backup)
6. Valheim waits for its world: [valheim.md](valheim.md#back-to-an-older-state)

Offsite sync, backups and `postgresql-apply` need no pause: they refuse to run (and fail) until RustFS and PostgreSQL are complete.

### PostgreSQL

- All databases or one: [databases.md](databases.md#restore-into-the-cluster)
- **An older state or single rows:** on a node `restic --no-lock snapshots --tag postgresql`, then `restic --no-lock restore <id> --target <folder>`. The files are plain SQL, load them into a scratch database first

### Vault

- **New cluster or lost volume:** [vault.md](vault.md#restore-into-the-cluster)
- **Roll back a running Vault:** read the snapshot with `restic --no-lock dump --tag vault <id> /dump/vault.snap`, copy it into the active pod and run `vault operator raft snapshot restore` there with an admin token. It replaces all data

### Files deleted or overwritten in the S3

What a sync removed or replaced in pCloud is in `pCloud:/Backups-deleted/nodecw/<time of that sync>/<bucket>/<path>`, for 30 days.

1. Stop the sync before anything else, or the next run moves the files away again: `suspend: true` in `kubernetes/storage/kubectl/kube-offsite-sync.yaml` with a commit
2. Look what is there: `rclone lsf -R pCloud:/Backups-deleted/nodecw/<date>`
3. Copy it back over the copy in pCloud: `rclone copy pCloud:/Backups-deleted/nodecw/<date> pCloud:/Backups/nodecw`. After several damaged days copy every date since the damage, **newest first**, so that the oldest version wins
4. A restic repository: `restic -r rclone:pCloud:/Backups/nodecw/<bucket and path> check`. Packs that `prune` had removed are only extra data
5. Refill RustFS from pCloud ([below](#the-s3-is-lost)), then remove `suspend: true`

### The S3 is lost

If a sync ran after the loss, `Backups/nodecw` is incomplete: first do the steps above. Then set `RESTORE_SOURCE` in `kube-rustfs-restore.yaml` to `pCloud:/Backups/nodecw` and follow [backup-services.md](backup-services.md#restore-from-pcloud).

Restic can also read from pCloud directly, without RustFS (needs `rclone.conf` and the password of the repository):

```bash
restic --no-lock -r rclone:pCloud:/Backups/nodecw/databases/restic snapshots
restic --no-lock -r rclone:pCloud:/Backups/nodecw/vault/raft snapshots
```
