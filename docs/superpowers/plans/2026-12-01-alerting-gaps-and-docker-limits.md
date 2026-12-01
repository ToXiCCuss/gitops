# Alerting gaps and Docker memory limits Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Own Prometheus alerts for crash loops, OOM kills, unready pods/workloads, sealed Vault, certificates and Docker containers near their memory limit, plus memory limits on docker01.

**Architecture:** New `PrometheusRule` documents appended to `kubernetes/monitoring/kubectl/alert-rules.yaml` (routed by the existing Alertmanager → Discord). cert-manager gets its chart ServiceMonitor. Compose services get `deploy.resources.limits.memory` like `docker/cadvisor`. Rules are unit-tested locally with `promtool test rules` (throwaway harness in the scratchpad, not committed).

**Tech Stack:** kube-prometheus-stack (PrometheusRule CRD), kube-state-metrics, cert-manager metrics, cAdvisor, Docker Compose, promtool via `docker run prom/prometheus:v3.5.0`.

**Spec:** `docs/superpowers/specs/2026-12-01-alerting-gaps-and-docker-limits-design.md`

## Global Constraints

- Every new PrometheusRule: `namespace: prometheus`, annotation `argocd.argoproj.io/sync-wave: "4"`, `severity: critical|warning`, an English `summary` annotation, a short `#` comment above non-obvious rules (style of the existing file).
- No Watchdog, no chart `defaultRules` (stays `create: false`), no Vault server config change, no AppProjects, no Compose healthchecks.
- A merge to `master` is live. Never push, merge or touch the cluster without the user's request; reading Prometheus needs the user's approval first.
- Done means: `yamllint` and `kubeconform -strict -ignore-missing-schemas` pass on changed files, all promtool tests pass; PromQL against real data is "to be checked after the sync".

## Review Focus

1. Finished Job/CronJob pods (Ready=false forever) must not raise `PodNotReady` → test in Task 1.
2. The Vault pod must raise only `VaultNotReady`, not also `PodNotReady`; the injector pod in `vault` must not raise `VaultNotReady` → tests in Task 1.
3. Docker containers without a limit (`container_spec_memory_limit_bytes == 0`) must not divide by zero into an alert → test in Task 3.
4. An OOMKilled reason that is old (no restart in the last 10m) must not re-alert forever → test in Task 1.
5. Certificates with plenty of time left must stay silent → test in Task 2.

---

### Task 0: promtool harness (scratchpad, not committed)

**Files:**
- Create: `<scratchpad>/promtool/extract_rules.py`, `<scratchpad>/promtool/run.sh`

**Interfaces:**
- Produces: `run.sh <test-file>` → extracts all `spec.groups` of every PrometheusRule document in `kubernetes/monitoring/kubectl/alert-rules.yaml` into `<scratchpad>/promtool/rules.yml`, then runs `docker run --rm -v <scratchpad>/promtool:/w --entrypoint promtool prom/prometheus:v3.5.0 test rules /w/<test-file>`. Test files reference `rule_files: [rules.yml]`.

- [ ] **Step 1:** `extract_rules.py <in> <out>`: load all YAML documents (run with `uv run --with pyyaml python -I`), keep `kind == PrometheusRule`, write `{"groups": [...]}`.
- [ ] **Step 2:** Verify: `run.sh` with an empty test file (`rule_files: [rules.yml]`, `tests: []`) → `SUCCESS`, and `promtool check rules /w/rules.yml` → all existing 24 rules found.

### Task 1: Kubernetes pod and workload rules

**Files:**
- Modify: `kubernetes/monitoring/kubectl/alert-rules.yaml` (append one PrometheusRule `kubernetes-workloads`, group `kubernetes-workloads`)
- Test: `<scratchpad>/promtool/test-workloads.yml`

**Interfaces:**
- Consumes: Task 0 `run.sh`.

- [ ] **Step 1: Write failing tests** (`interval: 1m`, `alert_rule_test` per case):
  - `kube_pod_container_status_waiting_reason{namespace="a",pod="p",container="c",reason="CrashLoopBackOff"}` = 1 for 20m → `PodCrashLooping` firing at 20m, severity `critical`.
  - `kube_pod_container_status_last_terminated_reason{reason="OOMKilled",namespace="a",pod="p",container="c"}` = 1 and `kube_pod_container_status_restarts_total` 0→1 at 5m → `ContainerOOMKilled` firing at 6m; same reason series with restarts flat for 30m → no alert at 30m (Review Focus 4).
  - `kube_pod_status_ready{namespace="a",pod="p",condition="false"}` = 1 for 20m → `PodNotReady` at 20m; same plus `kube_pod_owner{namespace="a",pod="p",owner_kind="Job"}` = 1 → no alert (Review Focus 1).
  - `kube_pod_status_ready{namespace="vault",pod="vault-0",condition="false"}` = 1 for 10m → `VaultNotReady` (critical) at 10m and no `PodNotReady` at 20m; `pod="vault-agent-injector-abc"` → no `VaultNotReady` (Review Focus 2).
  - `kube_deployment_status_replicas_available{namespace="a",deployment="d"}` 0 and `kube_deployment_spec_replicas` 1 for 20m → `WorkloadIncomplete` at 20m; same for `kube_statefulset_status_replicas_ready` / `kube_statefulset_replicas` with label `statefulset`.
- [ ] **Step 2:** `run.sh test-workloads.yml` → FAIL (alerts not defined).
- [ ] **Step 3: Implement the rules:**

| Alert | expr | for | severity |
|---|---|---|---|
| `PodCrashLooping` | `max_over_time(kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff"}[5m]) >= 1` | 10m | critical |
| `ContainerOOMKilled` | `(kube_pod_container_status_last_terminated_reason{reason="OOMKilled"} == 1) and on(namespace, pod, container) increase(kube_pod_container_status_restarts_total[10m]) > 0` | 0m | warning |
| `PodNotReady` | `(kube_pod_status_ready{condition="false", namespace!="vault"} == 1) unless on(namespace, pod) kube_pod_owner{owner_kind="Job"}` | 15m | warning |
| `VaultNotReady` | `kube_pod_status_ready{condition="false", namespace="vault", pod=~"vault-[0-9]+"} == 1` | 5m | critical, summary "Vault pod {{ $labels.pod }} is not ready: sealed or not running" |
| `WorkloadIncomplete` | `kube_deployment_status_replicas_available < kube_deployment_spec_replicas` | 15m | warning |
| `WorkloadIncomplete` | `kube_statefulset_status_replicas_ready < kube_statefulset_replicas` | 15m | warning |

  Comment above `VaultNotReady`: the readiness probe of the Vault chart fails while Vault is sealed, so this catches a sealed Vault without Vault telemetry.
- [ ] **Step 4:** `run.sh test-workloads.yml` → SUCCESS.
- [ ] **Step 5:** `kubeconform -strict -ignore-missing-schemas kubernetes/monitoring/kubectl/alert-rules.yaml` → 0 invalid; commit `feat(monitoring): alert on crash loops, OOM kills, unready pods and a sealed Vault`.

### Task 2: cert-manager metrics and certificate rules

**Files:**
- Modify: `kubernetes/infra/helm/cert-manager.yaml` (HELM_VALUES: `prometheus.servicemonitor.enabled: true`)
- Modify: `kubernetes/monitoring/kubectl/alert-rules.yaml` (PrometheusRule `cert-manager`, group `cert-manager`)
- Create: `kubernetes/monitoring/kubectl/dashboard-certificates.yaml`
- Test: `<scratchpad>/promtool/test-certs.yml`

- [ ] **Step 1: Failing tests:** `certmanager_certificate_expiration_timestamp_seconds{namespace="n",name="c"}` = `864000` (10 days) → `CertificateExpiresSoon` at 1h; value `8640000` (100 days) → no alert (Review Focus 5). `certmanager_certificate_ready_status{namespace="n",name="c",condition="False"}` = 1 for 2h → `CertificateNotReady` at 1h.
- [ ] **Step 2:** run → FAIL.
- [ ] **Step 3: Implement:** `CertificateExpiresSoon`: `certmanager_certificate_expiration_timestamp_seconds - time() < 14 * 86400`, for 1h, warning, summary names `{{ $labels.namespace }}/{{ $labels.name }}` and "expires in less than 14 days (renewal failing?)". `CertificateNotReady`: `certmanager_certificate_ready_status{condition="False"} == 1`, for 1h, warning. ServiceMonitor: no selector labels needed (`serviceMonitorSelectorNilUsesHelmValues: false` in `prometheus.yaml`).
- [ ] **Step 4:** run → SUCCESS; kubeconform on `alert-rules.yaml`.
- [ ] **Step 5: Dashboard** `kubernetes/monitoring/kubectl/dashboard-certificates.yaml`: ConfigMap `grafana-dashboard-certificates`, namespace `prometheus`, label `grafana_dashboard: "1"`, annotations sync wave "4" and `grafana_folder: "Infrastructure"`, key `certificates.json`, `uid: certificates`, title `Certificates`, timezone `Europe/Berlin`, header comment like `dashboard-backups.yaml` (naming the alert group `cert-manager`). Panels:
  - Stats: number of certificates `count(certmanager_certificate_expiration_timestamp_seconds)`; expiring in < 14 days `count((certmanager_certificate_expiration_timestamp_seconds - time()) < 14*86400) or vector(0)` (red if > 0); not ready `count(certmanager_certificate_ready_status{condition="False"} == 1) or vector(0)` (red if > 0).
  - Table, one row per certificate (namespace, name): days left `(certmanager_certificate_expiration_timestamp_seconds - time()) / 86400` (thresholds: red < 14, yellow < 30, green), ready (`certmanager_certificate_ready_status{condition="True"}` mapped 1 → Ready, 0 → Not ready), next renewal `certmanager_certificate_renewal_timestamp_seconds * 1000` as date; sorted by days left ascending.
  - Time series: days left per certificate over the range (shows renewals as jumps).
- [ ] **Step 6:** `python -I -c "import json,sys,yaml..."` (via `uv run --with pyyaml`) parses the `certificates.json` value as JSON → no error; kubeconform on the dashboard file → valid. Commit `feat(monitoring): alert on and show expiring and unready certificates`.

### Task 3: Docker memory rules

**Files:**
- Modify: `kubernetes/monitoring/kubectl/alert-rules.yaml` (PrometheusRule `docker-containers`, group `docker-containers`)
- Test: `<scratchpad>/promtool/test-docker.yml`

- [ ] **Step 1: Failing tests** (labels `job="cadvisor-docker", name="keycloak"`): working set 950 and limit 1000 for 20m → `DockerContainerNearMemoryLimit` at 20m; working set 950 and limit 0 → no alert (Review Focus 3); `container_oom_events_total` 0→1 → `DockerContainerOOM` firing.
- [ ] **Step 2:** run → FAIL.
- [ ] **Step 3: Implement:** `DockerContainerNearMemoryLimit`: `container_memory_working_set_bytes{job="cadvisor-docker", name!=""} / (container_spec_memory_limit_bytes{job="cadvisor-docker", name!=""} > 0) > 0.9`, for 15m, warning. `DockerContainerOOM`: `increase(container_oom_events_total{job="cadvisor-docker", name!=""}[10m]) > 0`, for 0m, warning. Comment: cAdvisor's `--disable_metrics` in `docker/cadvisor/docker-compose.yml` does not list `oom_event`, so the counter is exported (to be checked after the sync).
- [ ] **Step 4:** run → SUCCESS; kubeconform; commit `feat(monitoring): alert on Docker containers near their memory limit`.

### Task 4: Memory limits on docker01

**Files:**
- Modify: `docker/{keycloak,vhserver,pokelit-bot,rustfs,arcane,offsite-sync,restic-backup}/docker-compose.yml`
- Modify: `docker/netbird/docker-compose.yml` (separate commit, see Step 4)

- [ ] **Step 1: Get the values.** Ask the user for approval of one read-only query against Prometheus (via the NetBird API proxy, context checked with `kubectl config current-context`): `max_over_time(container_memory_working_set_bytes{job="cadvisor-docker", name!=""}[7d])` per `name`. Without approval, ask the user for the values. Limit = peak × 1.5 rounded up to the next 64M; pokelit-bot and vhserver peak × 2.
- [ ] **Step 2:** Add per service, in the style of `docker/cadvisor`: `deploy: resources: limits: memory: <value>` with a one-line comment `# 7-day peak <x> (2026-12), see the alert DockerContainerNearMemoryLimit`.
- [ ] **Step 3:** `docker compose -f <file> config --quiet` for every changed file → exit 0 (pokelit-bot: needs `/opt/pokelit-bot`; skip with a note if the build context is missing locally).
- [ ] **Step 4:** Commit the non-NetBird projects; then NetBird (traefik, dashboard, netbird-server, proxy, crowdsec) in its own commit, because its recreation briefly drops the VPN. Note this in the PR impact.

### Task 5: Cleanup, docs, final checks

**Files:**
- Modify: `kubernetes/monitoring/helm/prometheus.yaml` (remove receiver `"null"` and its comment, lines 50-51)
- Modify: `docs/kubernetes.md` (after the Argo CD alert paragraph, section "Bootstrap Argo CD" area: one paragraph listing the new Kubernetes, Vault and certificate alerts)
- Modify: `docs/docker.md` (section "Automatic deploy" alert row or a new short "Memory limits" section: limits, how they were derived, the two Docker alerts)

- [ ] **Step 1:** Remove the receiver; verify no route references `"null"` (`grep -n '"null"' kubernetes/monitoring/helm/prometheus.yaml` → nothing).
- [ ] **Step 2:** Write the doc paragraphs.
- [ ] **Step 3:** `uvx yamllint -d relaxed <all changed files>` → no errors; `kubeconform -strict -ignore-missing-schemas kubernetes/monitoring/kubectl/*.yaml` → 0 invalid; all three promtool test files → SUCCESS.
- [ ] **Step 4:** Commit; draft the PR description (not opened without a request): affected domains `monitoring`, `infra` (cert-manager), Docker host; impact: new alerts may fire right after the sync for existing problems, Docker containers are recreated with limits by the gitops-deploy timer (short restart each, NetBird drops the VPN briefly); rollback `git revert`. "To be checked after the sync": cert-manager target up in Prometheus, `container_oom_events_total` present, no alert storm.
