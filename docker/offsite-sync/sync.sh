#!/bin/sh
# Nightly one-way sync of the local S3 (RustFS) -> pCloud. Deleted or overwritten files are moved to
# $PCLOUD_DELETED/<date> instead of being removed, so damage in the S3 does not reach pCloud for good.
set -u

# The secrets of Vault as NAME='value' lines (compose secret vault_env, written by scripts/docker/deploy.sh). They are loaded
# into this shell only, so they are not part of the container environment (docker inspect, docker exec env)
SECRETS_FILE=/run/secrets/vault_env
[ -r "$SECRETS_FILE" ] || { echo "$SECRETS_FILE is missing, deploy with scripts/docker/deploy.sh offsite-sync" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
. "$SECRETS_FILE"
set +a

export RCLONE_CONFIG_RUSTFS_TYPE=s3
export RCLONE_CONFIG_RUSTFS_PROVIDER=Other
export RCLONE_CONFIG_RUSTFS_ENDPOINT="$S3_ENDPOINT"
export RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
export RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"

# Mount of the textfile collector directory of the node_exporter, see docker-compose.yml
METRICS_DIR=/metrics

# Reports a failed run to the Discord webhook (optional). Successes are not reported.
notify_failure() {
    [ -n "${DISCORD_WEBHOOK_URL:-}" ] && wget -q -O /dev/null --header 'Content-Type: application/json' \
        --post-data "{\"content\":\"offsite-sync failed: $1\"}" "$DISCORD_WEBHOOK_URL" || true
}

# Publishes the time of a successful run for the node_exporter textfile collector (Prometheus alerts when
# it gets too old). The file is written under another name and moved, so it is never read half written.
write_metrics() {
    finished=$(date +%s)
    { printf 'backup_last_success_timestamp_seconds{backup="offsite-sync"} %s\n' "$finished" \
        && printf 'backup_last_duration_seconds{backup="offsite-sync"} %s\n' "$((finished - $1))"; } \
        > "$METRICS_DIR/offsite-sync.prom.tmp" \
        && mv "$METRICS_DIR/offsite-sync.prom.tmp" "$METRICS_DIR/offsite-sync.prom" \
        || echo "Writing the metrics failed" >&2
}

# Removes the date folders of $PCLOUD_DELETED that are older than RETENTION_DAYS. The date in the folder name counts,
# not the age of the files: a file keeps its modification time when it is moved there, so rclone --min-age would
# delete an old file in the same run that moved it. Anything without a date as its name is left alone.
prune_deleted() {
    case $RETENTION_DAYS in
        '' | *[!0-9]*) echo "RETENTION_DAYS must be a number of days, got '$RETENTION_DAYS'" >&2; return 1 ;;
    esac
    cutoff=$(date -d "@$(($(date +%s) - RETENTION_DAYS * 86400))" +%Y%m%d) || return 1
    folders=$(rclone lsf --dirs-only "$PCLOUD_REMOTE:$PCLOUD_DELETED") || return 1
    while IFS= read -r folder; do
        folder=${folder%/}
        case $folder in
            [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
            *) continue ;;
        esac
        [ "$(echo "$folder" | tr -d -)" -lt "$cutoff" ] || continue
        echo "Removing $PCLOUD_DELETED/$folder, older than $RETENTION_DAYS days"
        rclone purge "$PCLOUD_REMOTE:$PCLOUD_DELETED/$folder" || return 1
    done <<EOF
$folders
EOF
}

run_sync() {
    started=$(date +%s)
    day=$(date +%Y-%m-%d)
    rclone sync "RUSTFS:" "$PCLOUD_REMOTE:$PCLOUD_TARGET" \
        --backup-dir "$PCLOUD_REMOTE:$PCLOUD_DELETED/$day" \
        --transfers 4 --checkers 4 --stats-one-line -v || return 1
    # Verify that everything in the S3 arrived in pCloud. S3 and pCloud have no hash in common,
    # so this compares the sizes (restic check on the pCloud repository verifies the content)
    rclone check "RUSTFS:" "$PCLOUD_REMOTE:$PCLOUD_TARGET" --one-way --size-only --checkers 4 || return 1
    # The folder only exists after the first file was overwritten or deleted
    rclone mkdir "$PCLOUD_REMOTE:$PCLOUD_DELETED" || return 1
    prune_deleted || return 1
    write_metrics "$started"
}

# One run right now and exit with its result (for tests): docker exec offsite-sync sh /sync.sh now
if [ "${1:-}" = "now" ]; then
    if run_sync; then
        echo "Sync finished"
        exit 0
    fi
    echo "Sync FAILED" >&2
    notify_failure sync-failed
    exit 1
fi

while true; do
    h=$(date +%H); m=$(date +%M); s=$(date +%S)
    now=$(( ${h#0} * 3600 + ${m#0} * 60 + ${s#0} ))
    target=$(( ${SYNC_HOUR#0} * 3600 + ${SYNC_MINUTE#0} * 60 ))
    wait=$(( (target - now + 86400) % 86400 ))
    echo "Next sync in ${wait}s"
    sleep "$wait"

    if run_sync; then
        echo "Sync finished"
    else
        echo "Sync FAILED" >&2
        notify_failure sync-failed
    fi
    sleep 60
done
