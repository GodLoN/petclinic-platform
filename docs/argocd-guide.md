# Argo CD guide

**Last Updated:** 2026-12-02

**Purpose:** Install Argo CD, hand the seven dev Helm releases over to it, and operate the GitOps loop (PETPLAT-112 to 116).

## Table of Contents

1. [Status](#status)
2. [Layout and decisions](#layout-and-decisions)
3. [Capacity](#capacity)
4. [Handover from Helm](#handover-from-helm)
5. [Procedure: install](#procedure-install)
6. [Procedure: adopt the dev services](#procedure-adopt-the-dev-services)
7. [Procedure: roll out the CI images](#procedure-roll-out-the-ci-images)
8. [Procedure: enable auto-sync and test the GitOps loop](#procedure-enable-auto-sync-and-test-the-gitops-loop)
9. [Procedure: retire the Helm release records](#procedure-retire-the-helm-release-records)
10. [Rollback and recovery](#rollback-and-recovery)
11. [Not covered](#not-covered)

## Status

**Active in dev.** Argo CD v3.6.3 runs in namespace `argocd` on a fourth node and manages the seven dev services with auto-sync (prune and self-heal). GenAI and prod are not activated. Results of the activation on 2026-12-01 and 2026-12-02:

| Step | Result |
|------|--------|
| Capacity | Dev node group desired size 3 to 4 through a saved Terraform plan (only the desired size changed). The fourth node was Ready with 1490Mi allocatable memory free; Argo's four pods run there |
| Install | `kubectl apply -k k8s/argocd --server-side`, no `--force-conflicts`; all components Ready, 0 restarts |
| Adoption, images held | Seven Applications Synced and Healthy. Diff before each sync: only the tracking annotation and the removed `petclinic.io/rendered` label. Pod, Deployment `.spec` and Service `.spec` (including ClusterIP) identical to the pre-install snapshot, no restarts |
| Observation | Deployment generation went up by one on adoption (for example 2 to 3) with an identical spec, no new ReplicaSet and the same revision. The change comes from the apply, not from a pod template change |
| Image release (`347f2d7`) | One service at a time in the order config-server, discovery-server, customers, visits, vets, admin, api-gateway. Each: diff showed only the image, sync, rollout Ready, 0 restarts, no OOM, no Pending pods. After each, public checks passed: `/` 200, 10 owners, 6 vets, 4 visits for pets 7 and 8 |
| Log findings | Only dropped Zipkin spans (no tracing server is deployed); startup-probe warnings while a pod boots |
| Auto-sync | Holds removed (no `image.digest` parameter in any Application) and Applications applied with auto-sync; all seven Synced and Healthy |
| GitOps test | Annotation added to `helm-values/admin-server.yaml` (`3bdf0b7`), pushed 01:53, new pod Ready 01:58 (about 4.5 minutes). Revert `a9fa3fd` pushed 03:00, annotation gone and pod Ready 03:04 (about 4 minutes). Both under the 10-minute target; most of the time is the polling interval |

Still open: set the admin and developer passwords and delete `argocd-initial-admin-secret` (see the install procedure); the admin UI through `kubectl port-forward` was not exercised.

### After the handover

- **Stop all Helm operations on these services.** Argo CD owns the objects. `helm upgrade`, `rollback` or `uninstall` would fight Argo or delete live resources.
- The Helm release records (secrets `sh.helm.release.v1.*`) and the Helm ownership annotations are retained and untouched. Argo does not use them.
- Registry and database host are not in Git. They are injected by `scripts/render-argocd-apps.sh` into the gitignored `k8s/.rendered/argocd/dev/`. **A change to an Application definition (not to the chart or values on `main`) needs a new render and `kubectl apply -f k8s/.rendered/argocd/dev/`.**

## Layout and decisions

| Path | Content |
|------|---------|
| `k8s/argocd/kustomization.yaml` | The install: vendored manifest plus patches |
| `k8s/argocd/install/` | `install.yaml` v3.6.3, unchanged ([version record](../k8s/argocd/install/VERSION.md)), and the namespace |
| `k8s/argocd/argocd-rbac-cm.yaml`, `argocd-cm-patch.yaml` | RBAC, developer account, tracking method |
| `k8s/argocd/projects/` | AppProjects `petclinic-dev`, `petclinic-prod` |
| `k8s/argocd/applications/{dev,prod}/` | 16 Applications, `{service}-{env}` |
| `scripts/render-argocd-apps.sh` | Adds registry and database host; writes to `k8s/.rendered/argocd/` |

| Decision | Reason or difference from the spec |
|----------|------------------------------------|
| Install with `kubectl apply -k k8s/argocd --server-side` | The spec applies the `install/` directory. Patches need kustomize; large CRDs need server-side apply. No blanket `--force-conflicts` (the upstream instructions use it): inspect a reported conflict first |
| Registry and database host are Application parameters added at apply time | The repository is public and holds no account ID or database address. The chart refuses to render without them |
| Applications are applied by hand, not from Git | **A change to an Application definition (`applications/`, `projects/` or the render script) takes effect only after re-rendering and applying it.** Chart and values changes on `main` are picked up by Argo CD |
| One AppProject per environment instead of `default` | Limits repository, namespace and kinds; gives RBAC a clear sync boundary |
| Release name `{service}`, Application name `{service}-{env}` | The chart requires the release name to equal the service. Selectors use `app.kubernetes.io/name` only |
| Annotation resource tracking | `argocd.argoproj.io/tracking-id` is added to object metadata. No label or selector changes, so no clash between Application and release names |
| No resources finalizer | Deleting an Application leaves its workload running |
| Dex, ApplicationSet and notifications at 0 replicas | Unused; node memory is limited |
| Access by port-forward only | No ALB, Ingress or DNS record |

| Account | Can |
|---------|-----|
| `admin` (built-in `role:admin`) | Everything, including prod sync |
| `developer` (local, `role:developer`) | View all Applications and projects, read dev logs, sync dev. No prod sync, create, update, delete or override |
| Any other login | Nothing (`policy.default` is empty) |

SSO is a possible later enhancement (enable dex and map groups to the two roles).

## Capacity

Read-only snapshot, 2026-12-01 16:13 to 16:32 UTC. Three `t4g.small` nodes, 1365Mi allocatable memory and 11 pod slots each. No memory, disk or PID pressure.

| Node | Memory requested | Free by requests | Available by kubelet | Pods (of 11) |
|------|------------------|------------------|----------------------|--------------|
| 10-0-1-167 | 848Mi | 517Mi | 524Mi | 8 |
| 10-0-2-107 | 988Mi | 377Mi | 575Mi | 9 |
| 10-0-2-114 | 488Mi | 877Mi | **350Mi** | 7 |

| Argo CD component | Memory request / limit |
|-------------------|------------------------|
| application-controller | 256Mi / 768Mi |
| repo-server | 192Mi / 512Mi |
| server | 128Mi / 512Mi |
| redis | 64Mi / 256Mi |
| **Total** | **640Mi** requested, 4 pod slots |

- By requests and pod slots it fits: 1771Mi and 9 slots are free.
- By real use it is not safe to assume it fits. Application pods request 128Mi (gateway 256Mi) and use 245 to 412Mi. The scheduler prefers 10-0-2-114, which has the least real memory.
- Estimated real use of these four pods is 300 to 700Mi. This is an estimate, not measured here.
- Application rollouts need no extra pod (`maxSurge: 0`). Real use of the newer images is unknown.
- **Recommendation:** add a fourth node before installing (`node_desired_size` 3 to 4 in `terraform/environments/dev/main.tf`; the maximum is already 4). It needs a reviewed Terraform plan and approval, and it costs one more node while it runs.
- **Stop conditions** at every step: a node below 200Mi available, `MemoryPressure`, an eviction, an `OOMKilled` container or a `Pending` pod.

Memory check (per node):
```bash
for n in $(kubectl get nodes -o name | cut -d/ -f2); do
  echo "$n $(kubectl get --raw "/api/v1/nodes/$n/proxy/stats/summary" | jq '.node.memory.availableBytes/1048576|floor')Mi"
done
```

## Handover from Helm

Argo CD renders the chart (`helm template`) and applies the result. It does not create or update Helm releases, and `helm history` stops moving. The Argo CD documentation read on 2026-12-01 has no procedure for migrating installed releases; the steps below rely on its documented rendering, tracking and sync behaviour and are **not tested**.

The handover is two separate changes, so that each can be verified:

| Stage | Change | Expected interruption |
|-------|--------|-----------------------|
| Adopt | Images held at the live digests. Adds the tracking annotation; client-side apply also drops the stale `petclinic.io/rendered` object label | None expected: pod templates unchanged. Stop if a diff touches a pod template |
| Roll out | Hold removed, one service at a time: image `v1.0.0` digest to tag `347f2d7` | Each service is down while its one pod restarts. Earlier restarts took about 50 to 100 seconds; the new images have not run in EKS |

| Kept unchanged | Note |
|----------------|------|
| Service names, selectors, ClusterIPs | Neither stage changes them |
| Namespace, `rds-ca-9779bd495h`, ESO objects, Ingress | Not in any Application; no tracking annotation, so never pruned |
| Old hashed ConfigMaps from Kustomize | Untracked. Left alone |
| `eso` and `aws-load-balancer-controller` releases | Stay Helm-managed |

**From the moment a service is adopted, run no `helm upgrade`, `install`, `rollback` or `uninstall` for it.** The release record still exists and describes an old state. An upgrade or rollback would be reverted by self-heal after an unplanned restart; `helm uninstall` would delete the live objects. Nothing blocks these commands technically until the records are retired.

## Procedure: install

**When:** once, after the capacity decision. Do not push to the application repository `main` until the rollout is finished.
**Who:** platform engineer with cluster-admin on `petclinic-dev`.
**Time:** about 20 minutes.

**Steps (repository root):**
1. Confirm the context and the vendored file.
   ```bash
   kubectl config current-context        # must end in cluster/petclinic-dev
   (cd k8s/argocd/install && sha256sum -c install.yaml.sha256)
   ```
2. Run the memory check, then install.
   ```bash
   kubectl apply -k k8s/argocd --server-side
   kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=10m
   for d in argocd-repo-server argocd-server argocd-redis; do kubectl -n argocd rollout status deployment/$d --timeout=10m; done
   kubectl -n argocd get pods -o wide
   kubectl apply -f k8s/argocd/projects/petclinic-dev.yaml -f k8s/argocd/projects/petclinic-prod.yaml
   ```
3. In a second terminal, keep the port-forward open.
   ```bash
   kubectl port-forward svc/argocd-server -n argocd 8443:443
   ```
4. Install the matching CLI (`argocd-linux-amd64` v3.6.3 from the release page, checked against `cli_checksums.txt`) as `~/.local/bin/argocd`.
5. Set passwords. Type them at the prompts; do not paste them into chat or a file.
   ```bash
   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
   argocd login localhost:8443 --insecure --username admin
   argocd account update-password
   argocd account update-password --account developer
   kubectl -n argocd delete secret argocd-initial-admin-secret
   ```
   `--insecure` accepts the self-signed certificate on the local port-forward. For `--account developer`, the "current password" prompt asks for the admin's.

**Verify:**
- Four pods Ready; dex, ApplicationSet and notifications have none. No stop condition.
- RBAC:
  ```bash
  argocd admin settings rbac can developer sync applications 'petclinic-dev/x' --namespace argocd   # Yes
  argocd admin settings rbac can developer sync applications 'petclinic-prod/x' --namespace argocd  # No
  ```

**Rollback:** `kubectl delete -k k8s/argocd` (needs approval). Safe before any Application exists.

## Procedure: adopt the dev services

**When:** after install. Order: config-server, discovery-server, customers-service, visits-service, vets-service, admin-server, api-gateway.
**Who:** Argo CD admin.
**Time:** about 5 minutes per service.

**Steps:**
1. Render with manual sync and every image held.
   ```bash
   ./scripts/render-argocd-apps.sh --env dev --manual-sync --hold all
   kubectl -n petclinic-dev get pods; kubectl -n petclinic-dev get svc
   ```
2. For one service (`S`):
   ```bash
   S=config-server
   kubectl apply -f k8s/.rendered/argocd/dev/$S.yaml
   argocd app diff $S-dev
   ```
   Continue only if the diff shows the tracking annotation, the removed `petclinic.io/rendered` label or apply bookkeeping. **Any change under `spec.template`, `spec.selector` or a Service `spec` means stop.**
3. Sync, then verify before the next service.
   ```bash
   argocd app sync $S-dev
   argocd app wait $S-dev --sync --health --timeout 600
   ```

**Verify:** `Synced` **and** `Healthy`; same pod name and restart count as in step 1; same ClusterIP.

**Rollback:** `argocd app delete $S-dev --cascade=false`. The workload and the Helm record remain.

Do not apply `genai-service`. It needs a value in `petclinic/dev/openai-api-key`, a Ready ExternalSecret ([secret rotation](secret-rotation.md)), capacity, and `--with-genai`.

## Procedure: roll out the CI images

**When:** all seven adopted and verified.
**Who:** Argo CD admin.
**Time:** about 10 minutes per service.

**Steps:**
1. Render without holds: `./scripts/render-argocd-apps.sh --env dev --manual-sync`. Apply only one file at a time; unapplied services keep their held digest.
2. Same order as adoption. config-server first:
   ```bash
   S=config-server
   kubectl apply -f k8s/.rendered/argocd/dev/$S.yaml
   argocd app diff $S-dev        # only image lines (container and, for database services, build-rds-truststore)
   argocd app sync $S-dev && argocd app wait $S-dev --sync --health --timeout 600
   kubectl -n petclinic-dev rollout status deployment/$S --timeout=8m
   ```

**Verify after each service:**

| Check | Command or expectation |
|-------|------------------------|
| Argo CD | `argocd app get $S-dev`: `Synced` and `Healthy` |
| Pod | `kubectl -n petclinic-dev get pods -l app.kubernetes.io/name=$S`: `1/1`, 0 restarts, image tag `347f2d7` |
| config-server | Port-forward 8888; `/application/default` reports commit `323993ce2519c6d02df63e08bf4458d123d3b611` |
| discovery-server | Port-forward 8761; the running clients are registered |
| Database services | `build-rds-truststore` completed; no TLS or datasource error in the log; the public read below |
| ALB (gateway) | `aws elbv2 describe-target-health` for the gateway target group: `healthy` |
| Public reads (`B=https://petclinic-dev.godlonlabs.com.ng`) | `$B/` 200; `/api/customer/owners` 10; `/api/vet/vets` 6; `/api/visit/pets/visits?petId=7,8` 4 items |
| Capacity | Memory check; no stop condition |

Use read requests only.

**Rollback (one service):** set the previous digest as a parameter and sync. Digests: `k8s/overlays/dev/kustomization.yaml`.
```bash
argocd app set $S-dev --helm-set-string perService.$S.image.digest=sha256:{digest}
argocd app sync $S-dev
```

## Procedure: enable auto-sync and test the GitOps loop

**When:** all seven run `347f2d7` and are verified. Enabling auto-sync needs approval.
**Who:** Argo CD admin with write access to platform `main`.
**Time:** about 20 minutes.

**Steps:**
1. Enable auto-sync (prune and self-heal).
   ```bash
   ./scripts/render-argocd-apps.sh --env dev
   for S in config-server discovery-server customers-service visits-service vets-service admin-server api-gateway; do
     kubectl apply -f k8s/.rendered/argocd/dev/$S.yaml
     argocd app wait $S-dev --sync --health --timeout 600
   done
   ```
2. Change one annotation on admin-server (no public route, nothing depends on it; it restarts once). Add to `helm-values/admin-server.yaml`:
   ```yaml
   podAnnotations:
     petclinic.io/gitops-test: "1"
   ```
3. Validate, commit only that file and push to `main`. Note the time.
   ```bash
   ./scripts/validate-helm.sh --env dev --service admin-server
   git commit -m "test(gitops): add admin-server test annotation" -- helm-values/admin-server.yaml
   git push origin HEAD:main
   ```
4. Wait up to about 3 minutes for the poll, without syncing by hand.
5. Revert that commit and push.
   ```bash
   git revert --no-edit {sha-of-step-3} && git push origin HEAD:main
   ```

**Verify:** after step 4 and again after step 5: new pod, `Synced` and `Healthy`, annotation present then absent:
```bash
kubectl -n petclinic-dev get deploy admin-server -o jsonpath='{.spec.template.metadata.annotations}'; echo
```
Record commit-to-Ready time (target under 10 minutes). No broken image, database write or GenAI dependency is used.

**Rollback:** the revert in step 5. To stop auto-sync: `argocd app set $S-dev --sync-policy none`.

Once auto-sync is on, a CI tag commit deploys without further approval, and manual `kubectl` changes to tracked objects are reverted.

## Procedure: retire the Helm release records

**When:** later, after the handover is accepted. Needs approval; deliberately not scripted.
**Who:** platform engineer, with a second person agreeing.
**Time:** 10 minutes.

**Steps (per service `S`):**
1. Confirm `Synced` and `Healthy`, then list the records.
   ```bash
   kubectl -n petclinic-dev get secret -l owner=helm,name=$S -o name
   ```
2. Delete each listed `secret/sh.helm.release.v1.$S.v{N}` by its full name. **Never use `helm uninstall`.**
3. Remove the two ownership annotations, so a later Helm install cannot silently adopt the objects.
   ```bash
   kubectl -n petclinic-dev annotate deploy/$S svc/$S sa/$S cm/$S-config meta.helm.sh/release-name- meta.helm.sh/release-namespace-
   ```

**Verify:** `helm list -n petclinic-dev --all` no longer shows `S`; the Application is still `Synced`; no pod restarted.

**Rollback:** the records cannot be restored. To return to Helm, see below.

Until then the records stay as history and as the way back.

## Rollback and recovery

| Situation | Action |
|-----------|--------|
| Bad change from Git | `git revert` the commit and push. Reverting `7479428` restores all eight dev digests |
| Argo CD unhealthy or using too much memory | Workloads keep running. `kubectl -n argocd scale statefulset/argocd-application-controller --replicas=0` stops reconciliation |
| Return a service to Helm (records still present) | `argocd app delete $S-dev --cascade=false`, then `helm upgrade` with the files and values in [Helm guide](helm-guide.md). Check the images first: `dev.yaml` selects `347f2d7` |
| Application shows a render error | Applied without parameters: apply the rendered file, not the committed one |

`helm rollback` is not a rollback path while Argo CD manages a service.

## Not covered

- Prod: the manifests exist but must not be applied. No prod cluster, images, registry parameter or database host exists.
- genai-service activation.
- PETPLAT-116's prod loop and the full code-to-pod loop with a new image. Image rollback is not tested.
- Argo CD backup, HA, SSO and notifications.
