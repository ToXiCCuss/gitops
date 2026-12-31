# Valheim

Public game server `valheim.rjst.de`, reached over the Internet without NetBird. It is in the server list of the game (name `RJST Valheim`) and needs a password. Why it is built like this: [concept](concepts/valheim-server.md).

| Part | Where |
|---|---|
| Server, world name, volumes | `kubernetes/games/kubectl/kube-valheim.yaml`, namespace `valheim`, one pod on `nodecw01` |
| Password | Vault `argocd/valheim#server_password` |
| Ports | 2456/udp (game) and 2457/udp (server list) directly to the pod: UFW in `host_config`, panel of the hoster ([ansible.md](ansible.md#firewall-of-the-hoster)) |
| DNS | A record `valheim.rjst.de` to `nodecw01` only, by hand at Hetzner. The DNS failover does not touch it |
| Network | `kube-valheim-network-policy.yaml`: the server reaches DNS and the Internet, nothing in the cluster |
| Files for other people | SFTP through NetBird, [below](#files-over-sftp) |
| Backup | [backup-services.md](backup-services.md#valheim-backup) |

- The pod is always `valheim-0`. A pod that never gets ready blocks later changes from Git: after the correction delete it by hand
- The image is pinned, the game is not: the server updates it every 15 minutes while nobody plays, because clients can only join the same version
- A stop saves the world and takes up to 150 seconds
- `nodecw01` is down: the server is gone until the node is back. Its address is known to all players, so a flood of packets against the game also hits the node
- New password: change it in Vault, Hard Refresh of `secrets`, restart the pod

## Configuration

Settings are variables of the StatefulSet in `kube-valheim.yaml`. A merge restarts the server, which saves the world first.

| Setting | Variable |
|---|---|
| Name in the server list | `SERVER_NAME` |
| Admins, bans, allowed players | `ADMINLIST_IDS`, `BANNEDLIST_IDS`, `PERMITTEDLIST_IDS`: SteamID64 numbers, separated by spaces. A variable that is set overwrites the file of the same name (`adminlist.txt`, ...) |
| Rules of the world | `SERVER_ARGS`, for example `-modifier combat hard -modifier raids less` |
| Mods | `BEPINEX: "true"`, the files are in `/config/bepinex` |

Everything else is a file in the volume `/config`: `worlds_local` (the world), `backups` (hourly copies), the lists, `bepinex`.

## Files over SFTP

For people without access to the cluster: `kube-valheim-sftp.yaml`, an own pod with an own user per person. Only through NetBird, only with an SSH key, only the folder `/config`. No shell; the pod itself connects to nothing. Tested by `tests/valheim/sftp-test.sh`.

**Once, in the dashboard of NetBird** (the operator creates the groups `valheim-sftp` and `valheim-editors` after the merge):

1. Policy `valheim-editors` -> `valheim-sftp`, TCP 22, one-way. The group must not be in any other policy
2. `DNS > Zones`, zone `nb.pcloud.rjst.de`: add `valheim-editors` to the distribution groups. They then see the names in this zone, but reach only the one address

**Per person:**

1. Create the user in NetBird with the auto-assigned group `valheim-editors`, and **not** `k8s-users`, which reaches every app and the nodes
2. The person creates a key (`ssh-keygen -t ed25519`) and sends the file that ends with `.pub`, never the other one
3. Add a line to `SFTP_USERS` in `kube-valheim-sftp.yaml` and merge. Only the SFTP pod restarts, not the game:

   ```yaml
   - name: SFTP_USERS
     value: |
       anna ssh-ed25519 AAAA... anna@laptop
       ben ssh-ed25519 AAAA... ben@pc
   ```

4. In WinSCP or FileZilla: SFTP, host `valheim-sftp.valheim.nb.pcloud.rjst.de`, port 22, the name from the line, the private key

Remove a person: delete the line, and the user in NetBird.

- Changed lists and mods take effect after a restart. Nobody can do that over SFTP: it happens daily at 05:10 UTC if nobody plays, or with `kubectl --context nodecw -n valheim delete pod valheim-0`
- Never replace the world while the server runs, it writes its own state over it: [Back to an older state](#back-to-an-older-state)
- Whoever writes here can delete the world with its hourly copies; the nightly backup is out of reach. With mods they can also run code in the pod of the game, which reaches nothing in the cluster
- You do not need it yourself: SFTP to `root@nodecw01.rjst.internal`, folder `/var/lib/rancher/k3s/storage/pvc-<id>_valheim_valheim-config`

## Setup

The commands are for PowerShell. Do steps 3 to 6 in one go and not around 05:00, 11:00, 17:00 or 23:00 UTC: between them the offsite sync refuses to run, because a declared repository does not exist yet.

1. **Before the merge:** `scripts/vault/Generate-Secrets.ps1 -Mount argocd` creates the password of the players and of the restic repository. Put the restic password into the password manager. Without these values the whole Application `secrets` cannot render
2. A record, ports in the panel of the hoster, UFW with Ansible (`--limit nodecw01 --tags firewall`, dry run first)
3. Merge, then create the bucket and its keys. Until the refresh `secrets` shows an error and keeps its state:

   ```powershell
   kubectl --context nodecw -n storage create job --from=cronjob/rustfs-setup rustfs-setup-valheim
   kubectl --context nodecw -n storage wait --for=condition=complete job/rustfs-setup-valheim --timeout=300s
   kubectl --context nodecw -n argocd annotate app secrets argocd.argoproj.io/refresh=hard --overwrite
   ```

4. Start the domain, once `kubectl --context nodecw -n valheim get secret` lists `valheim` and `valheim-backup`:

   ```powershell
   kubectl --context nodecw apply -f kubernetes/kube-app-games.yaml
   ```

5. Create the restic repository:

   ```powershell
   @'
   apiVersion: v1
   kind: Pod
   metadata: {name: restic-init, namespace: valheim, labels: {app: valheim-backup}}
   spec:
     restartPolicy: Never
     containers:
       - name: restic
         image: restic/restic:0.19.1
         # The network policies learn the address of a new pod a few seconds after its start
         command: [sh, -c, "for attempt in 1 2 3 4 5 6; do sleep 5; restic init && exit 0; done; exit 1"]
         env: [{name: RESTIC_REPOSITORY, value: "s3:http://rustfs.storage.svc.cluster.local:9000/valheim/restic"}]
         envFrom: [{secretRef: {name: valheim-backup}}]
   '@ | kubectl --context nodecw create -f -
   kubectl --context nodecw -n valheim logs -f restic-init      # "created restic repository"
   kubectl --context nodecw -n valheim delete pod restic-init
   ```

6. [Copy the world](#copy-a-world-in). The pod waits for it in the init container `wait-for-world`; the alert `PodNotReady` comes after 15 minutes
7. Join, then run the backup once: `kubectl --context nodecw -n valheim create job --from=cronjob/valheim-backup valheim-backup-now`. It needs a copy that the server made after the world was converted, at the latest at minute 5 of the nexkubectl --context nodecw -n valheim delete pod restic-initt hour

## Copy a world in

**Keep the original.** A world from before Valheim 1.0 (`<name>.db` and `<name>.fwl`) is converted at the first start, and there is no way back.

- The name must match `WORLD_NAME` in `kube-valheim.yaml` (`world1`): the file name without its extension, or the name of the directory of a 1.0 world
- On a PC the worlds are in `%USERPROFILE%\AppData\LocalLow\IronGate\Valheim\worlds_local`

Put the two files, or the whole directory of a 1.0 world, into an empty folder `incoming` outside of this repository. Run this in the folder that holds `incoming`. `kubectl cp` does not understand paths with a drive letter:

```powershell
kubectl --context nodecw -n valheim cp incoming valheim-0:/config/incoming -c wait-for-world
kubectl --context nodecw -n valheim exec valheim-0 -c wait-for-world -- ls -lR /config/incoming     # compare with the original
kubectl --context nodecw -n valheim exec valheim-0 -c wait-for-world -- mv /config/incoming /config/worlds_local
kubectl --context nodecw -n valheim logs -f valheim-0 -c valheim
```

The server only finds the world after the `mv`, so an incomplete copy is never loaded. The first start also downloads the game.

## Back to an older state

1. Stop the server: `replicas: 0` in `kube-valheim.yaml` with a commit
2. Start a pod with the volume and the keys of the backup:

   ```powershell
   @'
   apiVersion: v1
   kind: Pod
   metadata: {name: restore, namespace: valheim, labels: {app: valheim-backup}}
   spec:
     containers:
       - name: restic
         image: restic/restic:0.19.1
         command: [sleep, "7200"]
         env: [{name: RESTIC_REPOSITORY, value: "s3:http://rustfs.storage.svc.cluster.local:9000/valheim/restic"}]
         envFrom: [{secretRef: {name: valheim-backup}}]
         volumeMounts: [{name: config, mountPath: /config}]
     volumes: [{name: config, persistentVolumeClaim: {claimName: valheim-config}}]
   '@ | kubectl --context nodecw create -f -
   kubectl --context nodecw -n valheim exec restore -- restic snapshots
   ```

3. Move the current world away and load the snapshot (`latest` or an id). The hourly copies of the last 3 days are in `/config/backups` and can be copied instead:

   ```powershell
   kubectl --context nodecw -n valheim exec restore -- mv /config/worlds_local /config/worlds_before_restore
   kubectl --context nodecw -n valheim exec restore -- restic restore latest --target /config/worlds_local/world1
   kubectl --context nodecw -n valheim delete pod restore
   ```

4. `replicas: 1` with a commit. When the world is right, delete `/config/worlds_before_restore`

On a new, empty volume there is nothing to move away; the server waits, so `replicas` can stay.
