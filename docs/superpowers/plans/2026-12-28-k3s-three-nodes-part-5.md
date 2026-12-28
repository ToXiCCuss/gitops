# Three-node k3s cluster, part 5: Spring apps, Developer Portal, Renovate

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** All own apps run in the new cluster and `rt-games.de` answers from outside.

**Architecture:** This repository provides the frame (namespaces, rights of the deployer, secrets, gateways, NetworkPolicies). The apps come from the versions that are already in the registry of Forgejo, installed by the workflow `deploy.yml` of each app. The Developer Portal is built and deployed by a push to its `master`.

**Spec:** [roadmap](2026-12-24-k3s-three-nodes-roadmap.md), [concept](../../concepts/k3s-three-nodes.md)

## Global Constraints

- Every push to `master` of this repository needs the yes of the operator. `kubernetes-values` and `developer-portal` may be pushed (operator, 2026-12-28)
- The operator runs everything that changes the cluster
- `rt-games-launcher-service` is not part of it: never deployed before, its branches are open
- Valkey is removed (operator, 2026-12-28): no app uses it
- `s3.cloud.rjst.de` is public, only for the buckets `er-launcher` and `er-launcher-dev` (operator, 2026-12-28). The old address is gone

## Decisions

- `dev` and `prod` get no direct access to RustFS: `er-launcher-service` uses the public address itself, because its presigned links must work outside. The gateway (`istio-system`) gets the access instead
- Renovate goes live after the apps: it merges by itself, and a merge deploys to `dev`

## Tasks

### Task 1: Frame of the apps

- [x] **Step 1:** `policies-test.sh` expects `dev`, `prod`, `developer-portal` at PostgreSQL and `istio-system` at RustFS. Run it. Expected: FAIL for these four
- [x] **Step 2:** Move `spring`, `management`, the Secret `developer-portal` and `dashboard-spring-logs.yaml` out of `parked`, extend both policies, add `kube-public-launcher-files.yaml`. Expected: PASS, `istioctl analyze`, `kubeconform` and `yamllint` without findings
- [ ] **Step 3 [operator]:** Push, then apply `kube-app-spring.yaml` and `kube-app-management.yaml` once. Expected: all Applications `Healthy`; from outside `https://s3.cloud.rjst.de/databases/x` answers 404 from the gateway and `/er-launcher/x` 403 from RustFS

### Task 2: Apps

- [ ] **Step 1:** `kubernetes-values`: database host `postgresql-rw.postgresql.svc.cluster.local`, storage `https://s3.cloud.rjst.de`. Render every app with `helm template` for `dev` and `prod`, then push
- [ ] **Step 2 [operator]:** Start `deploy.yml` for `dev`, then `prod`: `er-launcher-service` 1.2.4, `edgerunner-service` 0.3.4, `rt-games-admin-frontend` 2.3.2, `rt-games-frontend` 1.0.3. Expected: green, pods ready
- [ ] **Step 3:** Check: `https://rt-games.de` 200 with a valid certificate, `www` redirects, `/internal` of the two public services is refused, no alert

### Task 3: Developer Portal

- [ ] **Step 1:** `developer-portal`: database host, links on the start page, `docker01` in templates and catalog. Run `tsc`, lint and tests
- [ ] **Step 2:** Push to `master` after Task 1. Expected: build green (first use of the label `buildkit`), login works, the catalog lists the apps

### Task 4: Renovate

- [x] **Step 1:** Move `renovate.yaml`, its Secret and namespace, remove `kubernetes/parked`, docs
- [ ] **Step 2 [operator]:** Push, then one run by hand. Expected: `Complete`, no error in the log

## Gate

- `rt-games.de` answers from outside, both environments of every app are ready, no alert open

## Rollback

`git revert` of the push; the namespaces `dev` and `prod` would be deleted with everything in them, so revert single files instead once apps run. An app goes back with `deploy.yml` and an older version.
