# Concept: Valheim server in the cluster

Status: decided and built (2026-12-31), not live yet. Setup and operation: [valheim.md](../valheim.md). What is still open is under [Verify](#verify).

## Context

Valheim ran as a Docker container (LinuxGSM) until the move to three nodes and was dropped there ([k3s-three-nodes.md](k3s-three-nodes.md)). It comes back as an app of the cluster, with the old world. The old container peaked at about 1.8 GiB of memory.

## Goal

- Friends join over the internet without NetBird, with name and password
- The old world goes on
- The world survives the loss of the node, with at most one day lost
- A taken over game server reaches nothing else in the cluster

## Non-goals

- Crossplay, mods, several worlds
- High availability: a world belongs to exactly one process. If its node is down, so is the game

## Decisions

| Decision | Proposal | Reason |
|---|---|---|
| Domain | new domain `games`, namespace `valheim` | belongs to none of the others |
| Image | `ghcr.io/community-valheim-tools/valheim-server:1.4.1`, pinned with its digest | maintained, knows the world format of Valheim 1.0, stops cleanly and makes consistent copies |
| Game version | the container updates the game itself while nobody plays | clients update through Steam and can only join the same version. Git pins the image, not the game |
| Node | fixed on `nodecw01` | the world is on `local-path`; NetBird is on `nodecw02`, RustFS on `nodecw03` |
| Network | `hostPort` 2456 and 2457/udp | like STUN of NetBird: Istio does not route UDP, and there is no load balancer |
| Address | `valheim.rjst.de`, one A record to `nodecw01` | `*.cloud.rjst.de` points to all nodes, the DNS failover does not manage this record |
| Access | password from Vault, in the public server list (`SERVER_PUBLIC=true`) | friends find it by name or by address; without the password nobody joins |
| Files | SFTP in an own pod with SSH keys, only through NetBird with an own group | other people edit files without access to the cluster or the node |
| Resources | request 2 GiB, limit 6 GiB memory | more than twice the old peak |

## Design

### Pod

- StatefulSet with one replica: two servers must never write the same world, and it starts a pod only when the old one is gone
- Grace period of 150 s: the server saves the world when it stops, the image allows 120 s for that
- Two volumes: `/config` (world, its copies, admin list) with `Delete=false,Prune=false`, and `/opt/valheim` (the downloaded game, can be lost)
- An init container waits until the world `WORLD_NAME` exists in `/config/worlds_local`. Otherwise the server would silently create a new, empty world after the loss of a volume. The old world is copied in through this container
- No ServiceAccount token. The game runs as its own user (`PUID`/`PGID`), only the supervisor of the image starts as root

### Network

- In: 2456 and 2457/udp from everywhere, nothing else
- Out: DNS and the internet (Steam), not the pod, service and node networks
- The backup job has its own rule: DNS, RustFS and the package mirror
- Risk: the address of `nodecw01` is known to all players. A flood of packets against the game also hits the node, and only the hoster can stop it

### Backup

1. The image copies the world every hour to `/config/backups` and repeats the copy if the server saved in between. Copies are kept for 3 days
2. The CronJob `valheim-backup` stores the newest copy every night with restic in `valheim/restic` (14 daily, 8 weekly, 6 monthly). A copy older than about two hours or without a complete save is an error
3. The check of the repositories, the offsite sync to pCloud, the alerts and the backup dashboards include it like the others

Restore is by hand: fetch a snapshot and copy it in like the old world.

### The old world

- Up to version 1.0 a world is two files, `<name>.db` and `<name>.fwl`. The first start converts it to a directory, **and there is no way back**. The original stays untouched on the PC
- `WORLD_NAME` is the file name without its extension

## Verify

Proven locally (`tests/valheim/backup-test.sh`, `tests/valheim/sftp-test.sh`, `tests/network/policies-test.sh`): the server waits for its world, the backup and its restore, the SFTP access, the limits of the network. The game itself could not be downloaded in the local Docker, so these are checked at the first start in the cluster, while the original of the world stays on the PC:

- The old world converts and loads
- The server appears in the list and friends can join
- A deleted pod saves the world before it ends
- A restored snapshot loads
- A device in the group `valheim-editors` reaches the SFTP by its name, and nothing else

## Rollback

`git revert` stops the server. The volume with the world, the bucket and its offsite copy stay.
