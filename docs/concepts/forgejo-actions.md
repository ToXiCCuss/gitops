# Concept: Forgejo Actions instead of Jenkins

Status: decided and live (2026-12-22). All repositories in use are built by Forgejo Actions, Jenkins is removed from Git (2026-12-23). Open: the first deploy to `prod` through Forgejo and the steps by hand in [Removing Jenkins](#removing-jenkins). What is still marked **verify** has not been proven yet.

## Context

State before the migration:

- Jenkins (`kubernetes/cicd/helm/jenkins.yaml`) builds and deploys the own applications. The logic is the Groovy library `cicd-library`: about 3,700 lines, of which roughly 85 shell calls do the work and the rest is the engine around them.
- Each build runs in its own pod with one container per tool. Vault login, `helm upgrade` and Testcontainers all use the ServiceAccount token of that pod.
- The source code is on GitHub (`RJST-DEVELOP`). Forgejo 15 LTS (`kubernetes/cicd/helm/forgejo.yaml`) is only the package registry, Actions is off.

## Goal

- Forgejo hosts the code of `RJST-DEVELOP` and runs its pipelines, GitHub is no longer used for it; Jenkins, its GitHub App, Keycloak client and plugins are gone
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
| GitHub | the moved repositories stay there as they were on the day of the move, without a mirror | one place for the code; the nightly backup with its offsite copy covers the loss of the server |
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
- Bot user `cicd` with an access token in Vault, scopes `package` (read and write) and `repository` (read): for the registry and for `kubernetes-values`, which the automatic job token cannot read. Releases push with the job token: its pushes start no workflow, the build of `master` is started by an API call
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
| `tauri` | `rust` (Debian) with Node, the Linux libraries of Tauri and the cross tools for Windows | none | none (no token, as today) |

- **Images:** each adds `forgejo-runner`, Git and Node.js (needed by `actions/checkout` and the artifact actions) to the tool image. The Dockerfiles live in `cicd-library/images/`, Renovate updates the bases.
- **First build of the images:** with the Jenkins pipeline `docker` while it still exists, later with the workflow `docker`
- **Registration:** an init container registers an ephemeral runner through the Forgejo API and passes its credentials on in an `emptyDir`. The API token is mounted only there, so no job can read it. Forgejo deletes the runner after its job
- **Scaling:** the KEDA trigger `forgejo-runner` counts waiting and running jobs per label, the default strategy of `ScaledJob` subtracts the running pods; `maxReplicaCount` per label and a `ResourceQuota` protect the node. `rollout.strategy: gradual`, otherwise KEDA deletes running jobs when the `ScaledJob` changes. `pollingInterval` is 15 s: while the registration fails, every poll starts another failing pod
- **Cancelled jobs:** Forgejo deletes the ephemeral runner, but the pod is not told, works on and blocks its label. The start script of the runner therefore stops the pod when Forgejo answers `unregistered runner`, after a running `helm` has finished
- **kubedock** runs as native sidecar (init container with `restartPolicy: Always`), otherwise the pod never completes
- **Runner version:** newer than 12.8, pinned
- **Maven cache:** new volume, not the old one (it is bound to the namespace `jenkins`). `ReadWriteOnce` is fine on one node; in the HA cluster it ties all `maven` pods to one node

**Known limit:** a runner cannot be restricted to branches. Whoever can push to a repository of `RJST` can write a workflow with `runs-on: deploy`. This is the same trust as before, where every Jenkinsfile could request `helm-deployer`.

### Permissions

Added in parallel to the subjects of `jenkins`, which were removed at the end:

- `kubernetes/cicd/kubectl/helm-deployer.yaml`: ServiceAccount `helm-deployer` in `forgejo-runner`, subjects for `istio-system`, `istio-internal`, `developer-portal`
- `kubernetes/spring/kubectl/helm-deployer.yaml`: subject in `dev` and `prod`
- `kubernetes/cicd/kubectl/testcontainers.yaml`: subject `pipeline` for the Role `kubedock`
- `kubernetes/infra/kubectl/kube-vault-config.yaml`: Kubernetes auth role `ci` for `forgejo-runner` (`pipeline`, `helm-deployer`) with the existing policy `jenkins`. The mount `jenkins/` and the policy outlive Jenkins, the jobs read them; renaming is optional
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
- **Tests:** in Jenkins `SKIP_TESTS` and `SKIP_INTEGRATION_TESTS` defaulted to `true`. The workflow `sb-pipeline` keeps that default, `edgerunner-service` turns both on for every push. With JaCoCo in the pom the coverage of all tests is checked, as in Jenkins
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

- Per repository: an empty repository in Forgejo, push of all branches and tags; steps in [apps.md](../apps.md#move-a-repository). Pull requests and issues stay on GitHub
- **`spring-boot-chart`:** only `master` publishes. Jenkins also published `feature/*`, always as version `1.0.0`, and so replaced the chart of all apps with an unfinished one
- **`kubernetes-values`:** both systems read it while they run side by side. It moves together with `spring-boot-chart`, before pilot 2. Until the last `sbPipeline` application has moved, every change is pushed to Forgejo **and** GitHub, otherwise Jenkins deploys with old values. The portal templates that open pull requests for it on GitHub (new Spring app, new full stack app, remove app) must not be used until step 5, their changes would be missing in Forgejo
- **`cicd-library`:** Jenkins keeps loading the Groovy code from GitHub until step 7, the workflows are developed in the Forgejo repository. The Groovy code is frozen except for fixes
- **Developer Portal:** reads its catalog from Forgejo only (Gitea module of Backstage) and creates repositories and pull requests there; new apps get the four workflows. The annotation `portal.rjst.de/repository` replaces `github.com/project-slug`. The templates for database access keep GitHub, because `gitops` stays there. It goes live **after** the four `sbPipeline` applications and `catalog-systems` have moved: from then on it does not see what is only on GitHub
- **Renovate:** a CronJob against Forgejo with the bot `cicd` ([updates.md](../updates.md#repositories-in-forgejo)). It only works on the repositories listed there, `er-launcher-service` is the first. `gitops` stays with the GitHub app
- **Backup:** the nightly backup already contains the data volume; test a restore before the first repository moves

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

Steps 1 to 6 were done on 2026-12-22. Until step 7 Jenkins and Forgejo ran side by side. A repository was built by exactly one of them: its Jenkinsfile was removed in the same commit that adds the workflows.

1. **Base:** Actions on, KEDA, namespace, permissions, runner `maven` and `helm`; the steps by hand are in [apps.md](../apps.md#actions). Done when a test workflow runs in a fresh pod and logs in to Vault
2. **Pilot 1, `spring-boot-chart`:** no image and no deploy, proves runner, library and registry
3. **Pilot 2, `edgerunner-service`:** runner `buildpacks` and `deploy`, then the whole `sbPipeline` with integration tests, Buildpacks, deploy to `dev`, a release and a deploy to `prod`. **Decision point:** continue only if this works without privileged pods. It does; the release and the deploy to `dev` were proven with `rt-games-frontend` 1.0.2 instead, a deploy to `prod` is still open
4. **Remaining `sbPipeline` applications,** one at a time: `er-launcher-service`, `rt-games-frontend`, `rt-games-admin-frontend`
5. **`catalog-systems`, then `developer-portal`,** all templates tested except the pull requests in `gitops`. Needed a Forgejo user and token ([apps.md](../apps.md#developer-portal))
6. **`rt-games-launcher`,** independent of the others: no secrets and no deploy. `master` builds the Windows exe, which is an artifact of the run for 30 days
7. **Remove Jenkins** (next section). Planned for two weeks after the last build (2026-12-22), decided earlier on 2026-12-23

### Removing Jenkins

The merge removes the Application, Gateway, NetBird resource, Secrets, Keycloak client, Vault role `jenkins`, the permissions of the namespace `jenkins` and the Maven cache (`maven-repo-pvc`). Port 8447 is free.

**The merge does not stop Jenkins:** the Application has no finalizer, so Argo CD deletes only the Application and leaves the StatefulSet, the Services and the volume with the Jenkins home. The namespace carries `Prune=false`. By hand, after all Applications are synced:

1. `kubectl delete namespace jenkins`: stops Jenkins and deletes its home (jobs, build history), which has no backup. **This cannot be undone**
2. `vault kv metadata delete -mount=argocd jenkins`, only after the Application `secrets` is synced: a missing key that is still referenced stops its whole render. The entry in KeePassXC goes with `-Prune` ([vault.md](../vault.md))
3. **Keep** the KV engine `jenkins/` and the policy `jenkins`: every job of Forgejo Actions reads them through the role `ci`
4. GitHub: delete the App `1161269` of Jenkins (the Developer Portal uses `rjst-developer-portal`; compare the App ID before deleting), archive the moved repositories in `RJST-DEVELOP`
5. The same change in `gitops-prod`, including its concept

## Rollback

- Base: `git revert`; Forgejo keeps working as registry without Actions
- Jenkins: `git revert`. As long as the namespace exists, Jenkins comes back with its home. After that it comes back empty: enter `argocd/data/jenkins` in Vault again **before** the revert, set up the job `RJST-DEVELOP` by hand, push the commits made since the move back to GitHub and restore the Jenkinsfiles

## Risks

| Risk | Answer |
|---|---|
| Forgejo becomes a single point of failure for code, packages and pipelines | nightly backup with offsite copy, tested restore before the first application moves |
| The runner design depends on KEDA, one-job mode and own images working together | proven in steps 1 to 3 before any other repository moves |
| Splitting into jobs starts more pods and copies artifacts | measure in pilot 2 against the Jenkins build time |
| Shell scripts replace tested Groovy classes | version logic (`nextSnapshotVersion`, RC numbering) gets its own script with tests |

## Open questions

- Are there repositories in `RJST-DEVELOP` that use `mavenLibrary`, `docker`, `dotnetPipeline` or `sftp`?

## Sources

- Forgejo 15: [Actions reference](https://forgejo.org/docs/v15.0/user/actions/reference/), [runner registration](https://forgejo.org/docs/v15.0/admin/actions/registration/), [security](https://forgejo.org/docs/v15.0/admin/actions/security/), [release notes](https://forgejo.org/2026-04-release-v15-0/)
- Kubernetes backend: [closed pull request](https://code.forgejo.org/forgejo/runner/pulls/1472), [runner 13.1 with plugins](https://forgejo.org/2026-09-runner-release-v131)
- [KEDA scaler for Forgejo](https://keda.sh/docs/2.21/scalers/forgejo/), [autoscaling with one-job](https://aahlenst-dev.pages.dev/blog/autoscaling-forgejo-runner)
