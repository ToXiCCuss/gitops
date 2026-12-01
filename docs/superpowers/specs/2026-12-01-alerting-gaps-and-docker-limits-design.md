# Alerting gaps and Docker memory limits (design)

## Intent
Failures that stay silent today should reach Discord through the existing Alertmanager route: crash-looping
and OOM-killed pods, pods or workloads that stay unready, a sealed Vault and expiring certificates. On docker01
a single leaking container should not take the host down, and hitting its limit should be visible.

## Goals
- A handful of own rules in the style of `kubernetes/monitoring/kubectl/alert-rules.yaml`, each with a clear
  `summary`, `severity: critical|warning` like the existing ones.
- Memory limits (`deploy.resources.limits.memory`) for the long-running Compose services on docker01, with an alert near the limit and on OOM.
- Remove the unused Alertmanager receiver `"null"`.

## Non-goals
- No dead man's switch / Watchdog (decided: not critical yet; a failure of Prometheus or Alertmanager itself
  stays unnoticed on purpose).
- No chart `defaultRules` (stays `create: false`).
- No change to the Vault server config (no `telemetry` block, no restart of Vault).
- No Argo CD AppProjects (separate topic).
- No Compose healthchecks: plain Docker does not restart an unhealthy container and nothing scrapes the health
  state, so they would add nothing here (my call).

## Anti-goals
- Alerts that fire routinely on k3s (control plane, single-node replicas) or on finished Job pods.

## Approaches
- **A, own rules (picked):** 6-8 rules written here. Every alert is known; new failure modes are added by hand.
- B, chart `defaultRules` per group with `disabled:` overrides: maintained upstream, but 15+ alerts per group and
  Renovate chart bumps can add unknown ones. Rejected for noise and loss of control.

## Design
New `PrometheusRule` documents in `alert-rules.yaml` (namespace `prometheus`, sync wave "4" like the others):

| Alert | Source | Condition (sketch) | Severity |
|---|---|---|---|
| `PodCrashLooping` | kube-state-metrics | `kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"} == 1` for 10m | critical |
| `ContainerOOMKilled` | kube-state-metrics | restart in the last 10m and `last_terminated_reason{reason="OOMKilled"}` | warning |
| `PodNotReady` | kube-state-metrics | pod in phase Pending/Unknown/Failed or not Ready for 15m, Job pods excluded, `vault` namespace excluded | warning |
| `VaultNotReady` | kube-state-metrics | Vault pod not Ready for 5m; summary says "sealed or not running" (the readiness probe fails while sealed) | critical |
| `WorkloadIncomplete` | kube-state-metrics | Deployment available < desired, StatefulSet ready < replicas, for 15m | warning |
| `CertificateExpiresSoon` | cert-manager | `certmanager_certificate_expiration_timestamp_seconds - time() < 14d` | warning |
| `CertificateNotReady` | cert-manager | `certmanager_certificate_ready_status{condition="False"} == 1` for 1h | warning |
| `DockerContainerNearMemoryLimit` | cadvisor-docker | working set / `container_spec_memory_limit_bytes` > 0.9 for 15m (limit > 0) | warning |
| `DockerContainerOOM` | cadvisor-docker | `increase(container_oom_events_total[10m]) > 0` | warning |

Supporting changes:
- `kubernetes/infra/helm/cert-manager.yaml`: `prometheus.servicemonitor.enabled: true` (chart value only, the
  ServiceMonitor must match the selector of the Prometheus in `prometheus.yaml`, like Valkey's does).
- `kubernetes/monitoring/kubectl/dashboard-certificates.yaml`: own Grafana dashboard "Certificates" (folder
  Infrastructure, style of `dashboard-backups.yaml`): stats (total, expiring < 14 days, not ready), a table per
  certificate (days left with red < 14 / yellow < 30, ready, next renewal) and days left over time. Covers only
  certificates of cert-manager in the cluster, not the Traefik certificates of NetBird on docker01.
- `kubernetes/monitoring/helm/prometheus.yaml`: drop the receiver `"null"` and its comment.
- `docker/*/docker-compose.yml`: a memory limit (`deploy.resources.limits.memory`, the style `docker/cadvisor` already uses) on the long-running services (keycloak, vhserver, pokelit-bot,
  rustfs, arcane, netbird services, offsite-sync/restic if long-running). Values: 7-day peak working set from the
  `cadvisor-docker` job × ~1.5, rounded up; pokelit-bot (Chromium) and vhserver get extra headroom. Reading the
  peaks needs one read-only Prometheus query, which needs approval first; otherwise the user supplies the values.
  `restart: unless-stopped` brings an OOM-killed container back.
- Docs: short alert list in the matching section of `docs/` (where the other alerts are described).

## Constraints
- Merge to `master` is live (Argo CD; gitops-deploy timer on docker01 recreates containers with the new limits).
- Check before done: `yamllint`, `kubeconform -strict -ignore-missing-schemas`; PromQL is only verifiable after
  the sync (to be checked in Prometheus → Alerts, and that the cert-manager target is up).

## Left to the builder
- Exact PromQL, label joins and `for:` fine-tuning within the sketch above.
- Which file/section of `docs/` gets the alert list.
