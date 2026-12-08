# Infrastructure overview

Servers, applications and what they depend on. Details per topic: [README](../README.md#docs).

An arrow `A --> B` means **A needs B**. Blue: login. Green: database. Grey dashed: backup. Black: other.

```mermaid
flowchart LR
  subgraph k8s["Server k8sdev01 (k3s)"]
    argocd["Argo CD"]
    jenkins["Jenkins"]
    harbor["Harbor"]
    forgejo["Forgejo"]
    portal["Developer Portal"]
    spring["Spring apps (dev, prod)"]
    grafana["Grafana"]
    prom["Prometheus, Alertmanager"]
    loki["Loki"]
    alloy["Alloy"]
    tempo["Tempo"]
    vault[("Vault")]
    valkey[("Valkey (no consumer yet)")]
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
    netbird["NetBird server"]
    cadvisor["cAdvisor"]
    valheim["Valheim"]
    pokelit["pokelit-bot"]
  end

  pcloud(["pCloud"])
  hetzner(["Hetzner DNS"])
  discord(["Discord"])

  %% login (links 0-8)
  argocd --> keycloak
  grafana --> keycloak
  harbor --> keycloak
  jenkins --> keycloak
  forgejo --> keycloak
  portal --> keycloak
  vault --> keycloak
  arcane --> keycloak
  rustfs --> keycloak

  %% database (links 9-12)
  harbor --> pg
  forgejo --> pg
  portal --> pg
  keycloak --> pg

  %% backup (links 13-21)
  vbackup -.-> vault
  vbackup -.-> rustfs
  fbackup -.-> forgejo
  fbackup -.-> rustfs
  restic -.-> pg
  restic -.-> maria
  restic -.-> rustfs
  offsite -.-> rustfs
  offsite -.-> pcloud

  %% other
  argocd -->|"secrets"| vault
  jenkins -->|"pushes images"| harbor
  jenkins -->|"deploys"| spring
  jenkins -->|"deploys"| portal
  spring -->|"images"| harbor
  portal -->|"image"| harbor
  grafana --> prom & loki & tempo
  alloy --> loki
  certm --> hetzner
  prom -->|"alerts"| discord

  linkStyle 0,1,2,3,4,5,6,7,8 stroke:#2563eb,stroke-width:2px
  linkStyle 9,10,11,12 stroke:#16a34a,stroke-width:2px
  linkStyle 13,14,15,16,17,18,19,20,21 stroke:#9ca3af
```

## Dependencies of every application

Not drawn, because almost everything has them:

- **NetBird server:** every internal app and both servers are reached through it.
- **Istio gateways:** the internal one for the platform apps, the public one for public Spring apps.
- **Argo CD and GitHub:** everything on `k8sdev01` except Argo CD itself, Istio and Vault's first install comes from Git through Argo CD (Spring apps and the Developer Portal through Jenkins).
- **Prometheus:** scrapes the apps and both servers (exporters, cAdvisor).

| Application | Server | Needs | Secrets from |
|---|---|---|---|
| Argo CD | k8sdev01 | GitHub, Vault, Keycloak | Vault |
| Vault | k8sdev01 | vault-unsealer; Keycloak (login of people) | - |
| cert-manager | k8sdev01 | Hetzner DNS | Vault |
| NetBird operator | k8sdev01 | NetBird server | Vault |
| Vault Config Operator, vault-unsealer | k8sdev01 | Vault | - |
| Jenkins | k8sdev01 | Keycloak, GitHub, Harbor | Vault |
| Harbor | k8sdev01 | PostgreSQL, Keycloak | Vault |
| Forgejo | k8sdev01 | PostgreSQL, Keycloak | Vault |
| Developer Portal | k8sdev01 | PostgreSQL, Keycloak, GitHub, Harbor, Jenkins (deploy) | Vault |
| Spring apps | k8sdev01 | Jenkins (deploy), Harbor | not managed here |
| Prometheus, Alertmanager | k8sdev01 | Discord | Vault |
| Grafana | k8sdev01 | Prometheus, Loki, Tempo, Keycloak | Vault |
| Loki, Tempo, Alloy | k8sdev01 | Alloy writes to Loki | - |
| Valkey | k8sdev01 | nothing, no consumer yet | Vault |
| vault-backup | k8sdev01 | Vault, RustFS | Vault |
| forgejo-backup | k8sdev01 | Forgejo, PostgreSQL, RustFS | Vault |
| PostgreSQL, MariaDB | docker01 | nothing (host services, Ansible) | passwords are written to Vault |
| Keycloak, keycloak-config | docker01 | PostgreSQL; keycloak-config needs Keycloak | Vault |
| RustFS | docker01 | Keycloak (login) | Vault |
| restic-backup | docker01 | PostgreSQL, MariaDB, RustFS | Vault |
| offsite-sync | docker01 | RustFS, pCloud | Vault |
| Arcane | docker01 | Docker socket, Keycloak | Vault |
| NetBird server | docker01 | nothing: starts without Vault | Vault, copied to the host at deploy |
| cAdvisor, Valheim | docker01 | nothing | - |
| pokelit-bot | docker01 | Docker Hub (private image) | Vault |

Docker projects get their secrets at deploy time, so a deploy needs Vault (and therefore `k8sdev01`).

## Network: traffic

How requests get in and between the servers. Thick arrows go through the NetBird tunnel (WireGuard).

```mermaid
flowchart LR
  user(["Internet users"])
  peer["Your devices (peers)"]

  subgraph d["docker01"]
    traefik["Traefik 80/443 + CrowdSec"]
    nbmgmt["NetBird management, signal, relay; STUN 3478/udp"]
    nbproxy["NetBird reverse proxy :8443, 51820/udp"]
    kc["Keycloak :8180"]
    arc["Arcane :3552"]
    s3["RustFS :9000 S3, :9001 console"]
    db["PostgreSQL :5432, MariaDB :3306"]
    exp["Exporters :9100 :9104 :9187, cAdvisor :8081"]
    val["Valheim 2456-2457/udp"]
  end

  subgraph k["k8sdev01"]
    pub["Istio public gateway, hostPort 80/443"]
    router["NetBird routing peer (pod)"]
    apiproxy["NetBird API proxy (pod)"]
    int["Istio internal gateway, ClusterIP 443"]
    apps["Platform apps"]
    spring["Spring apps"]
    api["Kubernetes API"]
    pods["Pods that call docker01"]
  end

  user -->|"HTTPS *.cloud.rjst.de, rjst.de"| pub
  pub --> spring
  user -->|"UDP"| val
  user -->|"proxy.rjst.de"| traefik
  traefik -->|"dashboard, API, relay"| nbmgmt
  traefik -->|"*.proxy.rjst.de, TLS passthrough"| nbproxy
  peer -->|"NetBird login and relay, *.proxy.rjst.de"| traefik
  nbproxy ==>|"auth."| kc
  nbproxy ==>|"arcane."| arc
  nbproxy ==>|"s3-admin."| s3
  peer ==>|"https://app.k8sdev.rjst.de"| router
  router --> int --> apps
  peer ==>|"kubectl"| apiproxy --> api
  pods ==>|"docker01.server.lan"| db
  pods ==>|":9000 backups"| s3
  apps ==>|"Prometheus scrape"| exp
  d ==>|"to vault.k8sdev.rjst.de"| router
```

## Network: address ranges

| Network | Range | Where | Used for |
|---|---|---|---|
| NetBird overlay | `100.x` (`k8sdev01`: `100.67.2.1`) | all peers | VPN, DNS zones `server.lan` and `k8sdev.rjst.de` |
| k3s node address | `10.254.0.1` (`dummy0`) | `k8sdev01` | `node-ip`, independent of the public IP |
| k3s pods | `10.42.0.0/16` | `k8sdev01` | flannel `wireguard-native` (`51820/udp`) |
| k3s services | `10.43.0.0/16` | `k8sdev01` | ClusterIP services |
| Docker `shared` | `172.28.0.0/24` | `docker01` | all single-container Compose projects |
| Docker `netbird` | `172.30.0.0/24` (Traefik `.10`) | `docker01` | NetBird server stack |
| NetBird client | `51821/udp` | both servers | direct (P2P) WireGuard connections |

The public IPs are not stored in Git; DNS records are set by hand at Hetzner.

## Network: DNS

| Name | Points to |
|---|---|
| `rjst.de`, `www.rjst.de`, `*.cloud.rjst.de` | public IP of `k8sdev01` |
| `proxy.rjst.de`, `*.proxy.rjst.de` | NetBird server on `docker01` |
| `<app>.k8sdev.rjst.de` | NetBird zone: CNAME to the app's internal gateway Service; inside the cluster rewritten by CoreDNS |
| `<host>.server.lan` | NetBird peer names; pods resolve them through CoreDNS |

## Network: firewall

- UFW on both servers denies incoming by default; there is no SSH rule, SSH goes through NetBird.
- `k8sdev01` allows `80`, `443`, `51821/udp` and the pod and service ranges.
- `docker01` allows `80`, `443`, `3478/udp`, `51820/udp`, `51821/udp`, Valheim, and `5432`, `3306`, `9000` from `172.16.0.0/12`.
- **Ports published by Docker bypass UFW:** `8180`, `9000`, `9001`, `3552` and `8081` listen on all interfaces. Whether they are reachable from the Internet depends on the hoster's cloud firewall, which is not in this repository.
- Which peer may reach what is set by NetBird policies in the dashboard (not in Git).

## Kubernetes: traffic

```mermaid
flowchart LR
  peer["Your devices (peers)"]
  inet(["Internet"])

  subgraph k["k8sdev01"]
    router["NetBird routing peer"]
    svc["Service gw-APP :443 (one per app, ns istio-internal)"]
    igw["Istio internal gateway, listener 8443-8453, TLS ends"]
    backend["App Service, plain HTTP"]
    pods["Other pods"]
    pub["Istio public gateway, hostPort 80/443, TLS ends"]
    spring["Spring apps (dev, prod) with sidecar"]
    proxy["NetBird API proxy"]
    api["Kubernetes API"]
  end

  peer ==>|"APP.k8sdev.rjst.de"| router --> svc --> igw --> backend
  pods -->|"same name, rewritten by CoreDNS"| svc
  inet -->|"HTTPS"| pub -->|"VirtualService, mTLS"| spring
  peer ==>|"kubectl"| proxy -->|"impersonates the user"| api
```

| App | Service in `istio-internal` | Gateway listener | Backend |
|---|---|---|---|
| Vault | `gw-vault` | 8443 | `vault.vault:8200` |
| Argo CD | `gw-argocd` | 8444 | `argocd-server.argocd:80` |
| Grafana | `gw-grafana` | 8445 | `grafana.prometheus:80` |
| Harbor | `gw-harbor` | 8446 | `harbor.harbor:80` |
| Jenkins | `gw-jenkins` | 8447 | `jenkins.jenkins:8080` |
| Developer Portal | `gw-developer-portal` | 8448 | `developer-portal.developer-portal:7007` |
| Prometheus | `gw-prometheus` | 8452 | `prometheus-prometheus.prometheus:9090` |
| Forgejo | `gw-forgejo` | 8453 | `forgejo-http.forgejo:3000` |

- Every internal listener accepts only its own host name.
- Sidecars are injected in `dev`, `prod` and `istio-internal` only, so traffic from the internal gateway to the platform apps is not mTLS.
- The public gateway allows only the hosts of its `AuthorizationPolicy`.

## draw.io files

Editable versions with more detail, open with draw.io. They are maintained by hand and do not follow changes of the Mermaid diagrams above.

| File | Content |
|---|---|
| [dependencies.drawio](diagrams/dependencies.drawio) | servers, applications, dependencies |
| [network-traffic.drawio](diagrams/network-traffic.drawio) | traffic from outside and between the servers |
| [kubernetes-traffic.drawio](diagrams/kubernetes-traffic.drawio) | traffic into, inside and out of the cluster |
| [kubernetes-cluster-network.drawio](diagrams/kubernetes-cluster-network.drawio) | cluster networking: node, pod and service networks, flannel, ports; today (one node) and prod (three nodes) |
| [kubernetes-egress.drawio](diagrams/kubernetes-egress.drawio) | where pods and nodes connect to the outside, via the Internet or via NetBird; today without any egress restriction |
| [zielbild-vps.drawio](diagrams/zielbild-vps.drawio), [zielbild-vps-mgmt01.drawio](diagrams/zielbild-vps-mgmt01.drawio), [zielbild-dedicated.drawio](diagrams/zielbild-dedicated.drawio), [zielbild-variante-c.drawio](diagrams/zielbild-variante-c.drawio) | the three target-picture variants with costs (next section) |

## Target picture and costs

Three variants, all draw.io, all with the existing Lifetime VPS `k8sdev01` (Colossus) and `docker01` (Forge) kept. Open points are listed in each diagram.

| Variant | File | One-time | Ongoing (additional, per 30 days) |
|---|---|---|---|
| VPS | [zielbild-vps.drawio](diagrams/zielbild-vps.drawio): 3 Prod nodes (Pulse), optional `mgmt01` and `db-prod`; [zielbild-vps-mgmt01.drawio](diagrams/zielbild-vps-mgmt01.drawio): with `mgmt01` for the platform apps and `k8sdev01` as dev only; 4 new Colossus (16 vCPU, 64 GB each), 2,234.76 EUR one-time (Colossus 558.69 EUR confirmed in the shop, incl. 19 % VAT), about 2,539 EUR over 5 years | about 587 EUR, with options about 1,016 EUR (estimated) | +5.00 EUR (ZapX Pass Pro instead of Plus) |
| Dedicated | [zielbild-dedicated.drawio](diagrams/zielbild-dedicated.drawio): one Ryzen 9 9950X with Proxmox, VyOS, 3 Prod node VMs | from 3,227.88 EUR | +9.90 EUR (Dedicated slot) |
| C | [zielbild-variante-c.drawio](diagrams/zielbild-variante-c.drawio): 2 new Colossus joined with `k8sdev01` into one 3-node k3s cluster, plus one Ryzen 9 9950X with Proxmox for databases (VM `db01`) and game servers (VM `gs01`); `docker01` stays | about 4,345 EUR (estimated) | +14.90 EUR (Dedicated slot, ZapX Pass Pro) |

- Variant C is about 30 times oversized for the measured load, keeps `local-path` volumes (stateful apps stay on `k8sdev01`), shares dev and prod in one cluster, and needs the node address of `k8sdev01` changed and the databases moved off `docker01`. Proxmox on the Dedicated is new to operate (VM backups, NAT of the game ports with one public IP); whether ZAP supports a Proxmox install and extra IPs is not confirmed.
- Confirmed in the shop (incl. 19 % VAT): Spark 63.69 EUR, Colossus 558.69 EUR, both exactly 11 times the monthly rent. The other plans (Pulse, Core, Reactor, Forge) are estimated with the same factor. Check the shop.
- Five years, additional to what exists: VPS about 892 EUR (1,321 EUR with options), Dedicated about 3,832 EUR, variant C about 5,254 EUR, Dedicated rented about 11,772 EUR.
- [proxmox-zielbild.html](diagrams/proxmox-zielbild.html) is the older draft and differs.
