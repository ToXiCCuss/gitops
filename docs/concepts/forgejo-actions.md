# Concept: Forgejo Actions instead of Jenkins

Status: decided (2026-12-22), step 1 of the [migration](#migration) is prepared on the branch `feature/forgejo-actions`. Nothing runs in the cluster yet. The core was tried locally (see [Local test](#local-test)); everything still marked **verify** must be proven in the pilot before it is relied on.

## Context

- Jenkins (`kubernetes/cicd/helm/jenkins.yaml`) builds and deploys the own applications. The logic is the Groovy library `cicd-library`: about 3,700 lines, of which roughly 85 shell calls do the work and the rest is the engine around them.
- Each build runs in its own pod with one container per tool. Vault login, `helm upgrade` and Testcontainers all use the ServiceAccount token of that pod.
- The source code is on GitHub (`RJST-DEVELOP`). Forgejo 15 LTS (`kubernetes/cicd/helm/forgejo.yaml`) is only the package registry, Actions is off.

## Goal

- Forgejo hosts the code of `RJST-DEVELOP` and runs its pipelines, GitHub keeps an automatic copy of the code; Jenkins, its GitHub App, Keycloak client and plugins are gone
- Same security level as today: one fresh pod per job, no Docker-in-Docker, no privileged pods, only deploying jobs get the `helm-deployer` token
- Same behavior for the applications: branches, versions, image names, chart and values stay as they are

## Non-goals

- Moving `gitops` and `gitops-prod`: they stay on GitHub. Argo CD would otherwise need Forgejo to repair Forgejo
- Deploying the Spring applications with Argo CD
- Porting pipelines nobody uses (see [Consumers](#consumers))
- Changing the build itself (Buildpacks, BuildKit, kubedock stay)

## Decisions

| Decision | Proposal | Reason |
|---|---|---|
| Code hosting | repositories of `RJST-DEVELOP` move to the Forgejo organization `RJST` | Actions needs the repository and its events in Forgejo |
| GitHub | stays as backup: Forgejo pushes every repository there (push mirror), in this direction only | the code survives the loss of the server and the way back stays short |
| Runner | one ephemeral pod per job: `forgejo-runner one-job`, label type `host`, started by a KEDA `ScaledJob` | the runner has no Kubernetes backend, and `host` in a long-lived pod has no isolation between jobs |
| Tools | one image per runner label instead of one container per tool | a `host` job runs in exactly one container |
| Library | `cicd-library` keeps its name and holds reusable workflows, composite actions and shell scripts | the applications keep one short file, like the Jenkinsfile today |
| Secrets | Vault login with the ServiceAccount token, as today | no second place for secrets |
| Timing | before the new HA cluster is set up | `gitops-prod` then never gets a Jenkins; it is planned there as a fresh installation anyway |

### Runner variants considered

| Variant | Verdict |
|---|---|
| Ephemeral `host` pod per job (KEDA) | **chosen**: closest to the pod per build of Jenkins |
| Long-lived `host` runner | rejected: every job could read the `helm-deployer` token or manipulate the next job. The Forgejo documentation: "There is no isolation at all" |
| `docker` runner with Docker-in-Docker | rejected: needs a privileged pod |
| `docker` runner on `docker01` | rejected: no ServiceAccount token for Vault and Helm, and builds next to PostgreSQL and NetBird |
| Kubernetes backend as plugin | not chosen: runner 13.1 has an experimental plugin interface without stability guarantee, the plugins for Kubernetes are third-party projects (`runner-k8s-plugin` has one maintainer). A backend in the runner itself was rejected upstream in August 2026 |

## Design per area

### Forgejo

`kubernetes/cicd/helm/forgejo.yaml`:

- `actions.ENABLED: true`, logs are kept for 60 days and artifacts for 3: both land on the 10 Gi volume and in the nightly backup
- Raise the memory limit (512Mi) and the volume after measuring; Git repositories, logs and artifacts are new load
- Organization `RJST` (exists, holds the packages): `cicd-library` is **public**, all other repositories private. Forgejo only allows reusable workflows from another repository if that one is public. Public means readable without login for everybody in the VPN, so it must hold no secrets
- Bot user `ci` with an access token (repository, package) in Vault, for pushes, releases and `kubernetes-values`. The automatic job token cannot read other repositories. The documentation does not say whether its pushes start workflows, the token of the bot avoids the question
- The nightly backup (02:00 UTC) stops Forgejo for 1-2 minutes. **verify** that a running job survives it

### Runner

New namespace `forgejo-runner` (`kubernetes/cicd/kubectl/forgejo-runner.yaml`), new Application `kubernetes/cicd/helm/keda.yaml`: `cicd-helm` is synced before `cicd-kubectl`, so the CRDs exist before the `ScaledJob`. `watchNamespace` limits KEDA to `forgejo-runner`, by default it may read every Secret of the cluster. `restrict.secret` must stay off, KEDA then refuses the registration token (seen in the test).

| Label | Image based on | Additions in the pod | ServiceAccount |
|---|---|---|---|
| `maven` | `maven:3.9.12-eclipse-temurin-25` | kubedock sidecar, volume `maven-repo` | `pipeline` |
| `buildpacks` | `paketobuildpacks/builder-noble-java-tiny` | root, not privileged | `pipeline` |
| `buildkit` | `moby/buildkit` rootless | uid 1000, seccomp and AppArmor unconfined | `pipeline` |
| `helm` | `alpine/helm` | none | `pipeline` |
| `deploy` | same image as `helm` | none | `helm-deployer` |
| `tauri` | image of today's `tauriPipeline` | none | none (no token, as today) |

- **Images:** each adds `forgejo-runner`, Git and Node.js (needed by `actions/checkout` and the artifact actions) to the tool image. The Dockerfiles live in `cicd-library/images/`, Renovate updates the bases.
- **First build of the images:** with the Jenkins pipeline `docker` while it still exists, later with the workflow `docker`
- **Registration:** an init container registers an ephemeral runner through the Forgejo API and passes its credentials on in an `emptyDir`. The API token is mounted only there, so no job can read it. Forgejo deletes the runner after its job
- **Scaling:** the KEDA trigger `forgejo-runner` counts waiting and running jobs per label, the default strategy of `ScaledJob` subtracts the running pods; `maxReplicaCount` per label and a `ResourceQuota` protect the node. `rollout.strategy: gradual`, otherwise KEDA deletes running jobs when the `ScaledJob` changes. `pollingInterval` is 15 s: while the registration fails, every poll starts another failing pod
- **Cancelled jobs:** Forgejo deletes the ephemeral runner, but the pod is not told, works on and blocks its label. The start script of the runner therefore stops the pod when Forgejo answers `unregistered runner`, after a running `helm` has finished
- **kubedock** runs as native sidecar (init container with `restartPolicy: Always`), otherwise the pod never completes
- **Runner version:** newer than 12.8, pinned
- **Maven cache:** new volume, not the old one (it is bound to the namespace `jenkins`). `ReadWriteOnce` is fine on one node; in the HA cluster it ties all `maven` pods to one node

**Known limit:** a runner cannot be restricted to branches. Whoever can push to a repository of `RJST` can write a workflow with `runs-on: deploy`. This is the same trust as today, where every Jenkinsfile can request `helm-deployer`.

### Permissions

Added in parallel to the subjects of `jenkins`, which are removed at the end:

- `kubernetes/cicd/kubectl/helm-deployer.yaml`: ServiceAccount `helm-deployer` in `forgejo-runner`, subjects for `istio-system`, `istio-internal`, `developer-portal`
- `kubernetes/spring/kubectl/helm-deployer.yaml`: subject in `dev` and `prod`
- `kubernetes/cicd/kubectl/testcontainers.yaml`: subject `pipeline` for the Role `kubedock`
- `kubernetes/infra/kubectl/kube-vault-config.yaml`: Kubernetes auth role `ci` for `forgejo-runner` (`pipeline`, `helm-deployer`) with the existing policy `jenkins`. The mount `jenkins/` stays until Jenkins is gone; renaming it is optional
- `kubernetes/secrets/`: namespace `forgejo-runner` and the Secret with the registration token

Later improvement, not part of this concept: Forgejo 15 issues OIDC tokens per job with repository and branch. Vault could then give production secrets only to `master`.

### cicd-library

| Today | New |
|---|---|
| `vars/*.groovy` | reusable workflows in `.forgejo/workflows/` |
| Step classes | composite actions in `actions/<step>/`, longer logic as shell scripts with tests |
| `Pipeline`, `JenkinsScript`, `PodTemplates`, `StepType` | dropped |
| `BranchInfo` | `on.push.branches` and `if:` |
| `VaultSecretLoader` | action `vault-secrets`; masks the token in the log |
| One workspace for all containers | artifacts between jobs: JAR from `maven` to `buildpacks`, chart from `maven` to `helm` |
| `MavenReleaseBuildStep` starts the `master` job | API call `workflow_dispatch` on `master` |
| `BADGE_VERSION` | version in the job summary |

`sbPipeline` on `master` becomes these jobs:

```mermaid
flowchart LR
  build["maven: build, tests, integration tests"] --> image["buildpacks: image"]
  build --> chart["helm: package and push chart"]
  image --> dev["deploy: dev"]
  chart --> dev
  dev --> prod["deploy: prod (only on request)"]
```

An application has up to four files in `.forgejo/workflows/`, each a few lines that call the library:

| File | Trigger | Replaces |
|---|---|---|
| `build.yml` | push to `master`, `develop`, `feature/*`, `project/*`, `renovate/*` | normal build |
| `release.yml` | by hand on `develop` | `RELEASE`, `VERSION`, `DEPLOY_PROD` |
| `release-candidate.yml` | by hand on `feature/*`, `project/*` | `RELEASE_CANDIDATE`, `RC_VERSION` |
| `deploy.yml` | by hand: version and environment | `VERSION` with `DEPLOY_DEV`, `DEPLOY_QA`, `DEPLOY_PROD` |

Behavior to keep or decide:

- **No cancelling:** by default a push cancels the running build of the branch, in the test this left a Helm release in `pending-install`. Every application workflow sets `concurrency` with `cancel-in-progress: false`
- **Tests:** `SKIP_TESTS` and `SKIP_INTEGRATION_TESTS` default to `true` on all branches except `renovate/*`. The port keeps that; turning them on is a separate decision
- **Double build after a release:** the push to `master` starts a build and `MavenReleaseBuildStep` requests a second one. In Forgejo both would run, so the merge commit carries `[skip ci]` and only the API call builds, with the choice of a deploy to `prod`
- **Atomic release:** branches and tag go out in one `git push --atomic`. A failed release changes nothing; the Groovy version ignores some errors (`|| true`) and can stop halfway
- **Release candidate:** the commit back to the snapshot is part of the same push, the build then runs from the tag. A failed build no longer leaves the branch on the candidate version
- **Forgejo 15 limit:** a skipped job must not deliver an input of a nested workflow, the server then fails the whole run without a log. Therefore release and release candidate are separate workflows
- **Weekly release (`AUTO_RELEASE`):** not ported, no local repository turns it on. Schedules in Forgejo only run on the default branch

### Consumers

State of the local checkouts; the organization on GitHub must be checked for more (at least `catalog-systems`).

| Repository | Pipeline |
|---|---|
| `edgerunner-service`, `er-launcher-service`, `rt-games-admin-frontend`, `rt-games-frontend` | `sbPipeline` |
| `spring-boot-chart` | `helm` |
| `developer-portal` | `dockerUpstreamChart` |
| `rt-games-launcher` | `tauriPipeline` |
| none found | `mavenLibrary`, `docker`, `dotnetPipeline`, `sftp`: port only when a consumer exists (`docker` for the runner images) |

The Unity steps exist only on branches or without a pipeline on `master` and are left out.

### Move of the repositories

- Forgejo migration per repository with history, tags and LFS; then the push mirror to the GitHub repository is set up ([GitHub as backup](#github-as-backup))
- **`kubernetes-values`:** both systems read it while they run side by side, so it needs one source. It moves before pilot 2, its push mirror also keeps the GitHub copy current for Jenkins. From then on changes go only to Forgejo: the portal templates that open pull requests for it on GitHub are paused until step 5, the mirror would overwrite them
- **`cicd-library`:** Jenkins keeps loading the Groovy code from GitHub until step 6, the workflows are developed in the Forgejo repository. The Groovy code is frozen except for fixes
- **Developer Portal:** the largest follow-up. Catalog provider, the scaffolder templates (`publish:github`, `publish:github:pull-request`) and the annotation `github.com/project-slug` rely on GitHub. The templates for database access keep GitHub, because `gitops` stays there
- **Renovate:** the moved repositories need a self-hosted Renovate against Forgejo (CronJob, bot token) and are switched off in the Renovate of GitHub, the mirror would delete its branches. `gitops` stays as it is
- **Backup:** the nightly backup already contains the data volume; test a restore before the first repository moves

### GitHub as backup

Every moved repository gets a push mirror in Forgejo (**Settings > Repository > Mirror settings**, with **Sync when new commits are pushed**). It runs `git push --mirror`.

| Content | On GitHub | Otherwise in |
|---|---|---|
| Commits, branches, tags | yes | nightly backup |
| Git LFS files | only over HTTPS | nightly backup |
| Pull requests, issues, Actions logs | no | nightly backup |
| Images, charts, Maven packages | no | nightly backup |

- **No replacement for the nightly backup:** the mirror also copies deletions and force pushes. It covers the loss of the server, the backup covers mistakes
- **Read-only:** a commit made on GitHub is overwritten by the next push. While Forgejo is down, work can go on there, but the commits must be fetched into Forgejo before the mirror runs again
- **Not archived:** GitHub refuses pushes to an archived repository
- **Login:** SSH with the key pair that Forgejo creates per mirror, its public key becomes a deploy key with write access. It does not expire and opens one repository. Forgejo cannot send LFS files over SSH: a repository with LFS uses HTTPS and a fine-grained token limited to it, whose expiry must be watched
- **verify** in pilot 1: outgoing SSH to GitHub from the Forgejo pod, and that a failed mirror is noticed (Forgejo shows the last error in the settings of the repository)

## Local test

2026-12-22 on k3d (k3s 1.35) with Forgejo 15.0.14, KEDA 2.21.2 and runner 12.13.3, a new `cicd-library` and small test repositories (`E:\Projects\forgejo-ci-test`, not in Git).

| Proven | Not covered |
|---|---|
| one fresh pod per job, runner deleted afterwards, registration token not visible in the job; Vault login with the policy and role layout of this repository | Istio, NetBird, Keycloak |
| reusable workflows and actions from the public `cicd-library`, separate log per job | manual deploy of an existing version (`deploy.yml`) |
| `helm` pipeline; Spring pipeline with unit test, PostgreSQL by Testcontainers and kubedock, Buildpacks, chart, deploy to `dev`; rootless BuildKit and the Backstage chart as in `developer-portal`, with a small test app | `tauriPipeline` |
| no privileged pod; `helm-deployer` with the Role of this repository, `pipeline` cannot deploy | real applications, load, build time on the server |
| release with deploy to `dev` and `prod`; rejected releases leave the repository unchanged; release candidate from a feature branch | multi-module projects |

A restart of the node fails the running jobs (seen in the test), they are started again by hand.

## Migration

Jenkins and Forgejo run side by side. A repository is built by exactly one of them: its Jenkinsfile is removed in the same commit that adds the workflows.

1. **Base:** Actions on, KEDA, namespace, permissions, runner `maven` and `helm`; the steps by hand are in [apps.md](../apps.md#actions). Done when a test workflow runs in a fresh pod and logs in to Vault
2. **Pilot 1, `spring-boot-chart`:** no image and no deploy, proves runner, library and registry
3. **Pilot 2, `edgerunner-service`:** runner `buildpacks` and `deploy`, then the whole `sbPipeline` with integration tests, Buildpacks, deploy to `dev`, a release and a deploy to `prod`. **Decision point:** continue only if this works without privileged pods
4. **Remaining `sbPipeline` applications,** one at a time
5. **`developer-portal` and `rt-games-launcher`,** with the changes of the portal and Renovate
6. **Remove Jenkins** after two weeks without a build there (next section)

### Removing Jenkins

Needs an explicit confirmation, because `prune` deletes data:

- `kubernetes/cicd/helm/jenkins.yaml`, `kubernetes/cicd/kubectl/jenkins.yaml`, `jenkins-casc.yaml`: deletes the Jenkins home (build history, not backed up) and the Maven cache
- `kubernetes/secrets/jenkins-github-app.yaml`, `jenkins-oidc.yaml`, `JENKINS_CLIENT_SECRET` in `keycloak.yaml`, the Keycloak client and roles in `kube-keycloak-config.yaml`
- Subjects of the namespace `jenkins` in the permissions above, Vault role `jenkins`
- Namespace `jenkins`: carries `Prune=false`, so it must be deleted by hand
- Outside Git: the GitHub App if the portal does not use the same one, `argocd/data/jenkins` in Vault
- Port 8447 becomes free
- Docs: `AGENTS.md`, `README.md`, `docs/apps.md`, `docs/setup.md`, `docs/vault.md`, `docs/kubernetes.md`, `docs/keycloak.md`, `docs/netbird.md`, `docs/backups.md`. The same change in `gitops-prod`, including its concept

## Rollback

- Until step 6, per repository: switch off the push mirror and restore the Jenkinsfile on GitHub, the code there is current. Permissions of Jenkins are untouched
- Base: `git revert`; Forgejo keeps working as registry without Actions
- After step 6: `git revert` brings Jenkins back empty; the job `RJST-DEVELOP` and the plugins `oic-auth` and `matrix-auth` are set up by hand again ([apps.md](../apps.md#jenkins))

## Risks

| Risk | Answer |
|---|---|
| Forgejo becomes a single point of failure for code, packages and pipelines | push mirror to GitHub for the code, tested restore for everything else |
| The runner design depends on KEDA, one-job mode and own images working together | proven in steps 1 to 3 before any other repository moves |
| Splitting into jobs starts more pods and copies artifacts | measure in pilot 2 against the Jenkins build time |
| Shell scripts replace tested Groovy classes | version logic (`nextSnapshotVersion`, RC numbering) gets its own script with tests |

## Open questions

- Does the Developer Portal use the same GitHub App (`1161269`) as Jenkins?
- Are there repositories in `RJST-DEVELOP` that use `mavenLibrary`, `docker`, `dotnetPipeline` or `sftp`?
- Which repositories use Git LFS? They need the token instead of the deploy key

## Sources

- Forgejo 15: [Actions reference](https://forgejo.org/docs/v15.0/user/actions/reference/), [runner registration](https://forgejo.org/docs/v15.0/admin/actions/registration/), [security](https://forgejo.org/docs/v15.0/admin/actions/security/), [release notes](https://forgejo.org/2026-04-release-v15-0/), [push mirror](https://forgejo.org/docs/v15.0/user/repo-mirror/)
- Kubernetes backend: [closed pull request](https://code.forgejo.org/forgejo/runner/pulls/1472), [runner 13.1 with plugins](https://forgejo.org/2026-09-runner-release-v131)
- [KEDA scaler for Forgejo](https://keda.sh/docs/2.21/scalers/forgejo/), [autoscaling with one-job](https://aahlenst-dev.pages.dev/blog/autoscaling-forgejo-runner)
