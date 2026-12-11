# Updates (Renovate)

Renovate (GitHub app, `renovate.json`) opens a pull request for every new version as soon as it is released (no minimum release age). It covers Helm charts and manifests of `kubernetes/`, images written as `image: <name>:<tag>@<digest>` in the inline Helm values of `kubernetes/*/helm/`, images of `docker/` and `k3s_version` in `ansible/roles/k3s/defaults/main.yml`.

| What | How it is merged | Then |
|---|---|---|
| Digest updates of every pinned image (rebuilds of the same tag), plus patch updates of `gcr.io/cadvisor/cadvisor`, `rclone/rclone` in `docker/` and `alpine` in `docker/`, the CronJobs of `kubernetes/` and the GeoIP init container of Alloy | **Renovate itself**, weekdays 9:00-17:00 (Europe/Berlin); no CI check in front | Docker host deploys within the next timer run ([docker.md](docker.md#automatic-deploy)), Argo CD syncs Kubernetes images (Keycloak restarts its single pod, the Argo CD images only reach the cluster with the next manual helm upgrade); failure via `DockerDeploy*` or backup alerts to Discord; rollback `git revert` |
| Everything else | by hand | merge to `master` is live in Argo CD (Kubernetes) or on the Docker host within minutes |
| k3s | PR only raises `k3s_version` | upgrade stays manual, dry run first ([ansible.md](ansible.md#k3s)); release candidates ignored |
| NetBird images | plain tags without digest (`netbird_rollback.sh` needs that); server, proxy, dashboard in one PR | merging changes nothing on the host, upgrade stays manual ([netbird.md](netbird.md#server)); check the validated Traefik/CrowdSec versions first |
| Istio (`istioctl`), Traefik bouncer plugin in `docker/netbird/docker-compose.yml` (`--experimental.plugins.bouncer.version`) | not tracked | by hand |

- Digest updates are merged for every image, patch updates only for the images listed in `packageRules` of `renovate.json`: add a new patch auto-merge image on purpose, tag, minor and major updates are never merged by default
