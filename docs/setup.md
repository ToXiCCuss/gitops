# Aktuelles Setup

Stand: 2026-12-04, ermittelt aus dem Repo (`master`, Commit `12c4662`). **Kein Abgleich mit dem Cluster oder den Hosts**: Was hier steht, ist der in Git deklarierte Soll-Zustand. Abweichungen im Live-System (Drift, manuelle Schritte, nicht gemergte PRs) sind nach einem Blick in Argo CD bzw. auf die Hosts zu prüfen.

## Überblick

| Host | CPU | RAM | Speicher | Rolle | Erreichbar über |
|---|---|---|---|---|---|
| `k8sdev01` | 16 Kerne | 64 GB | 300 GB | k3s-Single-Node (`v1.37.2+k3s1`, Node-IP `10.254.0.1` auf `dummy0`), alles via Argo CD | NetBird (`https://<app>.k8sdev.rjst.de`); öffentlich nur über das Public-Istio-Gateway |
| `docker01` | 8 Kerne | 32 GB | 200 GB | Docker-Compose-Projekte, PostgreSQL 18, MariaDB, systemd-Timer | NetBird (SSH als `root`, Repo unter `/root/gitops`) |

Die Hardware-Angaben stammen vom Betreiber und sind nicht aus dem Repo ermittelt.

Deployment-Wege:

| Ziel | Auslöser | Rollback |
|---|---|---|
| Kubernetes (`kubernetes/`) | Merge auf `master`, Argo CD synct sofort (`automated`, `prune`, `selfHeal`) | `git revert` |
| Docker (`docker/`) | `gitops-deploy.timer` 08/11/14/17/20:00 (NetBird-Projekt und `pokelit-bot` von Hand) | `git revert` |
| Hosts (`ansible/`) | von Hand: `--check --diff`, dann Apply | `git revert` + erneut ausführen |
| Datenbank-Zugriffe (`databases/`) | `postgresql-apply.timer` 08/11/14/17/20:30, `mariadb-apply.timer` 08/11/14/17/20:45 (ohne `--prune`, inkl. `removed:`) | `git revert` |
| Eigene Spring-Apps, Developer Portal | Jenkins, `helm upgrade` (nicht aus diesem Repo) | Jenkins |
| Versionen | Renovate-PRs, einige Docker-Digests automerge | `git revert` |

## Kubernetes (`k8sdev01`)

### Argo CD

- Argo CD `v3.6.4` (`kubernetes/argocd-values.yaml`), URL `https://argocd.k8sdev.rjst.de`
- Secrets über das Argo CD Vault Plugin (AVP) als Sidecar; Sidecar-Image `ubi8` (Digest gepinnt)
- App of Apps: `kubernetes/kube-app-<domain>.yaml` → `kubernetes/<domain>/apps.yaml` → `<domain>-helm` (Wave 0) und `<domain>-kubectl` (Wave 1)
- Vault liegt separat in `kubernetes/kube-vault.yaml`

### Domänen und Helm-Charts

| Domäne | App | Chart | Version | Namespace |
|---|---|---|---|---|
| (eigene App) | Vault | `hashicorp/vault` | 0.35.0 | `vault` (HA, Raft) |
| infra | cert-manager | `jetstack/cert-manager` | v1.21.3 | `cert-manager` |
| infra | cert-manager-webhook-hetzner | `hetzner/cert-manager-webhook-hetzner` | 0.9.1 | `cert-manager` |
| infra | istio-internal-gateway | `istio/gateway` | 1.30.9 | `istio-internal` |
| infra | netbird-operator | `netbirdio/netbird-operator` (OCI) | 0.9.0 | `netbird` |
| infra | valkey | `valkey-io/valkey` (OCI) | 1.1.0 | `valkey` |
| infra | vault-config-operator | `vault-config-operator` | v1.0.7 | `vault-config-operator` |
| infra | vault-unsealer | `vault-unsealer` | 0.5.0 | `vault` |
| cicd | harbor | `goharbor/harbor` | 1.19.4 | `harbor` |
| cicd | jenkins | `jenkins/jenkins` | 5.14.8 | `jenkins` |
| cicd | forgejo | `forgejo-helm/forgejo` (OCI) | 17.3.3 | `forgejo` |
| monitoring | prometheus | `kube-prometheus-stack` | 94.4.0 | `prometheus` |
| monitoring | prometheus-operator-crds | `prometheus-operator-crds` | 33.0.2 | `prometheus` |
| monitoring | loki | `grafana-community/loki` | 21.6.5 | `loki` |
| monitoring | tempo | `grafana-community/tempo` | 3.2.1 | `tempo` |
| monitoring | alloy | `grafana/alloy` | 1.16.0 | `alloy` |
| management | – (nur kubectl) | – | – | `developer-portal` |
| spring | – (nur kubectl) | – | – | `dev`, `prod` |
| secrets | – (nur Secret-Manifeste mit AVP-Platzhaltern) | – | – | diverse |

Istio selbst (Control Plane) wird manuell per `istioctl install` aus `istio/istio-operator.yaml` installiert, nicht von Argo CD.

### Interne Gateways und URLs

Alle über das interne Istio-Gateway, erreichbar nur über NetBird; CoreDNS schreibt `<app>.k8sdev.rjst.de` im Cluster auf das jeweilige Gateway um.

| Port | Host | Ziel |
|---|---|---|
| 8443 | `vault.k8sdev.rjst.de` | Vault (:8200) |
| 8444 | `argocd.k8sdev.rjst.de` | `argocd-server.argocd:80` |
| 8445 | `grafana.k8sdev.rjst.de` | Grafana |
| 8446 | `harbor.k8sdev.rjst.de` | `harbor.harbor:80` |
| 8447 | `jenkins.k8sdev.rjst.de` | `jenkins.jenkins:8080` |
| 8448 | `developer-portal.k8sdev.rjst.de` | `developer-portal:7007` (Release von Jenkins) |
| 8452 | `prometheus.k8sdev.rjst.de` | Prometheus |
| 8453 | `forgejo.k8sdev.rjst.de` | `forgejo-http.forgejo:3000` |

> **Hinweis:** `AGENTS.md` reserviert 8443–8451 für Plattform-Apps; 8452 (Prometheus) und 8453 (Forgejo) liegen außerhalb dieses Bereichs (aber nicht im Spring-Bereich 9000–9999). Bereich in `AGENTS.md` ggf. nachziehen.

Öffentliches Gateway (`kube-istio-public.yaml`, Ports 80/443): `www.rjst.de`, `rjst.de` (Umzug `rjst-frontend`) und `*.cloud.rjst.de` (Spring-Apps als `<name>-<stage>.cloud.rjst.de`; A-Record bei Hetzner manuell).

### Weitere Bausteine

- **Zertifikate:** cert-manager mit ClusterIssuer über Hetzner-DNS-Webhook (`kube-clusterissuer.yaml`)
- **NetBird im Cluster:** Operator, Router, API-Proxy (`kube-netbird-*.yaml`), Management `https://proxy.rjst.de`
- **Istio:** Security (mTLS/AuthZ), Telemetry (Tracing nach Tempo)
- **Vault-Konfiguration als Code:** `kube-vault-config.yaml`, OIDC-Login über Keycloak (`kube-vault-config-oidc.yaml`)
- **Valkey:** `valkey.valkey.svc.cluster.local:6379`, ohne Volume (reiner Cache), `maxmemory 192mb`, noch ohne NetworkPolicy/TLS
- **Spring-Namespaces:** `dev` und `prod` mit ServiceAccount `spring`; Jenkins-Deployer `helm-deployer` mit namespaced Rollen (`spring/kubectl/helm-deployer.yaml`, `cicd/kubectl/helm-deployer.yaml` für `developer-portal`)
- **Jenkins:** JCasC, GitHub-App-Credential (`github-app`), Shared Library `cicd-library`
- **Forgejo:** nur Package-Registry (Maven), SSH und Actions aus, Login nur via Keycloak

### Monitoring

- kube-prometheus-stack: Prometheus-Retention `7d` / `20GB`, PVC 100Gi (`local-path`)
- Logs: Alloy → Loki; Traces: Tempo
- 34 Alert-Regeln (`alert-rules.yaml` 31, `alert-rules-os-updates.yaml` 3), Alertmanager → Discord
- Dashboards als ConfigMaps (`monitoring/kubectl/dashboard-*.yaml`): Argo CD, Backups, Zertifikate, cAdvisor, etcd, Istio (5), k8s-Views (5), Logs, MariaDB, PostgreSQL, Node Exporter, Prometheus, Ressourcen, Spring Boot, Status, Traces/Tracing, Traffic, Valkey, Volumes
- Node Exporter läuft auf beiden Hosts per Ansible (ersetzt den Pod des Stacks), plus Textfile-Metriken für Updates und PVC-Belegung

### Secrets in Kubernetes

`kubernetes/secrets/` enthält nur Manifeste mit AVP-Platzhaltern (Werte in Vault): `argocd-oidc`, `cert-manager`/`hetzner-secret`, `developer-portal`, `forgejo`, `forgejo-backup`, `jenkins`, `jenkins-github-app`, `jenkins-oidc`, `netbird`/`netbird-mgmt-api-key`, `valkey`/`valkey-users`, `vault-backup`, `vault-oidc` sowie `namespaces.yaml`.

## Docker (`docker01`)

| Projekt | Image | Zweck |
|---|---|---|
| `netbird` | `netbirdio/netbird-server:0.84.1`, `netbirdio/dashboard:v2.100.0`, `netbirdio/reverse-proxy:0.84.1`, `traefik:v3.8.0`, `crowdsecurity/crowdsec:v1.8.2` | NetBird-Server, Dashboard, Reverse Proxy (`*.proxy.rjst.de`), CrowdSec; Deploy von Hand |
| `keycloak` | `quay.io/keycloak/keycloak:26.8.2` | IdP, `https://auth.proxy.rjst.de`, DB auf dem Host |
| `keycloak-config` | `adorsys/keycloak-config-cli:6.6.0-26` | Realm `rjst` als Code |
| `rustfs` | `rustfs/rustfs:1.0.7` | lokales S3 (:9000), Konsole `s3-admin.proxy.rjst.de` |
| `restic-backup` | `alpine:3.24` | nächtliche Backups (Schlüsseldateien, SQL-Dumps) |
| `offsite-sync` | `rclone/rclone:1.76.0` | S3 → pCloud, 05:00 UTC |
| `arcane` | `ghcr.io/getarcaneapp/manager:v3.2.1` | Docker-Management-UI, `arcane.proxy.rjst.de` |
| `cadvisor` | `gcr.io/cadvisor/cadvisor:v0.55.1` | Container-Metriken |
| `vhserver` | `ghcr.io/gameservermanagers/gameserver:vh` | Valheim-Gameserver (`/srv/gameservers/vhserver`) |
| `pokelit-bot` | lokal gebaut aus `/opt/pokelit-bot` | eigener Bot, nicht im Timer, Deploy von Hand |

Alle Images außer NetBird sind per Digest gepinnt. Konfiguration: `default.env` (Git) + `override.env` (nur auf dem Server) + Secrets aus Vault (`vault.env.example` als Vorlage).

### Keycloak-Clients (Realm `rjst`)

`grafana`, `harbor`, `jenkins`, `vault`, `rustfs`, `forgejo`, `argocd`, `developer-portal`, `arcane`.

## Ansible (Hosts)

Inventory: nur `localhost` (Playbook läuft lokal auf dem jeweiligen Host); welche Rolle wo läuft, steuern die `<rolle>_hosts`-Listen in `ansible/group_vars/all/main.yml`.

| Rolle | `docker01` | `k8sdev01` |
|---|---|---|
| `base` (inkl. unattended-upgrades) | ✓ | ✓ |
| `netbird`, `firewall` (UFW) | ✓ | ✓ |
| `node_exporter` | ✓ | ✓ (+ PVC-Usage) |
| `docker`, `gitops_deploy` | ✓ | |
| `gameserver_access` (SFTP), `gameserver_backup` (02:30 UTC) | ✓ | |
| `mariadb`, `mariadb_apply`, `mariadb_exporter` | ✓ | |
| `postgresql` (18), `postgresql_apply`, `postgres_exporter` | ✓ | |
| `k3s` | | ✓ |

Der NetBird-Join (Setup-Key) ist ein manueller Schritt; Ansible enthält keine Secrets.

## Datenbanken (`docker01`)

PostgreSQL 18, deklariert in `databases/postgresql.yaml` (Export vom 2026-11-01 + Developer Portal):
`er_launcher`, `er_launcher_dev`, `developer_portal` (`create`, `temporary`), `forgejo`, `fw_chaos`, `fw_chaos_dev`, `harbor`, `keycloak`. Personen-Logins: noch keine (`people:` nicht gesetzt).

MariaDB läuft ebenfalls auf `docker01` (Event-Scheduler an, Audit-Log per Skript), deklariert in `databases/mariadb.yaml`. Noch nicht vom Server exportiert: die Datei deklariert keine Datenbank und hat kein `people:`, der Timer meldet nur (`sudo scripts/mariadb/export_declared.sh` erzeugt sie).

## Backups

| Zeit (UTC) | Job | Ziel (RustFS-Bucket) |
|---|---|---|
| 02:00 | `forgejo-backup` (CronJob, Forgejo 1–2 min gestoppt) | `forgejo` |
| 02:30 | `vault-backup` (CronJob, Raft-Snapshot) | `vault` |
| 02:30 | `gameserver-backup` (Timer, kopiert Saves) | – (geht in restic-backup) |
| 03:00 | `restic-backup` (Schlüsseldateien, SQL-Dumps, forget/prune, Checks aller Repos) | `backups`, `databases` |
| 05:00 | `offsite-sync` + `rclone check` | pCloud |
| von Hand / vor Upgrade | `netbird_backup.sh` | `netbird` |

Nicht gesichert: Kubernetes-PVCs außer Forgejo, etcd-Snapshots, Jenkins-Build-History, Loki-Logs, Traces. Details: [backups.md](backups.md).

## Zu prüfen (nur live möglich)

- Ob alle Argo-CD-Apps `Synced`/`Healthy` sind und die Versionen oben tatsächlich laufen
- Ob die Docker-Container auf `docker01` den Stand von `master` haben (Timer-Lauf, manuelle Projekte `netbird`, `pokelit-bot`)
- Ob die Ansible-Rollen zuletzt mit dem aktuellen Stand angewendet wurden (kein automatischer Lauf)
- Ob `databases/postgresql.yaml` und der echte Zustand übereinstimmen (`export_declared.sh`)
