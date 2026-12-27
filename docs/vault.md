# Vault

Vault runs in the cluster (`kubernetes/kube-vault.yaml`, deployed standalone before anything else). All runtime secrets live here; nothing secret is in Git.

```mermaid
flowchart LR
  subgraph cluster["Kubernetes (k8sdev01)"]
    vault[("Vault")]
    avp["Argo CD + AVP plugin"] -->|"k8s auth, role argocd, reads argocd/"| vault
    runner["Forgejo Actions jobs"] -->|"k8s auth, role ci, reads jenkins/"| vault
    vco["Vault Config Operator"] -->|"k8s auth, role vault-config"| vault
    unsealer["vault-unsealer"] -->|unseal| vault
  end
  git[("Git: kube-vault-config*.yaml")] -->|policies, roles, AppRoles| vco
  avp --> secrets["K8s Secrets (app secrets)"]
  subgraph docker01["docker01"]
    deploy["deploy.sh"] -->|"AppRole docker01, reads docker/"| vault
    scripts["DB scripts"] -->|"AppRole dbadmin, writes databases/"| vault
    backup["vault-backup"] -->|"periodic token, snapshot"| vault
  end
  user["You"] -->|"Keycloak OIDC (admin, developer)"| vault
```

| Engine | Content | Reader |
|---|---|---|
| `argocd` | secrets of the Kubernetes apps (`argocd/data/<app>`) | Argo CD AVP plugin |
| `jenkins`, `dev`, `prod` | pipeline and Spring app secrets | Forgejo Actions, Spring apps |
| `docker` | secrets of Docker projects (`docker/<project>`) and S3 keys (`docker/s3/<identity>`) | `deploy.sh` (AppRole `docker01`) |
| `databases` | DB passwords (`databases/<dbms>/<user>`) | write-only for the host (AppRole `dbadmin`) |

The AVP plugin (`avp-helm`/`avp`) reads at sync time: a missing path makes that Application fail to render, so populate Vault **before** the `secrets` app is applied. No script is needed, only the `vault` CLI and `kubectl`. On a fresh setup reach Vault by port-forward (`kubectl port-forward -n vault svc/vault 8200:8200`, `export VAULT_ADDR=http://127.0.0.1:8200`); later `https://vault.pcloud.rjst.de` works over NetBird.

## Initialize (fresh Vault only)

```bash
vault operator init -key-shares=5 -key-threshold=3
```

- Prints five unseal keys and the root token **once**: copy into the password manager
- Unseal with three keys (`vault operator unseal` three times), then `scripts/vault/vault_restore.sh --finish`: it connects the Kubernetes login below and creates the Secret `vault-unsealer-config` with all five keys. They cannot come from Vault itself, and `vault-unsealer` reads them only when it starts

Then `vault login` with the root token.

## Restore into the cluster

Fills an empty Vault from the newest snapshot. Tested by `tests/vault/restore-test.sh`. On a node as root, with `restic`, `rclone`, `jq` and `/root/.config/rclone/rclone.conf` with the remote `pCloud`:

```bash
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
RESTIC_REPOSITORY=rclone:pCloud:<folder>/vault/raft scripts/vault/vault_restore.sh
```

- `kube-vault.yaml` is applied with **one** member (`replicas: 1`) and never initialised. A second run refuses
- It asks for the restic password, the five unseal keys and the root token of the backed-up Vault, without echo
- A mistyped key: run it again with `--finish`, the data is already there
- It stopped before the snapshot was loaded: delete the PVC `data-vault-0` and the pod `vault-0`, then start again
- Afterwards delete `rclone.conf` from the node. Then come `vault-unsealer` and three members (`replicas: 3`), they join and are unsealed by themselves

## KV engines and Kubernetes auth

```bash
for engine in argocd jenkins dev prod; do vault secrets enable -path=$engine -version=2 kv; done
```

`docker`, `databases` and the AppRole method: [AppRole logins](#approle-logins-of-the-hosts). Kubernetes auth lets workloads log in with their ServiceAccount: `vault auth enable kubernetes`, the configuration comes from `vault_restore.sh --finish`.

- Vault checks a token with its own ServiceAccount (`disable_local_ca_jwt=false`), which the chart allows with `system:auth-delegator`. So the configuration names no token and no CA of a cluster, and a restored snapshot works in another cluster
- Vault reaches the API server via `https://kubernetes.default.svc:443`, not your kubeconfig address, so a new server IP does not break the login

**Role `argocd` is critical:** Argo CD's AVP plugin logs in through it (`AVP_AUTH_TYPE=k8s`), so nothing using AVP renders without it, **including the Vault Config Operator** that would otherwise create it. On a fresh Vault create this one policy and role by hand (the operator takes them over with the same values):

```bash
vault policy write argocd - <<'EOF'
path "argocd/data/*" {
  capabilities = ["read"]
}
EOF
vault write auth/kubernetes/role/argocd bound_service_account_names=argocd-repo-server bound_service_account_namespaces=argocd policies=argocd ttl=24h audience=https://kubernetes.default.svc.cluster.local
```

- The jobs of Forgejo Actions read `jenkins/data/jenkins` via role `ci` with the token of the job pod (ServiceAccounts `pipeline` and `helm-deployer` in `forgejo-runner`; helm needs no kubeconfig). Engine and policy keep the name `jenkins` from the time before Forgejo Actions: **do not delete them**
- Spring apps do not read Vault at runtime yet (Vault Agent / Spring Cloud Vault is a later step, app by app)

## Secrets

Random values are created by one script for **all** KV engines (`argocd`, `docker`, `dev`, `prod`): `scripts/vault/Generate-Secrets.ps1` (Windows PowerShell 5.1 or 7 and the Vault CLI on your PC) creates every key of `scripts/vault/generated-secrets.txt` that does not exist yet and never changes one that does. A random value has the given length and consists of A-Z, a-z and 0-9, each kind at least once (the same format as `openssl rand -base64 96 | tr -dc 'A-Za-z0-9' | head -c 64`). Some keys have to hold the same value in two places (the OIDC client secrets of Keycloak and of the app, the restic passwords): a line `=<mount>/<secret>#<key>` copies the value of the other key when its own key is missing.

Log in with your own Keycloak login first (the root token is refused), then run it; `-DryRun` shows what would be created, `-Mount argocd|docker|dev|prod` limits it to one engine. `argocd` and `docker` need the role `admin`, `dev` and `prod` only the role `developer`:

```powershell
$env:VAULT_ADDR = 'https://vault.pcloud.rjst.de'
vault login -method=oidc role=default
.\scripts\vault\Generate-Secrets.ps1 -DryRun
.\scripts\vault\Generate-Secrets.ps1
```

The values come from the random number generator of the system, go to Vault through the standard input of the vault process (the script keeps a byte order mark of a UTF-8 console out of them) and are never printed. The list holds only random values: what has to match reality is typed (see below), database logins come from `db_create.sh`, S3 keys from `setup-rustfs.sh`, the values of the NetBird installer from the installer. **Never replace `security.secret_key` of Forgejo** (it encrypts the database; the script never changes an existing key). A new app adds its lines to the list and runs the script again; a pod reads its secrets at start, so restart it after a change. The server has no Vault CLI and no browser for the login, so the script runs on your PC.

### Sync with KeePassXC

`scripts/vault/Sync-VaultToKeePassXC.ps1` keeps a group of a KeePassXC database in step with the KV secrets, in **both directions** (Windows PowerShell 5.1 or 7, the Vault CLI and `keepassxc-cli` of KeePassXC on your PC). Every key is one entry: group `Vault/<mount>/<secret>`, title = key, password = value. The first run loads everything from Vault; after that you can create a new entry in KeePassXC and the next run creates the key in Vault, or change a value on either side.

```powershell
$env:VAULT_ADDR = 'https://vault.pcloud.rjst.de'
vault login -method=oidc role=default
.\scripts\vault\Sync-VaultToKeePassXC.ps1 -Database C:\path\secrets.kdbx -DryRun
.\scripts\vault\Sync-VaultToKeePassXC.ps1 -Database C:\path\secrets.kdbx            # asks for the master password
.\scripts\vault\Sync-VaultToKeePassXC.ps1 -Database C:\path\secrets.kdbx -YubiKeySlot 2 -KeyFile C:\path\key.keyx
```

**First run.** Copy the `.kdbx` first, then `-DryRun`, then `-Direction ToKeePass` (it only reads Vault). If your YubiKey slot asks for a touch, every write is one touch (about one per entry plus one per new group): create the database with a master password only, load it, and add the YubiKey afterwards in KeePassXC (Database security). `-Group` names another top group than `Vault`.

**A new secret in KeePassXC (KeePassXC to Vault).**

1. Below the group `Vault`, take the group of the mount (`dev`, `prod`, `argocd`, `docker`; it must be a KV v2 mount that exists in Vault) and create a group for the secret in it. Nested groups are a nested path: `Vault/dev/my-service` is the secret `dev/my-service`.
2. In that group create one entry per key: **title = the key, password = the value**, notes empty. Names use `A-Z a-z 0-9 . _ -`. A value with several lines cannot be typed into the password field: create such a key in Vault, the sync copies it to KeePassXC (with `-MultilineInNotes`, see below).
3. Run the sync with `-DryRun`: the plan lists `KeePassXC -> Vault: new key`. Without `-DryRun` it asks, writes the secret in one step and puts the line `vault-sync version=<n>` into the notes of the entries.

What surprises people:

- **Deleting an entry in KeePassXC does not delete the key in Vault.** The next run creates the entry again. To delete a key, delete it in Vault by hand; the sync reports it as gone and `-Prune` moves the entry to the recycle bin.
- **A moved or renamed entry (group or title) is another key.** The old entry comes back from Vault, and the moved one is reported as "gone in Vault", because its notes still carry the marker. To push it as a new key, delete the line `vault-sync version=...` from its notes.
- **Leave the marker line alone** otherwise. Without it an entry counts as new, and one that differs from Vault is a conflict.

| Topic | Detail |
|---|---|
| Who wins | each entry has the line `vault-sync version=<n>` in its notes (the version of the secret at the last sync). If only one side changed since then, that side is copied; if both changed it is a **conflict**: reported, nothing written, exit code 2. `-OnConflict Vault` or `KeePass` picks a side |
| Never deleted from Vault | a key that is gone in Vault is only reported; `-Prune` moves its entry to the recycle bin of the database. KeePassXC keeps old values in the history of the entry |
| Writes to Vault | one write per secret with a check of its version (`-cas`), a changed secret is not overwritten. The script asks before it writes to Vault (`-Yes` skips it), `-DryRun` writes nothing, `-Direction ToKeePass` or `ToVault` limits it to one way |
| New secrets | the group of the entry names the secret: `Vault/dev/my-service` + title `token` creates `dev/my-service`, key `token`. Mounts must exist; names are `A-Z a-z 0-9 . _ -` |
| Login | your own token, the root token is refused. Reading needs read and list, pushing needs create and update in the mount (role `admin` for `argocd` and `docker`, `developer` for `dev` and `prod`). Without the right to list mounts it uses `argocd, docker, dev, prod, databases` (`-Mount` names them) |
| Master password, key file, YubiKey | master password asked for (or `-MasterPassword` as SecureString), `-KeyFile`, `-YubiKeySlot 2` (or `2:<serial>`) for challenge-response. Every change is one call of `keepassxc-cli`: with a slot that needs a touch you touch the key for each one. The first run (all entries new) therefore takes a while; reading is one call. Lock or close the database in the KeePassXC window while it runs. If three changes in a row fail (a YubiKey that was not touched in time, a database that is locked or read-only), the run stops with the message of `keepassxc-cli`; what is done stays and the next run picks up the rest |
| Secrets stay off disk | values go to `keepassxc-cli` and `vault` through standard input, never the command line, and are never printed or written to a file. The database is read in memory (one XML export). Make a copy of the `.kdbx` before the first run |
| Values with line breaks | a PEM key, for example. `keepassxc-cli` reads one line for a password and takes notes only as a command line argument, so without `-MultilineInNotes` such a key is reported and skipped. **With `-MultilineInNotes` the value goes to the Notes field of its entry** (password empty; first line `vault-sync version=<n> value=notes`, then the value) and is synced in both directions like any other key; line endings are kept as LF and a final line break is not compared. Price: during the one call of `keepassxc-cli` that writes such an entry, the value is part of that program's command line and readable by other programs of your user until the call ends (with a YubiKey: until you touched it). Use it on a PC you trust, and only for the few keys that need it |
| Not synced | keys that are not text, or whose name has other characters than `A-Z a-z 0-9 . _ -` |

Helpers for the manual blocks below (define once per shell):

| Helper | Does |
|---|---|
| `gen` | random alphanumeric string |
| `kv_set` | changes single keys, keeps others, creates the secret if missing (`vault kv patch` alone fails on a missing secret; `-cas=0` never overwrites) |

```bash
gen() { openssl rand -base64 300 | tr -dc "${2:-A-Za-z0-9}" | head -c "${1:-32}"; }
kv_set() { vault kv patch -method=rw "$@" 2>/dev/null || vault kv put -cas=0 "$@"; }
```

S3 keys of the RustFS identities: `sudo scripts/docker/setup-rustfs.sh` generates missing keys itself (an existing key is never changed) and copies the keys of an identity with `vaultCopy` into the secret of its app (e.g. `dev/er-launcher-service`), see [backup-services.md](backup-services.md#rustfs). By hand, on the Docker host or anywhere with the checkout and `jq`:

```bash
for name in $(jq -r '.identities[].name' docker/rustfs/identities.json); do
  vault kv get -mount=docker -field=access_key "s3/$name" >/dev/null 2>&1 && continue
  vault kv put -mount=docker -cas=0 "s3/$name" "access_key=$(gen 20 A-Z0-9)" "secret_key=$(gen 40)"
done
```

Forgejo backups need their S3 keys in the cluster; `restic-backup` needs the restic password of Forgejo for integrity checks. The AVP plugin may only read `argocd/` and the Docker host only `docker/`, so the values are copied (re-run after a change):

```bash
for app in forgejo; do
  kv_set -mount=argocd "$app" "backup.s3_access_key=$(vault kv get -mount=docker -field=access_key s3/$app)" "backup.s3_secret_key=$(vault kv get -mount=docker -field=secret_key s3/$app)"
done
kv_set -mount=docker restic-backup "RESTIC_PASSWORD_FORGEJO=$(vault kv get -mount=argocd -field=backup.restic_password forgejo)"
```

Values that must match reality are typed, never generated (`read -s` keeps them out of history and process list):

```bash
read -rsp 'Hetzner Cloud API token (DNS read/write): ' token; echo; kv_set -mount=argocd hetzner token="$token"
read -rsp 'NetBird Management API token: ' token; echo; kv_set -mount=argocd netbird api_key="$token"
```

Database logins come from `databases/postgresql.yaml` (the timer `postgresql-apply` runs `db_create`, which stores the owner's password in `databases/...`), so the database must be created first:

```bash
kv_set -mount=argocd forgejo database.username=forgejo_owner "database.password=$(vault kv get -mount=databases -field=password postgresql/forgejo_owner)"
kv_set -mount=argocd developer-portal database.username=developer_portal_owner "database.password=$(vault kv get -mount=databases -field=password postgresql/developer_portal_owner)"
```

| Vault path | Keys |
|---|---|
| `argocd/data/hetzner` | `token` (Hetzner Cloud API token, DNS read/write) |
| `argocd/data/netbird` | `api_key` (NetBird Management API token) |
| `argocd/data/prometheus` | `password` (Grafana admin), `oidc.client_secret` (Keycloak client `grafana`), `discord_webhook_url` (Alertmanager, see [backups.md](backups.md#backup-age-alerts)) |
| `argocd/data/argocd` | `oidc.client_secret` (client `argocd`) |
| `argocd/data/vault` | `oidc.client_secret` (client `vault`) |
| `argocd/data/forgejo` | `admin.password`, `oidc.client_secret`, `security.secret_key`, `security.internal_token`, `database.*`, `backup.*`, `runner.registration_token` (typed, see [apps.md](apps.md#actions)) |
| `argocd/data/developer-portal` | `oidc.client_secret`, `backend.secret`, `database.*`, `forgejo.token` and `github.token` (typed, see [apps.md](apps.md#developer-portal)) |
| `argocd/data/keycloak` | `database.username`, `database.password` (role `keycloak_owner`), `bootstrap_admin_password`, `config.username`, `config.password` (user of the realm master for the Job), `rustfs.client_secret` |
| `argocd/data/renovate` | `token` (access token `renovate` of the user `cicd`, typed, see [updates.md](updates.md#repositories-in-forgejo)) |
| `argocd/data/valkey` | `password` (user `default` of Valkey, the apps get the same value) |

## Vault Config Operator

The [vault-config-operator](https://github.com/redhat-cop/vault-config-operator) writes Vault configuration from resources in Git: `infra/helm/vault-config-operator.yaml` installs it, resources are in `infra/kubectl/kube-vault-config.yaml`. **Removing a resource from the file removes it in Vault.**

| In Git (operator) | By hand |
|---|---|
| policies + roles `argocd`, `spring_dev`, `spring_prod`; role `ci` with policy `jenkins`; AppRoles `docker01`, `dbadmin` with policies; policy `vault_snapshot`; Keycloak login (`kube-vault-config-oidc.yaml`) | KV engines and auth methods (removing one would delete everything below), the kubernetes auth config, on a fresh Vault policy + role `argocd`, `secret_id`s, tokens, every secret value |

Every resource names ServiceAccount `vault/vault-config` and Vault role `vault-config`. Create the role once, **before the first sync**, with an admin token inside the Vault pod (`kubectl -n vault exec -it vault-0 -- sh`, then `vault login`). The policy is as powerful as an admin (the operator may create policies):

```bash
vault policy write vault-config - <<'EOF'
path "sys/policies/acl" { capabilities = ["list"] }
path "sys/policies/acl/*" { capabilities = ["create", "read", "update", "delete", "list"] }
path "sys/mounts" { capabilities = ["read", "list"] }
path "sys/mounts/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "sys/auth" { capabilities = ["read", "list"] }
path "sys/auth/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "auth/+/config" { capabilities = ["create", "read", "update"] }
path "auth/+/role/*" { capabilities = ["create", "read", "update", "delete", "list"] }
path "identity/*" { capabilities = ["create", "read", "update", "delete", "list"] }
EOF
vault write auth/kubernetes/role/vault-config bound_service_account_names=vault-config bound_service_account_namespaces=vault policies=vault-config ttl=1h
```

## AppRole logins of the hosts

`docker01` logs in with AppRole `docker01` (reads `docker/data/*`, creates `docker/data/s3/*` and merges the S3 keys into the secrets named in `identities.json`; used by `deploy.sh` and `setup-rustfs.sh`), the DB scripts with `dbadmin` (writes `databases/data/*`). Policies and roles are in Git. By hand with an admin token (inside the Vault pod or any machine reaching Vault):

```bash
vault secrets enable -path=docker -version=2 kv
vault secrets enable -path=databases -version=2 kv
vault auth enable approle
```

Then on the Docker host as root. Roles: `docker01` (files `role_id`, `secret_id`) and `dbadmin` (files `databases_role_id`, `databases_secret_id`). The token is read without echo, files get mode 600, a new `secret_id` is created and older ones are destroyed afterwards:

```bash
read -rsp 'Vault token: ' VAULT_TOKEN; echo
export VAULT_ADDR=https://vault.pcloud.rjst.de
api() { printf 'X-Vault-Token: %s' "$VAULT_TOKEN" | curl -fsS -H @- "$@"; }
role=docker01; prefix=            # for dbadmin: role=dbadmin; prefix=databases_
base="$VAULT_ADDR/v1/auth/approle/role/$role"
install -d -m 700 /etc/gitops
api "$base/role-id" | jq -r .data.role_id | (umask 077; cat > "/etc/gitops/${prefix}role_id")
response=$(api -X POST "$base/secret-id")
jq -r .data.secret_id <<<"$response" | (umask 077; cat > "/etc/gitops/${prefix}secret_id")
keep=$(jq -r .data.secret_id_accessor <<<"$response")
for accessor in $(api "$base/secret-id?list=true" | jq -r '.data.keys[]'); do
  [ "$accessor" = "$keep" ] || api -X POST -d "{\"secret_id_accessor\":\"$accessor\"}" "$base/secret-id-accessor/destroy"
done
```

- If the old file is still in use, run the destroy loop only after the new one works (`sudo scripts/docker/deploy.sh --list` logs in); without the loop both `secret_id`s stay valid
- **Do not bind roles to an address** (`token_bound_cidrs`): Vault sees a pod address

## Login with Keycloak (OIDC)

Besides root token and Kubernetes login, Vault accepts a Keycloak login. Roles of client `vault` (`kubernetes/infra/kubectl/kube-keycloak-config.yaml`) are external groups with one policy each:

| Keycloak role | Policy | Rights |
|---|---|---|
| `admin` | `keycloak_admin` | everything |
| `developer` | `keycloak_developer` | read/write secrets in `dev/` and `prod/`, no delete |

A user without one of the roles is refused. Config in Git (`infra/kubectl/kube-vault-config-oidc.yaml`): client, role, policies, groups. **Not in Git:** the auth method and group aliases (removing the method would delete the login; an alias cannot be taken over once it exists). On a fresh Vault create them once with an admin token, the aliases only after the first sync (they need the groups):

```bash
vault auth enable -path=oidc oidc
for group in admin developer; do
  vault write identity/group-alias name=$group mount_accessor=$(vault read -field=accessor sys/auth/oidc) canonical_id=$(vault read -field=id identity/group/name/$group)
done
```

- Client secret `argocd/data/vault#oidc.client_secret` is generated; the Job `keycloak-config` reads it from there, nothing to copy
- Argo CD renders the secret as `vault/vault-oidc` (`kubernetes/secrets/vault-oidc.yaml`); the operator reads it there and needs no right on `argocd/data/vault`
- UI: method **OIDC**, type `default` into **Role** (empty gives "Invalid role"), or `vault login -method=oidc`. Give users the role `vault` in Keycloak (client roles)
- Vault reads Keycloak's discovery when the config is written and the pod needs `auth.pcloud.rjst.de` at login: on failure check cluster DNS first

## Backups

Vault is backed up by the CronJob `vault-backup` in namespace `vault`: periodic token with policy `vault_snapshot`, the restic repository lives on the RustFS of `docker01`, outside the cluster. See [backup-services.md](backup-services.md#vault-backup) and [backups.md](backups.md#vault).
