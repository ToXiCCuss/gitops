# Backups

All backups go to RustFS, the S3 in the cluster, first and from there to pCloud. Setup per service: [backup-services.md](backup-services.md).

## Overview

```mermaid
flowchart LR
  subgraph cluster["Cluster nodecw"]
    pg[("PostgreSQL")] -->|"postgresql-backup, every 6 h"| s3[("RustFS")]
    vault[("Vault")] -->|"vault-backup, nightly"| s3
    s3 -->|"check-backup, nightly"| check["restic check"]
    s3 -->|read-only identity| sync["offsite-sync-backup, every 6 h"]
  end
  sync -->|"rclone sync, deleted files go to Backups-deleted"| pcloud(["pCloud"])
```

| CronJob | UTC | Task | Repository, retention |
|---|---|---|---|
| `vault/vault-backup` | 02:30 | Raft snapshot of Vault | `vault/raft`: 14 daily, 8 weekly, 12 monthly |
| `storage/check-backup` | 03:00 | `restic check` with 10 % of the data | `databases`, `vault`, `forgejo` |
| `postgresql/postgresql-backup` | 04:30, 10:30, 16:30, 22:30 | roles and all databases | `databases/restic`: last 8, 14 daily, 8 weekly, 6 monthly |
| `storage/offsite-sync-backup` | 05:00, 11:00, 17:00, 23:00 | all buckets to `pCloud:/Backups/nodecw` | deleted files stay 30 days |

- Only the offsite sync writes to pCloud
- At most six hours of the databases are lost, plus the time of the sync when RustFS is lost too
- **Nobody is told about a failed job until the monitoring runs in the cluster.** Look once a day: `kubectl get jobs -A | grep backup`
- **Not covered:** etcd (the cluster is built from Git), metrics, logs and traces. Forgejo and NetBird follow with their services
- Restorable: by hand once per quarter, from **pCloud**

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
| `restic_step_success{repository,step}`, `restic_step_last_success_timestamp_seconds`, `restic_step_duration_seconds` | `restic-backup`, per step (`backup`, `forget`, `prune`, `check` of `docker`; `backup-postgresql`, `forget`, `prune`, `check` of `databases`; `check` of `vault`, `netbird`) in `restic-backup-<repository>-<step>.prom` | `ResticStepFailed` |
| `restic_repository_size_bytes`, `restic_repository_snapshots`, `restic_repository_newest_snapshot_timestamp_seconds` (UTC) | last step `stats`, `restic-backup-<repository>-repository.prom` | none; Backups dashboard tables/graph |

- `restic-backup` deletes `restic-backup-<repository>-<step>.prom` of a repository it no longer knows (`REPOSITORIES` in `backup.sh`) at the start of every run: the node_exporter would serve such a file with its last values for ever. A new repository goes into `REPOSITORIES`/`CHECK_ONLY_REPOSITORIES`, a retired one needs no manual cleanup
- Alerts go through Alertmanager to Discord (webhook in Vault `argocd/data/prometheus#discord_webhook_url`)
- `netbird_backup.sh` writes no metric (only its own Discord message; NetBird is backed up by hand with each update)
- Run log of `restic-backup`: `docker logs restic-backup`
- Check after first deploy: `curl -s localhost:9100/metrics | grep backup_last` on `docker01`

## Test the restore

A backup never restored is not a backup. Once per quarter load the newest dump from **pCloud**, not from RustFS, into a PostgreSQL that is thrown away, and compare the number of rows with the live database. On a node with `rclone.conf`:

```bash
restic --no-lock -r rclone:pCloud:/Backups/nodecw/databases/restic restore latest --tag postgresql --target /tmp/restore-test
```

The dumps hold all data in plain text: delete the folder afterwards.

## Rotate restic passwords

`scripts/vault/Rotate-ResticPasswords.ps1` (PowerShell 5.1 or 7, Vault CLI and SSH to the Docker host on your PC) changes the password of a restic repository without a moment in which the repository cannot be opened. A repository can have several keys, so the old one stays until everything uses the new one:

1. **Add**: a new key is added with the old password and tested (the repository opens with it, the old key is still there).
2. **Vault**: the new password is written to every place that holds it and read back. If that fails, the new key is removed again and the Vault values that were changed are restored.
3. **Consumers** get the new password (see the table).
4. **Remove**: the old key is removed, using the new password. The tool first checks that the container `restic-backup` really opens the repository with the new key.

Before the first run: `ssh root@docker01 true` must work without a question (the tool calls ssh with `BatchMode`), so accept the host key once and have your key in the `ssh-agent`.

```powershell
$env:VAULT_ADDR = 'https://vault.pcloud.rjst.de'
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

**Keep in the password manager** (nothing is readable without them):

- restic passwords of `databases`, `vault`, `forgejo` (Vault `docker/restic-backup`)
- the pCloud `rclone.conf`
- Vault unseal keys and root token

**Everything is lost:** in this order, each step needs the ones before.

1. Cluster: [ansible.md](ansible.md) and [kubernetes.md](kubernetes.md)
2. Vault, directly from pCloud: [vault.md](vault.md#restore-into-the-cluster)
3. RustFS, from pCloud: [backup-services.md](backup-services.md#restore-from-pcloud)
4. PostgreSQL, from RustFS: [databases.md](databases.md#restore-into-the-cluster)

### PostgreSQL

- All databases or one: [databases.md](databases.md#restore-into-the-cluster)
- **An older state or single rows:** on a node `restic --no-lock snapshots --tag postgresql`, then `restic --no-lock restore <id> --target <folder>`. The files are plain SQL, load them into a scratch database first

### Vault

- **New cluster or lost volume:** [vault.md](vault.md#restore-into-the-cluster)
- **Roll back a running Vault:** read the snapshot with `restic --no-lock dump --tag vault <id> /dump/vault.snap`, copy it into the active pod and run `vault operator raft snapshot restore` there with an admin token. It replaces all data

### NetBird

`netbird_restore.sh` works on the original server and on a new one (Docker + Compose installed, same domain pointing to it, TCP 80/443 and UDP 3478 open). Needs `/etc/netbird-backup.cred` (S3 keys of identity `netbird`) and `/root/restic` (both written by `netbird_backup_setup.sh`).

```bash
sudo netbird_restore.sh
```

- After a failed upgrade: `netbird_rollback.sh` returns to the rollback point from `netbird_upgrade.sh`

### Files deleted or overwritten in the S3

What a sync removed or replaced in pCloud is in `pCloud:/Backups-deleted/nodecw/<date of that sync>/<bucket>/<path>`, for 30 days.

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
