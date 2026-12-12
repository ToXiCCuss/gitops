# Updates (Renovate)

Renovate (GitHub app, `renovate.json`) opens a pull request for every new version as soon as it is released (no minimum release age). It covers Helm charts and manifests of `kubernetes/`, images written as `image: <name>:<tag>@<digest>` in the inline Helm values of `kubernetes/*/helm/`, images of `docker/` and `k3s_version` in `ansible/roles/k3s/defaults/main.yml`.

| What | How it is merged | Then |
|---|---|---|
| Digest updates of every pinned image (Docker host, CronJobs, Alloy, Keycloak, Argo CD) | **Renovate itself**, weekdays 9:00-17:00 (Europe/Berlin); no CI check in front | Docker host deploys within the next timer run ([docker.md](docker.md#automatic-deploy)), Argo CD syncs Kubernetes images and charts (Keycloak restarts its single pod, the Argo CD images only reach the cluster with the next manual helm upgrade); failure via `DockerDeploy*` or backup alerts to Discord; rollback `git revert` |
| Everything else | by hand | merge to `master` is live in Argo CD (Kubernetes) or on the Docker host within minutes |
| k3s | PR only raises `k3s_version` | upgrade stays manual, dry run first ([ansible.md](ansible.md#k3s)); release candidates ignored |
| NetBird images | plain tags without digest (`netbird_rollback.sh` needs that); server, proxy, dashboard, Traefik and CrowdSec in one PR | merging changes nothing on the host, upgrade stays manual ([netbird.md](netbird.md#server)); check the validated Traefik/CrowdSec versions first |
| Istio (`istioctl`), Traefik bouncer plugin in `docker/netbird/docker-compose.yml` (`--experimental.plugins.bouncer.version`) | not tracked | by hand |

- Digest updates are merged for everything, patch updates are reviewed by hand, minor updates come as one grouped PR ("minor updates"; monitoring and netbird keep their own groups), major updates as single PRs
- The monitoring charts (kube-prometheus-stack, prometheus-operator-crds, Loki, Tempo, Alloy) come in one PR "monitoring", major updates included; compare the prometheus-operator appVersion of the first two before merging
- Renovate waits 3 days after a release (`minimumReleaseAge`) before it opens a PR for a new version; digest updates are exempt
