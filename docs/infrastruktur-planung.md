# Infrastruktur: Ist-Zustand, Netzwerk und Zielbild

Lesedokument zur Planung. Es fasst zusammen, was wir zu Servern, Anwendungen, Abhängigkeiten, Netzwerk, Kubernetes-Traffic, Egress, Kosten und dem Zielbild erarbeitet haben. Die Quellen sind das Repo (Manifeste und Doku), Messwerte aus Prometheus (6.12.2026) und die offiziellen ZAP-Seiten. Was nicht belegt ist, steht ausdrücklich als „geschätzt“, „Annahme“ oder „nicht geprüft“ da.

Editierbare Zeichnungen (draw.io) liegen in `docs/diagrams/`. Die englische Kurzfassung mit denselben Diagrammen ist `docs/infrastructure.md`.

## Inhalt

1. [Kurzfassung und Empfehlung](#1-kurzfassung-und-empfehlung)
2. [Ist-Zustand: Server, Anwendungen, Abhängigkeiten](#2-ist-zustand-server-anwendungen-abhängigkeiten)
3. [Netzwerk](#3-netzwerk)
4. [Kubernetes: Traffic, Cluster-Netz, Egress](#4-kubernetes-traffic-cluster-netz-egress)
5. [Messwerte der beiden VPS](#5-messwerte-der-beiden-vps)
6. [Optionen bei ZAP-Hosting](#6-optionen-bei-zap-hosting)
7. [Zielbild und Kosten](#7-zielbild-und-kosten)
8. [Entscheidungen und offene Fragen](#8-entscheidungen-und-offene-fragen)
9. [draw.io-Dateien und Quellen](#9-drawio-dateien-und-quellen)

---

## 1. Kurzfassung und Empfehlung

**Ausgangslage:** Zwei ZAP-VPS mit Lifetime-Lizenz.

| Server | Plan | Ausstattung | Aufgabe heute |
|---|---|---|---|
| `k8sdev01` | Colossus (vermutet) | 16 vCPU, 64 GB | k3s mit der gesamten Infrastruktur, Dev und Prod |
| `docker01` | Forge (vermutet) | 8 vCPU, 32 GB | NetBird-Server, Keycloak, PostgreSQL, MariaDB, RustFS, Backups, Gameserver |

**Plan:** `k8sdev01` bleibt Dev-Umgebung, ein neuer Prod-Cluster mit mehreren Nodes kommt dazu, `docker01` bleibt für NetBird und Gameserver.

**Empfehlung:**

1. **Prod auf drei Lifetime-VPS (Pulse), nicht auf einem Dedicated Server.** Deine Messwerte zeigen, dass die ZAP-VPS gut genug sind (Steal unter 1 %, Disk-Latenz unter 1 ms, `etcd`-fsync p99 6,7 ms). Die VPS-Variante kostet etwa ein Viertel und gibt dir drei getrennte Maschinen statt einer.
2. **Infrastruktur nicht auf Dev legen,** sondern auf eine eigene kleine VPS (`mgmt01`). Sonst hängt Prod an der Dev-VM.
3. **Flannel `wireguard-native` beibehalten** und die Control-Plane-Ports per UFW auf die Node-IPs beschränken. So bleibt das Cluster unabhängig von NetBird.
4. **Egress in Prod einschränken** (NetworkPolicy plus Istio `REGISTRY_ONLY`), zuerst in Dev testen.
5. **Backups außerhalb von ZAP behalten** (pCloud). Ohne aktiven ZapX Pass werden Lifetime-Server gesperrt.

**Kosten (zusätzlich zum Bestand, geschätzt):**

| Variante | Einmalig | Laufend je 30 Tage | 5 Jahre |
|---|---|---|---|
| 3 × Pulse (Basis) | ≈ 587 € | +5,00 € | ≈ 892 € |
| Basis + `mgmt01` + `db-prod` | ≈ 1.016 € | +5,00 € | ≈ 1.321 € |
| Dedicated Ryzen 9 9950X | ab 3.227,88 € | +9,90 € | ≈ 3.832 € |
| Variante C: 2 × Colossus (ein Cluster mit `k8sdev01`) plus Dedicated 9950X für Datenbanken und Gameserver | ≈ 4.345 € | +14,90 € | ≈ 5.254 € |
| Dedicated gemietet | – | 192,99 € | ≈ 11.772 € |

Variante C steht in Abschnitt 7.3. Sie ist für die gemessene Last stark überdimensioniert und teilt Dev und Prod in einem Cluster. Meine Empfehlung bleibt die VPS-Variante.

---

## 2. Ist-Zustand: Server, Anwendungen, Abhängigkeiten

Ein Pfeil `A → B` heißt: **A braucht B.** Blau: Login. Grün: Datenbank. Grau gestrichelt: Backup.

```mermaid
flowchart LR
  subgraph k8s["Server k8sdev01 (k3s)"]
    argocd["Argo CD"]
    jenkins["Jenkins"]
    harbor["Harbor"]
    forgejo["Forgejo"]
    portal["Developer Portal"]
    spring["Spring-Apps (dev, prod)"]
    grafana["Grafana"]
    prom["Prometheus, Alertmanager"]
    loki["Loki"]
    alloy["Alloy"]
    tempo["Tempo"]
    vault[("Vault")]
    valkey[("Valkey (kein Verbraucher)")]
    certm["cert-manager"]
    vbackup["vault-backup"]
    fbackup["forgejo-backup"]
  end

  subgraph docker01["Server docker01"]
    keycloak["Keycloak"]
    pg[("PostgreSQL")]
    maria[("MariaDB")]
    rustfs[("RustFS S3")]
    restic["restic-backup"]
    offsite["offsite-sync"]
    arcane["Arcane"]
    netbird["NetBird-Server"]
    cadvisor["cAdvisor"]
    valheim["Valheim"]
    pokelit["pokelit-bot"]
  end

  pcloud(["pCloud"])
  hetzner(["Hetzner DNS"])
  discord(["Discord"])

  argocd --> keycloak
  grafana --> keycloak
  harbor --> keycloak
  jenkins --> keycloak
  forgejo --> keycloak
  portal --> keycloak
  vault --> keycloak
  arcane --> keycloak
  rustfs --> keycloak

  harbor --> pg
  forgejo --> pg
  portal --> pg
  keycloak --> pg

  vbackup -.-> vault
  vbackup -.-> rustfs
  fbackup -.-> forgejo
  fbackup -.-> rustfs
  restic -.-> pg
  restic -.-> maria
  restic -.-> rustfs
  offsite -.-> rustfs
  offsite -.-> pcloud

  argocd -->|"Secrets"| vault
  jenkins -->|"pusht Images"| harbor
  jenkins -->|"deployt"| spring
  jenkins -->|"deployt"| portal
  spring -->|"Images"| harbor
  portal -->|"Image"| harbor
  grafana --> prom & loki & tempo
  alloy --> loki
  certm --> hetzner
  prom -->|"Alerts"| discord

  linkStyle 0,1,2,3,4,5,6,7,8 stroke:#2563eb,stroke-width:2px
  linkStyle 9,10,11,12 stroke:#16a34a,stroke-width:2px
  linkStyle 13,14,15,16,17,18,19,20,21 stroke:#9ca3af
```

**Nicht eingezeichnet, weil fast alles davon abhängt:**

- **NetBird-Server:** Alle internen Apps und beide Server werden darüber erreicht.
- **Istio-Gateways:** das interne für die Plattform-Apps, das öffentliche für öffentliche Spring-Apps.
- **Argo CD und GitHub:** Alles auf `k8sdev01` außer Argo CD selbst, Istio und der ersten Vault-Installation kommt aus Git über Argo CD (Spring-Apps und Developer Portal über Jenkins).
- **Prometheus:** scrapt die Apps und beide Server (Exporter, cAdvisor).

| Anwendung | Server | Braucht | Secrets aus |
|---|---|---|---|
| Argo CD | k8sdev01 | GitHub, Vault, Keycloak | Vault |
| Vault | k8sdev01 | vault-unsealer; Keycloak (Login der Personen) | – |
| cert-manager | k8sdev01 | Hetzner DNS | Vault |
| NetBird-Operator | k8sdev01 | NetBird-Server | Vault |
| Vault Config Operator, vault-unsealer | k8sdev01 | Vault | – |
| Jenkins | k8sdev01 | Keycloak, GitHub, Harbor | Vault |
| Harbor | k8sdev01 | PostgreSQL, Keycloak | Vault |
| Forgejo | k8sdev01 | PostgreSQL, Keycloak | Vault |
| Developer Portal | k8sdev01 | PostgreSQL, Keycloak, GitHub, Harbor, Jenkins (Deploy) | Vault |
| Spring-Apps | k8sdev01 | Jenkins (Deploy), Harbor | hier nicht verwaltet |
| Prometheus, Alertmanager | k8sdev01 | Discord | Vault |
| Grafana | k8sdev01 | Prometheus, Loki, Tempo, Keycloak | Vault |
| Loki, Tempo, Alloy | k8sdev01 | Alloy schreibt in Loki | – |
| Valkey | k8sdev01 | nichts, noch kein Verbraucher | Vault |
| vault-backup | k8sdev01 | Vault, RustFS | Vault |
| forgejo-backup | k8sdev01 | Forgejo, PostgreSQL, RustFS | Vault |
| PostgreSQL, MariaDB | docker01 | nichts (Host-Dienste, Ansible) | Passwörter werden in Vault geschrieben |
| Keycloak, keycloak-config | docker01 | PostgreSQL; keycloak-config braucht Keycloak | Vault |
| RustFS | docker01 | Keycloak (Login) | Vault |
| restic-backup | docker01 | PostgreSQL, MariaDB, RustFS | Vault |
| offsite-sync | docker01 | RustFS, pCloud | Vault |
| Arcane | docker01 | Docker-Socket, Keycloak | Vault |
| NetBird-Server | docker01 | nichts, startet ohne Vault | Vault, beim Deploy auf den Host kopiert |
| cAdvisor, Valheim | docker01 | nichts | – |
| pokelit-bot | docker01 | Image, das auf dem Host gebaut wird | Vault |

**Die beiden Server hängen gegenseitig voneinander ab:**

- **Ohne `docker01`** fehlen NetBird, Keycloak und PostgreSQL. Damit sind der interne Zugriff und die Logins weg, und Harbor, Forgejo und Developer Portal haben keine Datenbank.
- **Ohne `k8sdev01`** fehlt Vault. Docker-Projekte mit Secrets lassen sich dann nicht deployen, weil `deploy.sh` die Secrets aus Vault holt.

Zeichnung: `docs/diagrams/dependencies.drawio`.

---

## 3. Netzwerk

### 3.1 Was ist ein Overlay-Netz?

Ein Overlay ist ein virtuelles Netz über dem normalen Internet: verschlüsselte WireGuard-Tunnel zwischen deinen Geräten, als wären sie im selben privaten Netz. NetBird baut das bei dir.

- Jeder Server und jedes deiner Geräte ist ein **Peer** und bekommt eine Adresse aus dem NetBird-Bereich (`100.x`, `k8sdev01` hat `100.67.2.1`) und einen Namen wie `docker01.server.lan`.
- Die Peers verbinden sich meist direkt (P2P), sonst über den Relay auf `docker01`.
- Darüber läuft alles, was nicht öffentlich sein soll: SSH (es gibt keine SSH-Regel in UFW), Argo CD, Vault, Grafana, `kubectl` und der Weg der Pods zu `docker01`.
- Wer wohin darf, legen **Policies** im NetBird-Dashboard fest (nicht in Git), zum Beispiel `k8s-users → kubernetes-services`.

**Single Point of Failure:** Der NetBird-Server auf `docker01` verteilt Adressen, Namen und Policies und vermittelt Verbindungen. Fällt er aus, laufen bestehende Direktverbindungen zunächst weiter. Neue Verbindungen, Namensauflösung, Policy-Änderungen und Relay-Verbindungen funktionieren dann nicht mehr.

### 3.2 Traffic von außen und zwischen den Servern

```mermaid
flowchart LR
  user(["Internet-Nutzer"])
  peer["Deine Geräte (Peers)"]

  subgraph d["docker01"]
    traefik["Traefik 80/443 + CrowdSec"]
    nbmgmt["NetBird Management, Signal, Relay; STUN 3478/udp"]
    nbproxy["NetBird Reverse-Proxy :8443, 51820/udp"]
    kc["Keycloak :8180"]
    arc["Arcane :3552"]
    s3["RustFS :9000 S3, :9001 Konsole"]
    db["PostgreSQL :5432, MariaDB :3306"]
    exp["Exporter :9100 :9104 :9187, cAdvisor :8081"]
    val["Valheim 2456-2457/udp"]
  end

  subgraph k["k8sdev01"]
    pub["Istio public gateway, hostPort 80/443"]
    router["NetBird Routing-Peer (Pod)"]
    apiproxy["NetBird API-Proxy (Pod)"]
    int["Istio internal gateway, ClusterIP 443"]
    apps["Plattform-Apps"]
    spring["Spring-Apps"]
    api["Kubernetes-API"]
    pods["Pods, die docker01 aufrufen"]
  end

  user -->|"HTTPS *.cloud.rjst.de, rjst.de"| pub
  pub --> spring
  user -->|"UDP"| val
  user -->|"proxy.rjst.de"| traefik
  traefik -->|"Dashboard, API, Relay"| nbmgmt
  traefik -->|"*.proxy.rjst.de, TLS-Durchleitung"| nbproxy
  peer -->|"NetBird-Login, Relay, *.proxy.rjst.de"| traefik
  nbproxy ==>|"auth."| kc
  nbproxy ==>|"arcane."| arc
  nbproxy ==>|"s3-admin."| s3
  peer ==>|"https://app.k8sdev.rjst.de"| router
  router --> int --> apps
  peer ==>|"kubectl"| apiproxy --> api
  pods ==>|"docker01.server.lan"| db
  pods ==>|":9000 Backups"| s3
  apps ==>|"Prometheus scrapt"| exp
  d ==>|"zu vault.k8sdev.rjst.de"| router
```

Die drei Wege hinein:

| Wer | Weg |
|---|---|
| Internet → Spring-Apps | `k8sdev01:443` → öffentliches Istio-Gateway → App |
| Du → Plattform-Apps | NetBird → Routing-Peer → internes Istio-Gateway → App |
| Du → Keycloak, Arcane, S3-Konsole | `docker01:443` → Traefik → NetBird-Reverse-Proxy → Dienst |

Zeichnung: `docs/diagrams/network-traffic.drawio`.

### 3.3 Adressbereiche

| Netz | Bereich | Wo | Wofür |
|---|---|---|---|
| NetBird-Overlay | `100.x` (`k8sdev01`: `100.67.2.1`) | alle Peers | VPN, DNS-Zonen `server.lan` und `k8sdev.rjst.de` |
| k3s-Node-Adresse | `10.254.0.1` (`dummy0`) | `k8sdev01` | `node-ip`, unabhängig von der öffentlichen IP |
| k3s-Pods | `10.42.0.0/16` | `k8sdev01` | Flannel `wireguard-native` (`51820/udp`) |
| k3s-Services | `10.43.0.0/16` | `k8sdev01` | ClusterIP-Services |
| Docker `shared` | `172.28.0.0/24` | `docker01` | alle Einzelcontainer-Projekte |
| Docker `netbird` | `172.30.0.0/24` (Traefik `.10`) | `docker01` | NetBird-Server-Stack |
| NetBird-Client | `51821/udp` | beide Server | direkte WireGuard-Verbindungen (P2P) |

Die öffentlichen IPs stehen nicht in Git. Die DNS-Einträge werden von Hand bei Hetzner gesetzt.

### 3.4 DNS

| Name | Zeigt auf |
|---|---|
| `rjst.de`, `www.rjst.de`, `*.cloud.rjst.de` | öffentliche IP von `k8sdev01` |
| `proxy.rjst.de`, `*.proxy.rjst.de` | NetBird-Server auf `docker01` |
| `<app>.k8sdev.rjst.de` | NetBird-Zone: CNAME auf den internen Gateway-Service der App; im Cluster von CoreDNS umgeschrieben |
| `<host>.server.lan` | NetBird-Peer-Namen; Pods lösen sie über CoreDNS auf |

### 3.5 Firewall

- UFW sperrt auf beiden Servern eingehend (Standard). Es gibt keine SSH-Regel, SSH läuft über NetBird.
- `k8sdev01` erlaubt `80`, `443`, `51821/udp` und die Pod- und Service-Netze.
- `docker01` erlaubt `80`, `443`, `3478/udp`, `51820/udp`, `51821/udp`, Valheim sowie `5432`, `3306`, `9000` aus `172.16.0.0/12`.

> **Bitte prüfen:** Von Docker veröffentlichte Ports umgehen UFW. `8180` (Keycloak), `9000` und `9001` (RustFS), `3552` (Arcane) und `8081` (cAdvisor) lauschen auf allen Interfaces. Ob sie aus dem Internet erreichbar sind, hängt von der Cloud-Firewall bei ZAP ab, die nicht im Repo steht. Test von einem Rechner **ohne** NetBird:
>
> ```powershell
> 8180,9000,9001,3552,8081 | % { Test-NetConnection <öffentliche-IP-docker01> -Port $_ }
> ```
>
> Überall sollte `TcpTestSucceeded : False` stehen.

---

## 4. Kubernetes: Traffic, Cluster-Netz, Egress

### 4.1 Traffic in den Cluster

```mermaid
flowchart LR
  peer["Deine Geräte (Peers)"]
  inet(["Internet"])

  subgraph k["k8sdev01"]
    router["NetBird Routing-Peer"]
    svc["Service gw-APP :443 (einer pro App, ns istio-internal)"]
    igw["Istio internal gateway, Listener 8443-8453, TLS endet hier"]
    backend["App-Service, einfaches HTTP"]
    pods["Andere Pods"]
    pub["Istio public gateway, hostPort 80/443, TLS endet hier"]
    spring["Spring-Apps (dev, prod) mit Sidecar"]
    proxy["NetBird API-Proxy"]
    api["Kubernetes-API"]
  end

  peer ==>|"APP.k8sdev.rjst.de"| router --> svc --> igw --> backend
  pods -->|"gleicher Name, von CoreDNS umgeschrieben"| svc
  inet -->|"HTTPS"| pub -->|"VirtualService, mTLS"| spring
  peer ==>|"kubectl"| proxy -->|"übernimmt den Nutzer"| api
```

| App | Service in `istio-internal` | Gateway-Listener | Backend |
|---|---|---|---|
| Vault | `gw-vault` | 8443 | `vault.vault:8200` |
| Argo CD | `gw-argocd` | 8444 | `argocd-server.argocd:80` |
| Grafana | `gw-grafana` | 8445 | `grafana.prometheus:80` |
| Harbor | `gw-harbor` | 8446 | `harbor.harbor:80` |
| Jenkins | `gw-jenkins` | 8447 | `jenkins.jenkins:8080` |
| Developer Portal | `gw-developer-portal` | 8448 | `developer-portal.developer-portal:7007` |
| Prometheus | `gw-prometheus` | 8452 | `prometheus-prometheus.prometheus:9090` |
| Forgejo | `gw-forgejo` | 8453 | `forgejo-http.forgejo:3000` |

- Jeder interne Listener akzeptiert nur seinen eigenen Hostnamen.
- **Sidecars gibt es nur in `dev`, `prod` und `istio-internal`.** Der Verkehr vom internen Gateway zu den Plattform-Apps (Vault, Harbor, Jenkins, …) läuft deshalb ohne mTLS als einfaches HTTP im Cluster. Bei einem einzelnen Node ist das Risiko begrenzt, du solltest es aber wissen.
- Das öffentliche Gateway erlaubt nur die Hosts seiner `AuthorizationPolicy`.

Zeichnung: `docs/diagrams/kubernetes-traffic.drawio`.

### 4.2 Das Cluster-Netz und Flannel

**Die Ebenen:**

1. **Node-Netz:** Die Adressen der Server. Dort laufen `kubelet` (10250), API-Server (6443) und `etcd` (2379–2380). Heute hat der Node eine feste Adresse (`10.254.0.1` auf `dummy0`), unabhängig von der öffentlichen IP.
2. **Pod-Netz (`10.42.0.0/16`):** Jeder Pod hat eine eigene IP. Flannel baut zwischen den Nodes Tunnel dafür. Mit `wireguard-native` sind sie verschlüsselt (`51820/udp`).
3. **Service-Netz (`10.43.0.0/16`):** Stabile virtuelle Adressen vor den Pods, nur im Cluster gültig.
4. **Eingang:** Öffentlich über das Istio-Gateway (80/443), intern über das zweite Gateway, das nur der NetBird-Routing-Peer erreicht.
5. **DNS:** CoreDNS schreibt interne Namen auf das Gateway um und fragt für `server.lan` den NetBird-DNS (`100.67.2.1`).
6. **Admin-Zugang:** Kein offener API-Port, `kubectl` läuft über den NetBird-API-Proxy.

**Braucht man `wireguard-native` (51820/udp)?**

| Variante | Nötig? | Warum |
|---|---|---|
| Heute, ein Node | Nein | Es gibt keinen Verkehr zwischen Nodes. Es schadet aber nicht, und ein Wechsel des Backends startet das Pod-Netz neu, also nicht auf dem laufenden Cluster ändern |
| Prod mit 3 VPS | Ja, oder ein Ersatz | Die Pod-Daten laufen zwischen den Servern über das öffentliche Netz und müssen verschlüsselt sein |
| Dedicated mit Proxmox | Nein | Die Node-VMs hängen an einer internen Bridge, `vxlan` genügt und ist schneller |

**Bei den VPS zwei Wege:**

1. **Flannel `wireguard-native` über die öffentlichen IPs** (51820/udp zwischen den Nodes). Das Cluster ist unabhängig von NetBird, `docker01` ist also kein Risiko für Prod. Die Control-Plane (`6443`, `etcd` 2379–2380, `10250`) läuft aber unverschlüsselt über die Node-IPs und muss per UFW (`from_ip`) strikt auf die drei Node-IPs beschränkt werden.
2. **Flannel über NetBird**, mit `node-ip` und `flannel-iface` auf der NetBird-Adresse. Dann ist auch die Control-Plane verschlüsselt, das Cluster hängt aber am NetBird-Server auf `docker01`.

Für Prod: **Weg 1**, weil er das Single-Point-of-Failure-Problem vermeidet.

**UFW-Regeln der Prod-Nodes** (Ports nach der üblichen k3s-Doku, vor dem Übertragen in Ansible prüfen):

| Port | Zweck | Erlaubt von |
|---|---|---|
| 80, 443 / tcp | öffentlicher Eingang | Internet |
| 6443 / tcp | Kubernetes-API (Join, Nodes) | nur die anderen Nodes |
| 2379–2380 / tcp | `etcd` | nur die anderen Server-Nodes |
| 10250 / tcp | `kubelet` | nur die anderen Nodes |
| 51820 / udp | Flannel WireGuard (Pod-Netz) | nur die anderen Nodes |
| 51821 / udp | NetBird-Client (P2P) | Internet (wie heute) |
| 10.42.0.0/16, 10.43.0.0/16 | Pods und Services zum Host | Pod- und Service-Netz (wie heute) |

**Was gegenüber heute zu ändern ist:**

- Der feste Node-IP `10.254.0.1` (`dummy0`) taugt nur für einen Node. Mit mehreren braucht jeder Node eine Adresse, die die anderen erreichen. Die Rolle `k3s` muss das können.
- Für den Join braucht es einen stabilen Eintrittspunkt (DNS-Name oder feste IP auf 6443).
- Jeder Node braucht den NetBird-Client und die Policy `k8s-users`, sonst erreichen seine Pods `docker01` nicht.
- Öffentlicher Eingang für Prod: DNS-A-Records auf alle drei Nodes (Round-Robin) mit einem Gateway je Node. Noch zu klären, ZAP bietet laut den gelesenen Seiten keinen Load Balancer an.

Zeichnung: `docs/diagrams/kubernetes-cluster-network.drawio`.

### 4.3 Egress: wohin der Cluster nach außen spricht

**Weg 1, Internet:** Pods verlassen den Node mit dessen öffentlicher IP (Masquerade).

| Quelle | Ziel |
|---|---|
| Argo CD, Jenkins, Developer Portal | GitHub und Helm-Chart-Repos |
| cert-manager | Let's Encrypt und Hetzner-DNS-API |
| Alloy (beim Pod-Start) | `download.db-ip.com` (GeoIP) |
| Alertmanager | Discord-Webhook |
| NetBird-Operator, Router, API-Proxy | `proxy.rjst.de` |
| Apps mit Keycloak-Login | `auth.proxy.rjst.de` |
| Nodes (containerd) | Container-Registries |

**Weg 2, NetBird-Tunnel** (über den Client des Nodes):

| Quelle | Ziel |
|---|---|
| Harbor, Forgejo, Developer Portal | PostgreSQL 5432 auf `docker01` |
| vault-backup, forgejo-backup | RustFS S3 9000 auf `docker01` |
| Prometheus | Exporter und cAdvisor auf `docker01` |
| Nodes | `harbor.k8sdev.rjst.de` (Images vom eigenen Cluster, über NetBird zurück) |

**Nicht geprüft:**

- Die Container-Registries (`docker.io`, `ghcr.io`, `quay.io`) stehen nicht im Repo, ich habe sie aus den Image-Namen der Charts abgeleitet.
- Ob `auth.proxy.rjst.de` von den Pods über das Internet oder über NetBird erreicht wird, hängt von den Routen des Nodes ab. Ich habe es als Internet-Weg gezeichnet.

**Heute ist Egress nicht eingeschränkt.** Im Repo gibt es keine NetworkPolicy, kein `ServiceEntry` und keine Istio-Egress-Regel (Istio erlaubt ausgehend standardmäßig alles), und UFW sperrt nur eingehend. Ein kompromittierter Pod könnte also frei nach außen verbinden.

**Bei drei Prod-Nodes** erscheinen ausgehende Verbindungen mit drei verschiedenen öffentlichen IPs.

**Soll man eine Egress-Regel definieren? Für Prod ja, aber in zwei Schichten:**

| | Kann | Lücke |
|---|---|---|
| **NetworkPolicy** | Sperrt ausgehend nach IP und Port, für alle Pods, auch ohne Sidecar. k3s bringt dafür einen Controller mit | Kennt keine Hostnamen, „nur `github.com`“ geht nicht sauber |
| **Istio `REGISTRY_ONLY` + `ServiceEntry`** | Erlaubt ausgehend nur benannte Hosts | Gilt nur für Pods mit Sidecar, bei dir also nur `dev`, `prod`, `istio-internal`. Argo CD, Jenkins, Harbor und Co. umgehen es |

Vorgehen:

1. **NetworkPolicy** im Namespace `prod`: ausgehend standardmäßig sperren, erlauben nur DNS, `istiod`, nötige Cluster-Dienste und die Datenbank auf `docker01` (NetBird-IP, Port 5432). Das stoppt vor allem Seitwärtsbewegung.
2. **Istio `REGISTRY_ONLY`** zusätzlich in `prod`, mit `ServiceEntry` nur für die externen APIs, die eine App wirklich braucht.
3. Plattform-Namespaces später und einzeln, sie haben viele legitime Ziele (siehe Tabelle).

Praktisch zu beachten:

- Die globale Einstellung `outboundTrafficPolicy` stünde in `istio/istio-operator.yaml` und bräuchte ein manuelles `istioctl install`. Einfacher ist eine **`Sidecar`-Ressource pro Namespace**, die Argo CD aus `kubernetes/spring/kubectl/` ausrollt. Die Rechte des `helm-deployer` ändern sich dadurch nicht.
- Eine zu enge Regel macht Apps stumm. Beobachte in Dev, was die Apps wirklich ansprechen (Istio-Zugriffslog), bevor du in Prod sperrst. Welche externen APIs die Spring-Apps brauchen, steht in `kubernetes-values`, nicht in diesem Repo.
- Ein Merge auf `master` ist live. Teste Policies zuerst in `dev`.

Zeichnung: `docs/diagrams/kubernetes-egress.drawio`.

---

## 5. Messwerte der beiden VPS

Abgefragt am 6.12.2026 aus Prometheus (nur lesend, Kontext `k8sdev`, über den Kubernetes-API-Proxy).

| Messwert | k8sdev01 | docker01 |
|---|---|---|
| Kerne / RAM | 16 / 64 GB | 8 / 32 GB |
| RAM belegt, Spitze 7 Tage | 15,3 GiB | 6,9 GiB |
| CPU belegt, Mittel / Spitze | 1,1 / 1,6 Kerne | 2,6 / 3,4 Kerne |
| Steal-Zeit, Spitze | 0,7 % | 1,0 % |
| Schreiblatenz Disk, Mittel | 0,6 ms | 0,8 ms |
| Netz, Spitze | 0,29 MB/s | 0,13 MB/s |

- **`etcd` auf `k8sdev01`:** `wal_fsync` p99 6,7 ms (Richtwert: unter 10 ms), `backend_commit` p99 2,0 ms.
- **Requests der Pods:** insgesamt 4,48 CPU. Die Abfrage nach den Speicher-Requests schlug fehl.

**Bewertung:**

1. **Die VPS performen gut.** Steal unter 1 %, Disk-Latenz unter 1 ms, `etcd` hält seinen Richtwert. Der Netzwerkspeicher (Ceph) macht keine Probleme. `etcd` hat bei 6,7 ms keine große Reserve, miss es auf den Prod-Nodes nach dem Aufbau erneut.
2. **`k8sdev01` ist deutlich überdimensioniert:** 1,6 von 16 Kernen und 15 von 64 GB zur Spitze. Ein Reactor (8 vCPU, 24 GB) würde für den heutigen Umfang reichen. Eine Lifetime-Lizenz lässt sich aber nicht verkleinern („A Lifetime server cannot be downsized“).
3. **`docker01` braucht mehr CPU als `k8sdev01`** (Mittel 2,6 gegen 1,1 Kerne). Vermutlich Gameserver und Datenbanken, aufgeschlüsselt habe ich es nicht.

**Grenzen:** Beide Server liefen erst seit rund 16 Stunden (Uptime 0,67 Tage), die Spitzen können das Hochfahren enthalten. Es ist nur eine Woche bei geringer Last, Prod-Traffic kann anders aussehen. Ob die VPS auf getrennten Hosts liegen, ist unbekannt.

---

## 6. Optionen bei ZAP-Hosting

### 6.1 Dedicated Server (Miete)

| Linie | CPU | RAM | Speicher | Netz | Preis ab |
|---|---|---|---|---|---|
| Entry | Xeon E5 v4, 8–24 Kerne, bis 3,6 GHz | 64–512 GB DDR4 | SATA-SSD, bis 4 TB | 10 Gbit/s | 92,99 € / 30 Tage |
| Pro | Xeon Gold/Platinum, 8–26 Kerne (2 CPUs möglich), bis 4,4 GHz | 64–512 GB DDR4 | NVMe, bis 8 TB | 10 Gbit/s | 163,99 € / 30 Tage |
| Performance | Ryzen 9 9950X (16 Kerne) oder 7 9700X (8 Kerne), bis 5,7 GHz | 48–256 GB DDR5 | NVMe, bis 16 TB | 25 Gbit/s | 192,99 € / 30 Tage |

Für alle: 100 TB Traffic pro Monat, ab 3 Tagen mietbar, Bereitstellung „meist innerhalb von 5 Tagen“, DDoS-Schutz und iLO/IPMI inklusive, Standort Frankfurt / Eygelshoven. Proxmox ist als Installationsoption vermerkt (nur in einer Zusammenfassung der Seite).

**Nicht auf den Seiten:** Zahl der inklusive IPs, Preis für zusätzliche geroutete IPs, ob der Ryzen-Server ECC-RAM hat, Aufpreis für RAM und zweite NVMe. Die Zahl „272,99 € sofort“ neben dem Entry-Preis wird nicht erklärt, nicht als Monatspreis lesen. Den Entry mit Xeon E5 v4 würde ich nicht nehmen: alte Hardware und nur SATA.

### 6.2 VPS (Miete)

| Plan | vCPU | RAM | NVMe | Preis / 30 Tage |
|---|---|---|---|---|
| Spark | 2 | 4 GB | 60 GB | 5,79 € |
| Core | 4 | 8 GB | 80 GB | 8,99 € |
| Surge | 4 | 12 GB | 120 GB | 13,29 € |
| Pulse | 6 | 16 GB | 160 GB | 17,79 € |
| Reactor | 8 | 24 GB | 240 GB | 23,49 € |
| Forge | 8 | 32 GB | 320 GB | 29,99 € |
| Titan | 12 | 48 GB | 512 GB | 39,79 € |
| Colossus | 16 | 64 GB | 640 GB | 50,79 € |
| Behemoth | 24 | 128 GB | 1,5 TB | 107,49 € |

- Jeder VPS hat eine eigene IPv4 und ein IPv6-/64-Netz. Weitere IPv4 sind bestellbar. Private Netze finde ich nicht.
- Speicher ist laut Seite „Enterprise NVMe U.3, Ceph“ (Netzwerkspeicher).
- vCores sind mit anderen VPS geteilt, Dauerlast, die andere stört, ist untersagt.
- Ein tägliches Backup ist inklusive, Snapshots brauchen ZapX Pass. Proxmox nur über eigene ISO.
- Nicht auf den Seiten: Traffic-Limit, MwSt., CPU-Modell, Nested Virtualization, ob VPS auf getrennten Hosts liegen.

### 6.3 Lifetime (Einmalkauf)

ZAP verkauft Lifetime-Produkte (VPS, Dedicated, Gameserver und mehr). Das ist **kein Kauf von Hardware**, sondern ein Einmalpreis mit laufendem Abo:

| | |
|---|---|
| **ZapX Pass** | Pflicht. Plus 4,99 € / 30 Tage (2 Lifetime-Server), Pro 9,99 € (8 Server), Max 14,99 € (unbegrenzt). Bei 365 Tagen Laufzeit günstiger (3,74 / 7,49 / 11,24 €) |
| **Dedicated-Slot** | Zusätzlich 9,90 € / 30 Tage je Dedicated Server, zählt nicht gegen die Slots des Passes |
| **Pass nicht verlängert** | Server wird gesperrt. Daten bleiben mindestens 14 Tage. Danach kann ein VPS archiviert und die Hardware eines Dedicated Servers freigegeben und gelöscht werden |
| **Nutzungsrecht** | „für unbegrenzte Zeit“, solange die Bedingungen erfüllt sind. Das Konto lässt sich nicht übertragen. Lifetime-Server können nicht verkleinert werden |
| **Preise** | VPS Spark: 63,69 € einmalig. Dedicated Lifetime: Entry ab 1.664,30 €, Pro ab 2.656,30 €, Ryzen 7 9700X ab 2.987,88 €, Ryzen 9 9950X ab 3.227,88 € |

**Ich habe keine Einmalpreise für die größeren VPS-Pläne gefunden.** Für die Kostenrechnung habe ich sie als 11 × Monatsmiete angesetzt (Spark: 63,69 € = 11 × 5,79 €). Das ist eine Schätzung, prüf die echten Preise im Shop.

**Risiken:**

- **Regeln können sich ändern.** ZAP hat die Lifetime-Bedingungen gerade erst umgestellt, ein Bericht erwähnt Streit mit Kunden darüber. Halte Backups außerhalb von ZAP (pCloud steht schon).
- **Frist:** Ein Nachrichtenportal nennt den 31.12.2026 als Frist, um Lifetime-Server aus dem alten Panel auf ZapX umzuziehen. Die ZAP-Seiten, die ich gelesen habe, nennen das Datum nicht. Prüf im Kundenbereich, was für deine beiden Server steht.

---

## 7. Zielbild und Kosten

Beide Varianten behalten `k8sdev01` (Dev) und `docker01` (NetBird, Gameserver, heute auch Datenbanken). Die Rolle von `k8sdev01` als Ort der Infrastruktur ist noch offen (Abschnitt 8).

### 7.1 VPS-Variante (meine Empfehlung)

```mermaid
flowchart TB
  users(["Nutzer 80/443"])
  players(["Spieler UDP 2456-2458"])
  admins(["Deine Geräte"])

  subgraph zap["ZAP-Hosting Frankfurt: Lifetime-VPS, je eigene öffentliche IPv4 und eigenes UFW"]
    subgraph prod["NEU: k3s-Cluster Prod, etcd über alle drei"]
      n1["k8s-prod-1 (Pulse, 6 vCPU, 16 GB)"]
      n2["k8s-prod-2 (Pulse)"]
      n3["k8s-prod-3 (Pulse)"]
    end
    subgraph old["BESTAND (Lifetime, bezahlt)"]
      dock["docker01 (Forge): NetBird, Gameserver, PostgreSQL, MariaDB, Keycloak, RustFS"]
      dev["k8sdev01 (Colossus): Dev, heute auch Infrastruktur"]
    end
    subgraph opt["OPTIONAL (Empfehlung)"]
      mg["mgmt01 (Core): Argo CD, Vault, Harbor, Jenkins, Forgejo"]
      dbp["db-prod (Forge): PostgreSQL Prod"]
    end
  end

  ov["NetBird-Overlay (WireGuard): Server untereinander und Admin-Zugang"]

  users --> prod
  players --> dock
  admins --> ov
  n1 -.- ov
  n2 -.- ov
  n3 -.- ov
  dock -.- ov
  dev -.- ov
  mg -.- ov
  dbp -.- ov
```

| Posten | Einmalig | Laufend je 30 Tage |
|---|---|---|
| 3 × Pulse als Prod-Nodes (geschätzt, je ≈ 196 €) | ≈ 587 € | – |
| ZapX Pass Pro (bis 8 Lifetime-Server) statt Plus (2) | – | 9,99 € statt 4,99 € (+5,00 €) |
| **Summe Basis** | **≈ 587 €** | **+5,00 €** |
| Optional: `mgmt01` (Core, ≈ 99 €) und `db-prod` (Forge, ≈ 330 €) | ≈ 429 € | – |
| **Summe mit Optionen** | **≈ 1.016 €** | **+5,00 €** |
| 5 Jahre zusätzlich (Basis / mit Optionen) | ≈ 892 € / ≈ 1.321 € | |

Zum Vergleich: dieselben drei Pulse gemietet kosten 53,37 € je 30 Tage, in 5 Jahren ≈ 3.256 €.

**Offene Punkte:**

1. Hosten die VPS auf getrennten Hosts? ZAP sagt es nicht.
2. Öffentlicher Eingang für Prod: A-Records auf alle drei Nodes, Gateway je Node.
3. Alle Server hängen am NetBird-Server auf `docker01`: Single Point of Failure.
4. Ohne aktiven Pass werden die Server gesperrt.

Zeichnung: `docs/diagrams/zielbild-vps.drawio`.

Zeichnung mit `mgmt01`, ohne `db-prod` (Prod-Cluster aus drei Nodes, Infrastruktur auf `mgmt01`, `k8sdev01` nur noch Dev): `docs/diagrams/zielbild-vps-mgmt01.drawio`. Vorgabe: Alle vier neuen VPS (drei Prod-Nodes und `mgmt01`) haben mindestens die Ausstattung von `k8sdev01`, also Plan Colossus (16 vCPU, 64 GB, 640 GB NVMe). `mgmt01` trägt auch die Jenkins-Builds. Der Colossus-Preis ist im Shop bestätigt: 558,69 € einmalig inklusive 19 % MwSt. (netto 469,49 €), das sind 11 × 50,79 €. Zusätzlich zum Bestand 2.234,76 € einmalig (4 × 558,69 €), +5,00 € je 30 Tage (ZapX Pass Pro, sechs Lifetime-VPS), 5 Jahre ≈ 2.539 €. Zum Vergleich die kleinere Auslegung (3 × Pulse, `mgmt01` als Core, Preise geschätzt): ≈ 686 € einmalig, 5 Jahre ≈ 990 €. Gemessen sind auf `k8sdev01` 3,4 Kerne und 6,9 GiB zur Spitze für alles zusammen, die Nodes sind also reichlich bemessen, und Lifetime-VPS lassen sich nicht verkleinern. Im Warenkorb wird der ZapX Pass Plus mitbestellt (1. Monat gratis, danach 4,99 € je 30 Tage). Mit sechs Lifetime-VPS wird Pro nötig, vor der Bestellung klären, wie der Pass dann zu wechseln ist, damit er nicht doppelt läuft.

### 7.2 Dedicated-Variante

Ein Ryzen 9 9950X (16 Kerne) mit Proxmox VE. Darauf:

- **`vyos01`** als Firewall und Router, Zonen als VLANs,
- **drei Prod-Node-VMs** (k3s),
- **`db01`** (PostgreSQL 18, MariaDB) und **`stor01`** (RustFS, restic, offsite-sync, Vorschlag),
- optional eine Docker-VM für Keycloak, Arcane und cAdvisor.

Zonen (Subnetze und VLAN-Nummern sind Vorschläge): MGMT (VLAN 10, `10.10.10.0/24`), DMZ (VLAN 20, `10.10.20.0/24`), INTERN (VLAN 30, `10.10.30.0/24`).

Wer darf wohin (innerhalb Proxmox):

| von \ nach | WAN | MGMT | DMZ | INTERN |
|---|---|---|---|---|
| WAN | – | nein | 80/443 | nein |
| MGMT | ja | – | ja | ja |
| DMZ | ja | nein | – | 5432, 3306, 9000 |
| INTERN | Updates, pCloud | nein | offen (Vault) | – |

| Posten | Einmalig | Laufend je 30 Tage |
|---|---|---|
| Dedicated Lifetime, Ryzen 9 9950X (Ab-Preis) | ab 3.227,88 € | – |
| Dedicated-Slot (zusätzlich zum Pass) | – | 9,90 € |
| ZapX Pass Plus bleibt (für die 2 bestehenden VPS ohnehin nötig) | – | unverändert 4,99 € |
| **Summe, zusätzlich zum Bestand** | **ab 3.227,88 €** | **+9,90 €** |
| 5 Jahre zusätzlich | ≈ 3.832 € | |
| Alternativ Ryzen 7 9700X (8 Kerne): 240 € weniger | ab 2.987,88 € | +9,90 € |
| Zum Vergleich: gemietet 192,99 € je 30 Tage, 5 Jahre | ≈ 11.772 € | |

**Offene Punkte und Nachteile:**

1. RAM und NVMe sind im Ab-Preis wahrscheinlich nicht enthalten, Aufpreis unbekannt.
2. Zusätzliche geroutete IPs (für VyOS) sind bei ZAP nicht belegt, nachfragen.
3. **Ein Server schützt nicht vor Hardwaredefekt.** Auch ein zweiter Dedicated Server hilft `etcd` nur mit einem dritten Standort (drei Mitglieder, Quorum bei Ausfall einer Maschine).
4. Ohne aktiven Pass wird die Hardware nach 14 Tagen freigegeben und gelöscht.
5. Mehr Komplexität: VyOS, Proxmox, OpenTofu, Zonen-Regeln.

Zeichnung: `docs/diagrams/zielbild-dedicated.drawio`.

### 7.3 Variante C: ein Cluster aus drei Colossus plus Dedicated für Datenbanken und Gameserver

Idee: Zwei neue Lifetime-VPS (Colossus, 16 vCPU, 64 GB) werden mit dem bestehenden `k8sdev01` zu **einem** k3s-Cluster mit drei Server-Nodes zusammengefasst. Datenbanken und Gameserver ziehen auf einen Dedicated Server (Ryzen 9 9950X), der mit Proxmox virtualisiert wird: eine VM für die Datenbanken, eine für die Gameserver. `docker01` bleibt für NetBird, Keycloak, RustFS und Backups.

| Server | Rolle | Status |
|---|---|---|
| `k8sdev01` | Cluster-Node 1 | Bestand |
| `k8s-2`, `k8s-3` | Cluster-Nodes 2 und 3 | neu, Colossus Lifetime |
| Dedicated 9950X | Proxmox VE mit lokalem NVMe, darauf `db01` (PostgreSQL 18, MariaDB) und `gs01` (Valheim und weitere Gameserver) | neu, Dedicated Lifetime |
| `docker01` | NetBird-Server, Keycloak, RustFS, restic, offsite-sync | Bestand |

| Posten | Einmalig | Laufend je 30 Tage |
|---|---|---|
| 2 × Colossus (geschätzt, je ≈ 559 €) | ≈ 1.117 € | – |
| Dedicated Lifetime, Ryzen 9 9950X (Ab-Preis) | ab 3.227,88 € | – |
| Proxmox VE | 0 € | 0 € |
| Dedicated-Slot (zusätzlich zum Pass) | – | 9,90 € |
| ZapX Pass Pro (4 Lifetime-VPS) statt Plus (2) | – | 9,99 € statt 4,99 € (+5,00 €) |
| **Summe, zusätzlich zum Bestand** | **≈ 4.345 €** | **+14,90 €** |
| 5 Jahre zusätzlich | ≈ 5.254 € | |
| Alternativ 2 × Reactor (8 vCPU, 24 GB, ≈ 258 €) statt Colossus | ≈ 3.745 € | 5 Jahre ≈ 4.654 € |

**Was dafür spricht:**

1. Drei Server-Nodes mit `etcd`-Quorum: Ein Node darf ausfallen, ohne dass die Control Plane steht.
2. Datenbanken auf dediziertem NVMe, getrennt von den Cluster-Nodes. Datenbank und Gameserver laufen in eigenen VMs mit festen CPU- und RAM-Grenzen (zum Beispiel `db01` mit 6 Kernen und 24 GB, `gs01` mit 4 Kernen und 16 GB), Spielspitzen bremsen die Datenbank nicht. Snapshots der VMs sind vor Änderungen möglich.
3. Die Cluster-Nodes und `docker01` bleiben wie heute (Ansible, UFW, NetBird). Neu ist nur Proxmox auf dem Dedicated, ohne VyOS.

**Was dagegen spricht:**

1. **Stark überdimensioniert.** Gemessen sind 1,6 Kerne und 15 GB RAM zur Spitze. Drei Colossus haben 48 vCPU und 192 GB, etwa das 30-Fache. Lifetime-VPS lassen sich nicht verkleinern.
2. **Die Volumes sind `local-path`.** Vault, Harbor, Forgejo, Jenkins, Prometheus und Loki bleiben an `k8sdev01` gebunden. Ohne replizierten Speicher (zum Beispiel Longhorn) schützen drei Nodes nur zustandslose Apps.
3. **Dev, Prod und Infrastruktur teilen sich ein Cluster.** Upgrades und Fehler betreffen alles. Das widerspricht dem Plan, Dev getrennt zu halten.
4. **Die Node-Adresse von `k8sdev01` muss geändert werden** (heute `10.254.0.1` auf `dummy0`). Das braucht ein Wartungsfenster mit einigen Minuten Stillstand und das `etcd`-Verfahren aus `docs/ansible.md`. Es ist bisher nur im Container getestet.
5. **Der Datenbank-Umzug von `docker01`** betrifft Keycloak (`host.docker.internal`), die Backups, die Rollen und `databases/postgresql.yaml`. Datenbanken entstehen nur über GitOps, nicht von Hand.
6. **Proxmox ist neu im Betrieb:** Installation, Updates und Backups der VMs (zum Beispiel `vzdump` nach pCloud) kommen zu den bestehenden Aufgaben dazu. Mit einer öffentlichen IP müssen die Spielports (UDP 2456-2458) per NAT auf `gs01` weitergeleitet werden, und der Host braucht eigene UFW-Regeln. Ob ZAP die Proxmox-Installation (ISO, KVM-Zugang) und zusätzliche IPs anbietet, ist nicht belegt und vorher zu klären. Die Reserve der VMs (Host braucht selbst etwa 2 Kerne und 4 GB) ist bei 16 Kernen knapp, aber für diese Last ausreichend.
7. **Ein Dedicated als Datenbank-Host hängt am Pass.** Ohne aktiven Pass wird die Hardware nach 14 Tagen freigegeben und gelöscht. Backups bleiben bei pCloud.
8. **NetBird auf `docker01` bleibt Single Point of Failure.**

**Günstiger Ersatz bei Ausfall:** eine Streaming-Replica der Datenbank auf `docker01`.

Zeichnung: `docs/diagrams/zielbild-variante-c.drawio`.

### 7.4 Vergleich

| | 3 VPS (Basis) | Dedicated Ryzen 9950X | Variante C |
|---|---|---|---|
| Einmalig | ≈ 587 € (geschätzt) | ab 3.227,88 € | ≈ 4.345 € (geschätzt) |
| Laufend je 30 Tage | +5,00 € | +9,90 € | +14,90 € |
| 5 Jahre zusätzlich | ≈ 892 € | ≈ 3.832 € | ≈ 5.254 € |
| Hardwareausfall | trifft einen Host (wenn getrennte Hosts) | trifft alles | Cluster überlebt einen Node, Datenbank trifft es voll |
| CPU | geteilt, Steal gemessen unter 1 % | dediziert, 16 Kerne | Cluster geteilt, Datenbank dediziert (eigene VM) |
| Speicher | Ceph (Netzwerk), gemessen gut | lokales NVMe | `local-path` im Cluster, NVMe für Datenbanken |
| Dev und Prod getrennt | ja | ja | nein, ein Cluster |
| Komplexität | wie heute (Ansible, UFW, NetBird) | Proxmox, VyOS, Zonen, OpenTofu | Multi-Node-k3s, Proxmox auf dem Dedicated, Datenbank-Umzug |

---

## 8. Entscheidungen und offene Fragen

| # | Frage | Meine Empfehlung |
|---|---|---|
| 1 | VPS, Dedicated oder Variante C für Prod? | VPS (3 × Pulse), siehe Abschnitt 7.4 |
| 1a | Variante C: replizierter Speicher (Longhorn) oder bewusst `local-path`? | Nur relevant, wenn C gewählt wird. Ohne replizierten Speicher bringen drei Nodes für Vault, Harbor, Forgejo, Jenkins keinen Schutz |
| 2 | Wohin kommt die Infrastruktur (Argo CD, Vault, Harbor, Jenkins, Forgejo, Developer Portal)? | Eigene Management-VPS `mgmt01`, **nicht** auf Dev. Sonst hängt Prod an der Dev-VM (Secrets, Images, Deployments) |
| 3 | Wo liegt die Prod-Datenbank? | Vorerst `docker01`. Eigene VPS (`db-prod`, Forge) erst, wenn dort Probleme auftreten |
| 4 | Dev-Datenbanken und Keycloak liegen heute auf `docker01`. Bleibt das so? | Ja, solange `docker01` nicht umzieht |
| 5 | Öffentlicher Eingang für Prod? | DNS-Round-Robin auf alle drei Nodes, Gateway je Node |
| 6 | Flannel-Backend? | `wireguard-native` über öffentliche IPs, Control-Plane-Ports per UFW beschränken |
| 7 | Egress in Prod einschränken? | Ja: NetworkPolicy plus `Sidecar`/`REGISTRY_ONLY`, zuerst in Dev testen |
| 8 | Single Point of Failure NetBird auf `docker01`? | Bewusst akzeptieren oder zweiten NetBird-Standort planen |
| 9 | Pass-Pflicht und Lifetime-Regeln | Backups außerhalb von ZAP, Kundenbereich auf die Frist 31.12.2026 prüfen |

**Vor der Bestellung klären:**

1. Echte Lifetime-Preise der VPS-Pläne (Pulse, Core, Forge) im Shop.
2. Hosten die VPS auf getrennten Hosts?
3. Zusätzliche IPs, Traffic-Limit, MwSt.
4. Bei Dedicated: ECC, RAM- und NVMe-Aufpreis, geroutete IPs.
5. Docker-Ports (`8180`, `9000`, `9001`, `3552`, `8081`): Von außen erreichbar? (Abschnitt 3.5)

**Technisch noch zu tun (nichts davon ist umgesetzt):**

- Rolle `k3s`: Multi-Node-fähig machen (Node-Adresse je Node, stabiler Join-Punkt).
- UFW-Regeln der Prod-Nodes in `host_config` (Ansible).
- NetworkPolicies und `Sidecar`-Ressourcen, zuerst in Dev.
- Prod-Cluster in `kubernetes/` anbinden (neue Domain nach dem Muster in `docs/kubernetes.md`).

**Hinweise zu Dokumenten im Repo:**

- `docs/diagrams/proxmox-zielbild.html` und `proxmox-ha.html` sind frühere Entwürfe und weichen ab (zum Beispiel enthalten sie `gs01` und IP 3, die es im neuen Plan nicht mehr gibt).
- `docs/backups.md` zeichnet `vault-backup` auf dem Docker-Host, laut `kubernetes/infra/kubectl/kube-vault-backup.yaml` ist es aber ein CronJob in Kubernetes. Nicht geändert.

---

## 9. draw.io-Dateien und Quellen

Editierbar mit draw.io, in `docs/diagrams/`. Sie werden von Hand gepflegt und folgen den Mermaid-Diagrammen oben nicht automatisch.

| Datei | Inhalt |
|---|---|
| `dependencies.drawio` | Server, Anwendungen, Abhängigkeiten |
| `network-traffic.drawio` | Traffic von außen und zwischen den Servern |
| `kubernetes-traffic.drawio` | Traffic in, innerhalb und aus dem Cluster |
| `kubernetes-cluster-network.drawio` | Cluster-Netz: Node-, Pod- und Service-Netz, Flannel, Ports, heute und Prod |
| `kubernetes-egress.drawio` | Egress über Internet und NetBird |
| `zielbild-vps.drawio` | Zielbild als VPS-Variante mit Kosten |
| `zielbild-vps-mgmt01.drawio` | VPS-Variante mit `mgmt01` für die Infrastruktur, `k8sdev01` nur Dev, vier neue Colossus (16 Kerne, 64 GB) |
| `zielbild-dedicated.drawio` | Zielbild als Dedicated-Variante mit Kosten |
| `zielbild-variante-c.drawio` | Variante C: ein Cluster aus drei Colossus plus virtualisierter Dedicated 9950X (Proxmox, VMs `db01` und `gs01`) mit Kosten |

**Quellen (ZAP-Hosting, abgerufen im Dezember 2026):**

- [Dedicated Server Hosting](https://zap-hosting.com/en/dedicated-server-hosting)
- [Dedicated Server Hardware](https://zap-hosting.com/en/dedicated-server-hardware)
- [VPS Hosting](https://zap-hosting.com/en/vps-hosting/)
- [Root Server Hosting](https://zap-hosting.com/en/root-server-hosting/)
- [Rent or Lifetime](https://zap-hosting.com/en/help/articles/rent-or-lifetime)
- [Lifetime](https://zap-hosting.com/en/lifetime/)
- [Lifetime-Dedicated-Shop](https://zap-hosting.com/en/shop/dedicated?type=lifetime)
- [Terms](https://zap-hosting.com/en/terms)
- [webhosting.today: ZAP-Hosting Lifetime Servers Will Need a ZapX Pass](https://webhosting.today/2026/11/24/zap-hosting-reverses-course-lifetime-servers-will-need-a-zapx-pass/)
