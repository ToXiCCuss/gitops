# Three-Node Cluster Part 4: Monitoring - Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A failed backup, a lost node or a dead service is reported to Discord, also while one node is off.

**Architecture:** The stack from before the rebuild moves out of `kubernetes/parked/monitoring/`. Prometheus and Alertmanager run twice on different nodes, Grafana, Loki and Tempo once. The backup alerts read the CronJobs (kube-state-metrics) instead of the textfiles of `docker01`.

**Tech Stack:** kube-prometheus-stack 96.9.4 (operator v0.96.0, matches the live CRD chart 34.0.0), Loki chart 22.6.0, Tempo chart 3.2.2, Alloy chart 1.17.0, promtool 3.17.0

**Spec:** `docs/concepts/k3s-three-nodes.md` ("What happens when a node is lost", "Risks")

## Global Constraints

- The operator runs every command that changes something. Every push to `master` needs their yes
- Prometheus: two instances on different nodes, 7 days, `local-path`. Alertmanager: two instances. No Thanos
- Loki and Tempo: one replica each on `nodecw01` (RustFS is on `nodecw03`, the NetBird server on `nodecw02`), 7 days and 48 hours, no backup
- No sign of life to a service outside: the hoster reports when all servers are gone (operator, 2026-12-28)
- `argocd/prometheus` in Vault has `password`, `oidc.client_secret` and `discord_webhook_url` before the push, a missing one stops the rendering of the chart
- Prometheus and Grafana only through NetBird, listeners 8452 and 8445. No gateway for Alertmanager, Loki and Tempo
- What belongs to apps that do not run yet stays in `parked/`: `dashboard-{forgejo,valkey,spring-logs}.yaml` and the alert `ForgejoStopped`
- No measurement of the outgoing connections (operator, 2026-12-28): the jobs end a connection that stands still and try again
- Nothing changes on the hosts: 9100, 2381, 10249, 10257 and 10259 answer from a pod on all three nodes (checked 2026-12-28)

## Review Focus

- Both Prometheus instances send the same alert: Discord gets it once
- One node is off: the alert about it still arrives, and `WorkloadIncomplete` and `TargetDown` do not flood the channel (grouped by `alertname`)
- A backup job fails and the next run succeeds: the alert resolves by itself, not only after a day
- A job that hangs neither fails nor succeeds (seen on 2026-12-27 with `apk add`): it is reported while it hangs
- The additional writes slow down etcd, which shares the disk: compare the fsync times before the push and a day after

### Task 1: Alert rules

**Files:** Move `alert-rules.yaml`, `alert-rules-os-updates.yaml`, `alert-rules-postgresql.yaml` from `kubernetes/parked/monitoring/kubectl/` to `kubernetes/monitoring/kubectl/`. Create `kubernetes/monitoring/kubectl/alert-rules-backups.yaml`, `kubernetes/parked/monitoring/kubectl/alert-rules-forgejo.yaml`. Rename `tests/monitoring/postgresql-alerts-test.sh` to `tests/monitoring/alerts-test.sh`, it checks every `alert-rules*.yaml` and runs every `tests/monitoring/*-alerts.yaml`. Create `tests/monitoring/{backups,cluster}-alerts.yaml`

**Interfaces:** Produces the alert names below, which the dashboards and the docs use.

Removed from `alert-rules.yaml`: the groups `backups`, `gitops-deploy`, `databases-apply` and `postgresql` (all read `docker01`).

| Alert | Fires when | for | Severity |
|---|---|---|---|
| `BackupFailed` | a Job of a watched CronJob failed and the CronJob had no success since that Job was created | 5m | critical |
| `BackupTooOld` | last success older than: `postgresql-backup`, `offsite-sync-backup` 8 h; `vault-backup`, `netbird-backup`, `check-backup` 26 h; `rustfs-setup` 3 h | 15m | critical |
| `BackupNeverSucceeded` | a watched CronJob without any success is older than its limit from the row above | 15m | critical |
| `BackupCronJobMissing` | one of the six CronJobs does not exist or is suspended | 30m | critical |
| `JobRunsTooLong` | a Job of any CronJob is active for more than 45 minutes (the offsite sync took 22) | 0m | warning |
| `NodeNotReady` | the condition `Ready` of a node is not `true` | 3m | critical |
| `EtcdMemberMissing` | fewer than three members of the job `kube-etcd` have a leader | 3m | critical |
| `EtcdLeaderChanged` | the leader changed within 15 minutes | 0m | warning |

- [x] **Step 1:** Write the cases. Each new alert once firing and once quiet, and by name: `failed then succeeded is quiet`, `hanging job fires after 45 minutes and not after 30`, `manual run from the CronJob counts as success`, `restore CronJobs (suspended) are quiet`, `one Prometheus target of etcd missing fires`
- [x] **Step 2:** Run `bash tests/monitoring/alerts-test.sh`. Expected: FAIL, the new alerts do not exist
- [x] **Step 3:** Write the rules. The CronJob of a Job comes from `kube_job_owner{owner_kind="CronJob"}`, so that runs started by hand count too
- [x] **Step 4:** Run the test again. Expected: PASS, also the existing PostgreSQL cases
- [x] **Step 5:** Commit `feat(monitoring): alert on the backups and nodes of the new cluster`

### Task 2: Prometheus, Alertmanager and Grafana

**Files:** Move `helm/prometheus.yaml`, `kubectl/{prometheus,argocd-metrics,postgresql-metrics}.yaml` and the dashboards except the parked ones and those of Task 3. Modify `dashboard-{backups,status,volumes}.yaml`. Create `tests/monitoring/stack-test.sh`. Modify `docs/{kubernetes,backups,databases,keycloak,ansible}.md`, `README.md`

**Interfaces:** Consumes the alert names of Task 1. Produces the Services `prometheus-prometheus.prometheus:9090`, `grafana.prometheus:80` and the datasource uid `prometheus`.

Changes to `helm/prometheus.yaml`:

- `prometheusSpec.replicas: 2`, `alertmanagerSpec.replicas: 2`, both `podAntiAffinity: hard`
- `prometheus.service.sessionAffinity: ClientIP`, so that a panel does not jump between the two instances
- `kubeControllerManager`, `kubeScheduler`, `kubeProxy`, `kubeEtcd`: `endpoints` 10.254.0.11, 10.254.0.12, 10.254.0.13
- Job `node-exporter`: the three addresses with the label `instance` = `nodecw01..03`, no label `cluster`. Job `postgres-exporter` removed
- Alertmanager `group_by: [alertname]`
- Memory limit 4Gi and `retentionSize` 20GB stay per instance

Dashboards: `dashboard-backups.yaml` shows per watched CronJob the last success, the duration and the result (the restic textfile metrics no longer exist). `dashboard-status.yaml` loses the Docker panels, takes its limits from Task 1 and uses `cnpg_collector_up`. `dashboard-volumes.yaml` filters by node instead of `k8sdev01`.

- [x] **Step 1:** Write `tests/monitoring/stack-test.sh` with `tests/postgresql/lib/cluster.sh`: three nodes, the rendered chart, a small HTTP server in place of Discord. Checks: both Prometheus pods are on different nodes, one firing test alert arrives **exactly once**, it still arrives after the node with one Prometheus and one Alertmanager was stopped, every dashboard is loaded in Grafana. A second check needs no cluster: no file in `kubernetes/monitoring/` contains `docker01`, `k8sdev01` or `server.lan`
- [x] **Step 2:** Run it. Expected: FAIL, the files are still in `parked/`
- [x] **Step 3:** Move and change the files
- [x] **Step 4:** Run the test, `helm template`, `kubeconform`, `istioctl analyze`, `yamllint`. Expected: pass
- [x] **Step 5:** Commit `feat(monitoring): run Prometheus and Grafana in the new cluster`
- [x] **Step 6 [operator]:** Check in Vault that `argocd/prometheus` has the three keys, names only
- [ ] **Step 7 [operator]:** Push together with Tasks 1 and 3, then apply `kubernetes/kube-app-monitoring.yaml` once in the context `nodecw` (no other Application creates it; the same goes for `kube-app-cicd`, `kube-app-management` and `kube-app-spring` later). Expected: all Applications `Healthy`, every target up at `https://prometheus.pcloud.rjst.de/targets`, login at `https://grafana.pcloud.rjst.de` through Keycloak works
- [ ] **Step 8 [operator]:** Start a Job that fails: `kubectl --context nodecw -n storage create job --from=cronjob/check-backup alert-test --dry-run=client -o json`, with the command replaced by `false`, then apply it. Expected: `BackupFailed` arrives in Discord once, and resolves after the next successful run of `check-backup`. Delete the Job afterwards

### Task 3: Logs and traces

**Files:** Move `helm/{loki,tempo,alloy}.yaml`, `kubectl/loki.yaml`, `dashboard-{logs,traces,tracing,traffic}.yaml`, `dashboard-istio-*.yaml` and `kubernetes/parked/infra/kubectl/kube-istio-telemetry.yaml` to `kubernetes/infra/kubectl/`. Modify `docs/kubernetes.md`

**Interfaces:** Consumes the Service of Prometheus. Produces the datasources `loki` and `tempo`.

- Loki and Tempo: `nodeSelector` `kubernetes.io/hostname: nodecw01`
- Tempo writes its metrics to both Prometheus instances by their pod names (`prometheus-prometheus-0` and `-1` of the Service `prometheus-operated`). The Service `prometheus-prometheus` would give them to one only
- Alloy: the download of the GeoIP files keeps its limit of 60 s per file. If all attempts fail, the pod starts again

- [x] **Step 1:** Extend `stack-test.sh`: a log line written by a pod is found in Loki, a span sent to Tempo gives the same `traces_spanmetrics_calls_total` in both Prometheus instances. Run it. Expected: FAIL
- [x] **Step 2:** Move and change the files, run the test and the static checks. Expected: pass
- [x] **Step 3:** Commit `feat(monitoring): collect logs and traces in the new cluster`
- [x] **Step 4:** Before the push read `etcd_disk_wal_fsync_duration_seconds` from port 2381 of every node, there is no Prometheus yet that holds it
- [x] **Step 5 [operator]:** Push Tasks 1 to 3 together (decided by the operator on 2026-12-28, no day in between). Expected: the dashboard "Public traffic" shows requests, and a day later the fsync p99 is not clearly higher and no `EtcdLeaderChanged` came. Otherwise Tempo goes back to `parked/` first. Decided on 2026-12-29 (operator): the fsync p99 is higher, Tempo stays anyway. It writes far less than Prometheus, Forgejo and the apps came in the same time, and no leader changed in the night after the failure test
