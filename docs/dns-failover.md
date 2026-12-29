# DNS failover

Takes the address of a dead node out of the public A records at Hetzner and puts it back later. Runs as one pod in the namespace `dns-failover` (`kubernetes/infra/dns-failover/`, Application `infra-dns-failover`).

| Item | Detail |
|---|---|
| Records | `*.cloud.rjst.de`, `rt-games.de`, `www.rt-games.de` (`RECORDS`). Not `vpn.rjst.de`: it belongs to the node of the NetBird server |
| Check | every 10 s HTTPS to every node address, host `node-health.cloud.rjst.de`, path `/healthz`. The public gateway answers itself, so a broken app does not count as a broken node |
| Thresholds | out after 2 failed checks, back after 3 good ones |
| Time | up to about 2 minutes until a dead address is gone: two failed checks with their timeouts, the records one after the other, the name servers of Hetzner, 60 s TTL. About 3.5 minutes if the pod ran on the dead node (calculated) |
| Token | Vault `argocd/hetzner`, key `token`, shared with cert-manager. After a replacement restart the pod, it reads the token only at the start. 3600 requests per hour are allowed per project, the job uses 1080 |

## Safety

- Changes only while a **majority** of the nodes passes. When most checks fail, the pod is more likely cut off itself
- At most one address is removed per record and run. Only addresses of `NODE_ADDRESSES` are added, others in a record stay
- The job never creates or deletes a record
- A problem with one zone does not stop the other
- One pod only (`Recreate`), two would work against each other. It leaves a dead node after 20 s

## Change

- **New public address of a node:** `NODE_ADDRESSES` in `dns-failover.yaml`, together with `public_address` ([ansible.md](ansible.md#network-between-the-nodes)) and the NetworkPolicy of the builds
- **New record:** create it at Hetzner with all three addresses and TTL 60 first, then add `<zone>/<name>` to `RECORDS`. A record that does not exist makes every run fail

## Check

```bash
kubectl -n dns-failover logs deploy/dns-failover
curl --resolve node-health.cloud.rjst.de:443:<address of the node> https://node-health.cloud.rjst.de/healthz
```

Dashboard **Status** (folder Infrastructure), last row: healthy nodes, addresses per record, last run and the history of every node.

Alerts to Discord: `DnsFailoverAddressRemoved`, `DnsFailoverStalled` (no complete run for 5 min), `DnsFailoverNoMajority` (critical), `DnsFailoverDegraded` (30 min with fewer than three addresses).

Tests: `python -m unittest` in the folder of the job, the alerts with `tests/monitoring/alerts-test.sh`.
