# Helm guide

**Last Updated:** 2026-11-26

**Purpose:** Structure, values conventions, validation and migration plan for the generic chart `helm/petclinic-service/` (PETPLAT-107 to 111). **In dev only admin-server is a Helm release.** The other six services still run the objects applied with Kustomize (`docs/kubernetes-deployment.md`).

## Table of Contents

1. [Status](#status)
2. [Structure and ownership](#structure-and-ownership)
3. [Values and merge order](#values-and-merge-order)
4. [Render and validate](#render-and-validate)
5. [Common changes](#common-changes)
6. [Configuration changes and rollback](#configuration-changes-and-rollback)
7. [Migration rules](#migration-rules)
8. [Procedure: Admin Server rehearsal](#procedure-admin-server-rehearsal)
9. [Procedure: Admin Server adoption](#procedure-admin-server-adoption)
10. [Procedure: recover from a failed initial adoption](#procedure-recover-from-a-failed-initial-adoption)
11. [Later work](#later-work)
12. [ArgoCD integration](#argocd-integration)

## Status

| Item | State |
|------|-------|
| Chart, values, `scripts/validate-helm.sh` | Written and validated locally |
| Admin Server rehearsal (isolated namespace) | **Passed** 2026-11-26: adoption, upgrade, rollback ([results](#rehearsal-results-2026-11-26)) |
| admin-server in dev | **Migrated** 2026-11-26, release revision 1 ([result](#adoption-result-2026-11-26)). Acceptance pending: `last-applied` annotations kept |
| Other services in dev | **Not migrated** |
| Failed-adoption recovery, return to Kustomize | **Not tested**. Behaviour notes come from the Helm v3.22.1 source |
| genai-service | Renders. **Deployment pending** its real OpenAI secret |
| Prod | **Render only**, with local fixtures |

## Structure and ownership

```
helm/petclinic-service/
  Chart.yaml, values.yaml
  templates/  _helpers.tpl, validate.yaml, deployment, service, serviceaccount, configmap, hpa, pdb, NOTES.txt
helm-values/  {service}.yaml (8), dev.yaml, prod.yaml      (external-secrets.yaml belongs to the ESO chart)
scripts/      validate-helm.sh, helm-validate/ (checks and local fixtures)
```

One release per service. **Release name = service name** (the chart refuses anything else).

Each release owns its Deployment, Service, ServiceAccount and ConfigMap `{service}-config`, plus an HPA and a PodDisruptionBudget when enabled. These are owned elsewhere and the chart has no templates for them:

| Shared resource | Owner |
|-----------------|-------|
| Namespace | `kubectl apply -f k8s/base/namespaces/petclinic-{env}.yaml` |
| ConfigMap `rds-ca-9779bd495h` | `kubectl apply -n petclinic-{env} -k k8s/base/rds-ca` (the name carries a content hash) |
| ClusterSecretStore, ExternalSecrets | `scripts/apply-secrets-config.sh` |
| Ingress | `scripts/render-ingress.sh` |

If the CA bundle changes, apply `k8s/base/rds-ca`, put the new name in `rdsCa.configMapName` and upgrade the three database releases.

## Values and merge order

There is one order. Later layers win:

1. `helm/petclinic-service/values.yaml`
2. `helm-values/{service}.yaml`
3. `helm-values/{env}.yaml`
4. `--set-string image.registry=...` (and `database.host=...` for database services) at run time

Maps merge key by key. **Lists are replaced**, so only service files set `env`, `secrets` and `waitFor`.

| Layer | Sets | Must not set |
|-------|------|--------------|
| Service file | `serviceName`, `component`, `image.name`, `service.port`, `springProfiles`, `config`, `secrets`, `waitFor`, `database.enabled`, probes, resources | registry, digest, tag, replicas, database host |
| Environment file | `environment`, `replicaCount`, `autoscaling`, `podDisruptionBudget`, `strategy`, `rdsCa`, `perService` | resources, `env`, registry, database host |

### Per-service exceptions

An environment file's top-level settings apply to every service, overriding the service files. Exceptions therefore go under `perService.{service}` in the same file. Allowed keys: `replicaCount`, `autoscaling`, `podDisruptionBudget`, `image.digest`, `image.tag`.

| Prod service | Replicas | HPA (min-max, CPU 70%) | PDB minAvailable |
|--------------|----------|------------------------|------------------|
| config-server | 2 | none | 1 |
| discovery-server | 1 | none | none |
| api-gateway | HPA | 2-6 | 1 |
| customers, visits, vets | HPA | 2-4 | 1 |
| genai-service | HPA | 1-3 | none |
| admin-server | 1 | none | none |

Discovery stays at 1: standalone Eureka replicas do not share a registry. HPAs need Metrics Server (PETPLAT-72).

### Environment isolation

| Guard | Effect |
|-------|--------|
| Repository is `{registry}/petclinic-{environment}/{image.name}` | An environment cannot point at the other's repository |
| Digest and tag only under `perService` in the environment file | Prod cannot inherit a dev digest. `latest` is refused |
| `database.host` must start with `petclinic-{environment}-mysql.` | A dev address is refused in prod |
| Namespace must be `petclinic-{environment}` | Exception: a declared dev `rehearsalNamespace` |
| No registry, host or prod image committed | A prod render without fixtures fails |

The registry host contains the AWS account ID, and the database host is environment data. Neither is committed. **Do not use `--reuse-values`:** pass all layers every time.

These guards act in `helm template`, `install` and `upgrade`. **`helm lint` does not enforce them.**

### Preserved settings and departures

Preserved from Kustomize: names, ports, the single-label selector (`app.kubernetes.io/name`, immutable), digest-pinned images, probes, init containers, security contexts, dev `maxSurge: 0` / `maxUnavailable: 1`, resources (api-gateway 128m/256Mi requests, 500m/512Mi limits), `petclinic-db-credentials` references, verified RDS TLS, disabled SQL init and DDL, narrowed Actuator exposure, Config Server's pinned commit. Do not add release or chart-version labels to the selector or pod template.

| Spec or backlog says | Chart does |
|----------------------|------------|
| Image tag in the service file, default `latest` | Digest or tag under `perService` in the environment file; no default |
| `--set image.tag=${SHA}` | `--set-string perService.{service}.image.tag=${SHA}` |
| Dev has smaller resource limits | Same resources everywhere |
| Probe paths with initial delays | Startup, readiness and liveness probes as verified; each has a `type` (`http` or `tcp`) |
| `GIT_REPO` | Git URI plus pinned commit |
| `initContainers` list | `waitFor` names, plus the truststore container when `database.enabled` |

## Render and validate

```bash
./scripts/validate-helm.sh                       # 8 services x dev and prod
./scripts/validate-helm.sh --env dev --service admin-server
./scripts/validate-helm.sh --skip-client-dry-run # fully offline
```

- Installs nothing. `kubectl apply --dry-run=client` reads from the current cluster.
- Dev uses the registry and host from the preserved baseline `k8s/.rendered/helm-baseline-3d00a6b/` and compares objects with it. The baseline is gitignored and contains the account ID and RDS host. Without it the comparison is reported as `SKIP` (`--require-baseline` makes that a failure).
- Prod always uses `scripts/helm-validate/fixtures/prod.yaml`. Those checks prove rendering only.
- genai-service is compared with the committed `dev-genai` sources, not with anything deployed.

To recreate a lost baseline **before any service migrates**: `./scripts/render-k8s.sh --env dev` (reads Terraform outputs and ECR), then `cp -rp k8s/.rendered/dev k8s/.rendered/helm-baseline-3d00a6b`.

Allowed differences between Kustomize and chart output:

| ID | Difference | Reason |
|----|-----------|--------|
| D1 | `petclinic.io/rendered` label absent | Belongs to the Kustomize render guard |
| D2 | `app.kubernetes.io/managed-by: Helm` | Helm ownership |
| D3 | ConfigMap `{service}-config` instead of a hashed name, and the matching `envFrom` | Stable name |
| D4 | Pod annotation `checksum/config` | Rolls pods when configuration changes |

Render one release (dev):

```bash
REGISTRY=$(kubectl -n petclinic-dev get deploy admin-server -o jsonpath='{.spec.template.spec.containers[0].image}' | cut -d/ -f1)
helm template admin-server helm/petclinic-service -n petclinic-dev \
  -f helm-values/admin-server.yaml -f helm-values/dev.yaml \
  --set-string image.registry="$REGISTRY"
```

## Common changes

| Change | Edit |
|--------|------|
| Resources, probes, port, profile, configuration | `helm-values/{service}.yaml` |
| Replicas, HPA, PDB, image | `perService.{service}` in the environment file |
| Add a service | New service file; image (and exceptions) under `perService`; ECR repository; the service lists in `scripts/helm-validate/validate.py`; an ArgoCD Application once E-17 exists |

Then run the validation script. Its baseline comparison and "only `checksum/config`" check protect the migration. They fail on any intended change, so update or retire them in the same change.

Upgrade an already migrated release (needs approval):

```bash
helm upgrade {service} helm/petclinic-service -n petclinic-dev \
  -f helm-values/{service}.yaml -f helm-values/dev.yaml --set-string image.registry="$REGISTRY"
kubectl -n petclinic-dev rollout status deployment/{service} --timeout=8m
```

Database services also need `--set-string database.host="$DB_HOST"`.

## Configuration changes and rollback

The ConfigMap name is stable. The Deployment's pod template carries `checksum/config`, a hash of the ConfigMap data, so a data change starts a rollout and an unchanged upgrade does not.

**How rollback restores configuration:** each release revision stores its full rendered manifest. `helm rollback {service} {revision}` applies that manifest again, which restores the old ConfigMap **data** under the same name and the old checksum in the pod template, so the pods restart with the old settings.

| Caveat | Detail |
|--------|--------|
| Do not use `kubectl rollout undo` | It restores the pod template only. The ConfigMap keeps the new data |
| During a rollout | A pod that restarts reads the current ConfigMap data, whatever its template revision |
| First revision | Nothing earlier to roll back to. Use the recovery procedure |
| Not covered | Secrets, the RDS CA ConfigMap, the database and other shared resources |
| Secret changes | Do not restart pods. Restart deliberately |

No `helm.sh/resource-policy: keep` is used. The existing hashed Kustomize ConfigMaps belong to no release, so Helm does not delete them. **Keep them** until migration and rollback no longer need them.

## Migration rules

- One service at a time, with approval. **Admin Server first:** nothing depends on it and it has no public route.
- Review the exact objects before taking ownership. `--take-ownership` skips Helm's ownership check completely, including objects owned by another release.
- On the initial adopting install: **no `--atomic`** (a failure uninstalls the release and deletes adopted objects) and **no `--force`** (replaces objects).
- **Never `helm uninstall` to undo an adoption.** It deletes the objects in the release.
- No bulk deletion, no scripted ownership changes, no automated deletion of Helm release records.
- **`helm --wait` proves nothing in dev.** Helm v3.22.1 accepts `replicas - maxUnavailable` ready pods, which is 0 here. Use `kubectl rollout status` and check the pod.
- Adoption does not remove live-only fields. Expect the `petclinic.io/rendered` label on object metadata and the `last-applied-configuration` annotation to remain.
- Each adoption restarts the pod once (D2 to D4). With no surge, the service is down for at least its startup time (41 to 81 seconds when first deployed).
- After a service migrates, **do not run `kubectl apply -k` or `kubectl delete -k` on `k8s/.rendered/dev`**, even with a selector that includes it. It would overwrite or delete Helm-managed objects.

Proposed order: admin-server, vets, visits, customers, discovery-server, config-server, api-gateway (public outage).

## Procedure: Admin Server rehearsal

**When:** before the real adoption. Steps 1 to 4 passed on 2026-11-26; step 5 has **not** been run.
**Who:** platform engineer with cluster access, with approval: it creates resources in the dev cluster.
**Time:** about 45 minutes.

The namespace `petclinic-helm-rehearsal` reuses dev's Config Server through a DNS alias. **Isolation from dev Eureka** has two layers:

| Setting | Effect |
|---------|--------|
| `EUREKA_CLIENT_ENABLED`, `EUREKA_CLIENT_REGISTER_WITH_EUREKA`, `EUREKA_CLIENT_FETCH_REGISTRY` all `"false"` | No registration and no registry reads. The config repository sets `override-none`, so these environment variables win (checked 2026-11-26; recheck if the pinned commit changes) |
| No `discovery-server` alias, and no discovery wait container | The configured registry name does not resolve in the namespace |

These settings, the node pin and any marker value are **rehearsal only**. Never use `rehearsal-values.yaml` against `petclinic-dev`.

Before starting, check free memory on each node (the pod uses about 270Mi) and set `NODE` to one with room. Adoption keeps the live-only `nodeSelector`.

**Steps (from the repository root, in one shell):**

1. Prepare variables and a rehearsal copy of the baseline.
   ```bash
   kubectl config current-context    # must be petclinic-dev
   NS=petclinic-helm-rehearsal
   NODE={node-with-free-memory}
   REGISTRY=$(kubectl -n petclinic-dev get deploy admin-server -o jsonpath='{.spec.template.spec.containers[0].image}' | cut -d/ -f1)
   W=$(mktemp -d)
   cp k8s/.rendered/helm-baseline-3d00a6b/manifests.yaml "$W/"
   cat > "$W/kustomization.yaml" <<EOF
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization
   namespace: petclinic-helm-rehearsal
   resources:
     - manifests.yaml
   patches:
     - target: {kind: ConfigMap, name: admin-server-config-cfdd9c84t6}
       patch: |-
         - op: add
           path: /data/EUREKA_CLIENT_ENABLED
           value: "false"
         - op: add
           path: /data/EUREKA_CLIENT_REGISTER_WITH_EUREKA
           value: "false"
         - op: add
           path: /data/EUREKA_CLIENT_FETCH_REGISTRY
           value: "false"
     - target: {kind: Deployment, name: admin-server}
       patch: |-
         apiVersion: apps/v1
         kind: Deployment
         metadata:
           name: admin-server
         spec:
           template:
             spec:
               nodeSelector:
                 kubernetes.io/hostname: $NODE
               initContainers:
                 - name: wait-for-discovery-server
                   \$patch: delete
   EOF
   cat > "$W/rehearsal-values.yaml" <<'EOF'
   rehearsalNamespace: petclinic-helm-rehearsal
   waitFor:
     - config-server
   config:
     EUREKA_CLIENT_ENABLED: "false"
     EUREKA_CLIENT_REGISTER_WITH_EUREKA: "false"
     EUREKA_CLIENT_FETCH_REGISTRY: "false"
   EOF
   REL=(admin-server helm/petclinic-service -n "$NS" -f helm-values/admin-server.yaml -f helm-values/dev.yaml
        -f "$W/rehearsal-values.yaml" --set-string image.registry="$REGISTRY")
   ```
2. Create the namespace, the alias and the Kustomize-style objects.
   ```bash
   kubectl create namespace "$NS"
   kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/warn=restricted
   kubectl -n "$NS" create service externalname config-server --external-name config-server.petclinic-dev.svc.cluster.local
   kubectl apply -k "$W" -l app.kubernetes.io/name=admin-server
   kubectl -n "$NS" rollout status deployment/admin-server --timeout=6m
   ```
3. Review, then adopt.
   ```bash
   helm template "${REL[@]}" > "$W/render.yaml"
   grep -E '^kind:|^  name:' "$W/render.yaml"
   kubectl diff -f "$W/render.yaml"
   helm upgrade --install "${REL[@]}" --take-ownership --dry-run=server >/dev/null
   helm upgrade --install "${REL[@]}" --take-ownership
   kubectl -n "$NS" rollout status deployment/admin-server --timeout=6m
   ```
4. Configuration change and rollback.
   ```bash
   helm upgrade "${REL[@]}" --set-string config.REHEARSAL_MARKER=second
   kubectl -n "$NS" rollout status deployment/admin-server --timeout=6m
   helm rollback admin-server 1 -n "$NS"
   kubectl -n "$NS" rollout status deployment/admin-server --timeout=6m
   kubectl -n "$NS" get configmap admin-server-config -o jsonpath='{.data.REHEARSAL_MARKER}'; echo "<- expect empty"
   helm -n "$NS" history admin-server
   ```
5. Failed adoption. Delete the rehearsal namespace, wait until it is gone, then repeat step 2 with one more patch that gives the old Deployment a different selector, so Helm's change is rejected as immutable.
   ```bash
   kubectl delete namespace "$NS"
   cat >> "$W/kustomization.yaml" <<'EOF'
     - target: {kind: Deployment, name: admin-server}
       patch: |-
         - op: replace
           path: /spec/selector/matchLabels/app.kubernetes.io~1name
           value: admin-server-legacy
         - op: replace
           path: /spec/template/metadata/labels/app.kubernetes.io~1name
           value: admin-server-legacy
   EOF
   # repeat step 2, then:
   helm upgrade --install "${REL[@]}" --take-ownership   # expected to fail on the Deployment
   helm -n "$NS" history admin-server                    # expected: revision 1, failed
   ```
   Practise the [recovery procedure](#procedure-recover-from-a-failed-initial-adoption) with `$NS` and `$W`. In this round the Service selects no pods from the start, because only the Deployment's selector differs.

**Verify:**
- Step 3: release `deployed`; four objects annotated for the release; one new ConfigMap `admin-server-config`; the old hashed ConfigMap still present; selector unchanged; pod Ready.
- Before step 2 and after every step: dev Eureka's instance list (IDs, addresses, registration times) is unchanged. `getent hosts discovery-server` in the rehearsal pod fails and `/applications` returns an empty list. If any of this differs, stop and delete the rehearsal namespace.
- No object in `petclinic-dev` changed.

**Rollback:** `kubectl delete namespace petclinic-helm-rehearsal` (with approval). Check the name before running it.

### Rehearsal results (2026-11-26)

Steps 1 to 4 ran in the dev cluster. The namespace was deleted afterwards.

| Step | Helm revision | ConfigMap in use | Checksum | Result |
|------|---------------|------------------|----------|--------|
| Kustomize-style baseline | none | `admin-server-config-cfdd9c84t6` | none | Healthy |
| Adoption | 1, install | `admin-server-config` | `52ef51af` | Healthy |
| Marker upgrade | 2 | same, marker added | `03fe4790` | Healthy, marker set in the container |
| `rollback ... 1` | 3 | same, marker removed | `52ef51af` | Healthy, marker unset |

- Health: rollout complete, pod Ready, 0 restarts, health, readiness, liveness and UI 200, no `ERROR` log lines. Startup and readiness probes were refused while pods started.
- Adoption kept object UIDs, the Service cluster IP and both selectors. The old ConfigMap was retained and unowned.
- Live-only fields survived: the render label, `last-applied-configuration` and the node pin. `kubectl diff` showed the label and pin as removed, so it is **not** an exact preview of adoption.
- Rollback restored the ConfigMap data and checksum of revision 1.
- Isolation held at every checkpoint. After deletion, the cluster-scoped object list, Helm releases and checked dev objects matched the starting snapshot.

**Not tested by this rehearsal:**

| Scenario | State |
|----------|-------|
| Failed initial adoption (step 5) | Not run |
| [Restoring workloads](#a-restore-the-workload) after a failure | Not run |
| [Repairing Helm release state](#b-repair-helm-release-state), including a `pending-install` release and manual record removal | Not run |
| Returning from Helm to the Kustomize objects | Not run |
| Admin with service discovery, and the discovery wait container | Excluded by the isolation settings |
| Database services | Not covered |

## Procedure: Admin Server adoption

**When:** after the rehearsal passes. **Run once in dev on 2026-11-26** ([result](#adoption-result-2026-11-26)). Do not repeat it while the release exists.
**Who:** platform engineer, with approval.
**Time:** 20 minutes, including about a minute of Admin Server downtime.

Exact objects:

| Object | Action |
|--------|--------|
| ServiceAccount `admin-server` | Adopt |
| Service `admin-server` | Adopt |
| Deployment `admin-server` | Adopt; one restart |
| ConfigMap `admin-server-config` | Create |
| ConfigMap `admin-server-config-cfdd9c84t6` | Untouched, retained |

**Steps (from the repository root, in one shell):**

1. Preflight (read only).
   ```bash
   kubectl config current-context    # must be petclinic-dev
   git status --short && git log --oneline -1
   ./scripts/validate-helm.sh --env dev --service admin-server --require-baseline
   BASE=k8s/.rendered/helm-baseline-3d00a6b
   (cd "$BASE" && sha256sum -c SHA256SUMS)
   kubectl diff -k "$BASE" -l app.kubernetes.io/name=admin-server && echo "live matches baseline"
   helm list -n petclinic-dev --all
   kubectl -n petclinic-dev get sa/admin-server svc/admin-server deploy/admin-server \
     -o custom-columns='KIND:.kind,OWNER:.metadata.labels.app\.kubernetes\.io/managed-by,RELEASE:.metadata.annotations.meta\.helm\.sh/release-name'
   kubectl -n petclinic-dev get configmap admin-server-config    # expect NotFound
   ```
   Stop if there is any diff, an `admin-server` release, a release annotation, or an existing `admin-server-config`.
2. Render and review the exact objects.
   ```bash
   REGISTRY=$(kubectl -n petclinic-dev get deploy admin-server -o jsonpath='{.spec.template.spec.containers[0].image}' | cut -d/ -f1)
   W=$(mktemp -d)
   REL=(admin-server helm/petclinic-service -n petclinic-dev -f helm-values/admin-server.yaml -f helm-values/dev.yaml
        --set-string image.registry="$REGISTRY")
   helm template "${REL[@]}" > "$W/render.yaml"
   grep -E '^kind:|^  name:' "$W/render.yaml"      # exactly the four objects above
   kubectl diff -f "$W/render.yaml"                # only D1 to D4
   helm upgrade --install "${REL[@]}" --take-ownership --dry-run=server >/dev/null
   kubectl -n petclinic-dev get sa/admin-server svc/admin-server deploy/admin-server configmap/admin-server-config-cfdd9c84t6 -o yaml > "$W/before.yaml"
   ```
3. Adopt. No `--atomic`, no `--force`.
   ```bash
   helm upgrade --install "${REL[@]}" --take-ownership
   kubectl -n petclinic-dev rollout status deployment/admin-server --timeout=6m
   ```

**Verify:**
```bash
helm -n petclinic-dev history admin-server
kubectl -n petclinic-dev get deploy/admin-server -o jsonpath='{.spec.selector.matchLabels}{"\n"}'
kubectl -n petclinic-dev get pods -l app.kubernetes.io/name=admin-server
kubectl -n petclinic-dev get configmap -l app.kubernetes.io/name=admin-server
kubectl -n petclinic-dev logs deployment/admin-server --tail=60
```
Then port-forward `svc/admin-server 9090:9090`, open `http://localhost:9090`, and confirm ADMIN-SERVER is `UP` in Eureka. Observe before the next service.

After acceptance only, remove the stale annotation so a later `kubectl apply` has less to act on:
```bash
kubectl -n petclinic-dev annotate sa/admin-server svc/admin-server deploy/admin-server kubectl.kubernetes.io/last-applied-configuration-
```
Do this per service, never in bulk. The recovery below relies on that annotation, so keep it until you accept the adoption.

**Rollback:** the recovery procedure below.

### Adoption result (2026-11-26)

| Check | Result |
|-------|--------|
| Release | `admin-server` in `petclinic-dev`, revision 1 `deployed`, four objects |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `admin-server-config` created |
| Unchanged | Selectors, Service cluster IP, image digest, resources, probes, security contexts, configuration data, both dependency waits |
| Rollout | One restart; new pod created 23:51:13Z, Ready 23:51:53Z, 0 restarts |
| Health | Endpoint ready; health, readiness, liveness and UI 200; five applications `UP` in Admin; no `ERROR` log lines |
| Eureka | One ADMIN-SERVER entry, the new instance; the old entry was gone about 50s after Ready |
| Other services | Same pods, Ready, 0 restarts; checked objects unchanged; HTTPS 200, 10 owners, 6 vets |
| Retained live-only fields | `petclinic.io/rendered` label and `last-applied-configuration` on the three adopted objects |
| Retained objects | ConfigMap `admin-server-config-cfdd9c84t6`, unowned; the previous ReplicaSet at 0 replicas |
| Not tested | `helm rollback` (no earlier revision), failed-adoption recovery, return to Kustomize |

**`kubectl apply -k k8s/.rendered/dev` would now overwrite the Admin release.** See [Migration rules](#migration-rules).

## Procedure: recover from a failed initial adoption

**When:** the adopting install fails, or the adopted pod does not become Ready. **Not tested.**
**Who:** platform engineer, with approval for each change.
**Time:** 15 minutes.

There are two separate problems: **the workload** (restore service first) and **Helm's release state** (repair afterwards).

First look, without changing anything. Do not run `helm uninstall`.
```bash
helm -n petclinic-dev history admin-server
kubectl -n petclinic-dev get deploy,svc,sa,configmap -l app.kubernetes.io/name=admin-server
kubectl -n petclinic-dev get events --sort-by=.lastTimestamp | grep admin-server
```

| Situation | Meaning |
|-----------|---------|
| Command failed and no release is listed | Refused before any change (render, ownership or API validation). Fix and start over |
| Release `failed` | Some objects may be patched or created, others not |
| Release `deployed` but pod not Ready | Helm applied everything. Expected with this dev strategy, because Helm does not wait for readiness |
| Release `pending-install` | The command was interrupted. Helm refuses further upgrades |

### A. Restore the workload

1. Reapply the saved Kustomize objects for this service. The old ConfigMap is still there.
   ```bash
   BASE=k8s/.rendered/helm-baseline-3d00a6b
   kubectl diff  -k "$BASE" -l app.kubernetes.io/name=admin-server
   kubectl apply -k "$BASE" -l app.kubernetes.io/name=admin-server
   kubectl -n petclinic-dev rollout status deployment/admin-server --timeout=6m
   ```
2. `kubectl apply` restores the fields it manages but leaves what Helm added: `meta.helm.sh/*` annotations, ConfigMap `admin-server-config` and the pod annotation `checksum/config`. They do not affect the running service. To remove the pod annotation (starts another rollout):
   ```bash
   kubectl -n petclinic-dev patch deployment admin-server --type=json \
     -p='[{"op":"remove","path":"/spec/template/metadata/annotations/checksum~1config"}]'
   ```
3. Confirm with `kubectl diff -k` (no output) and the verification checks.

For the rehearsal, use `-k "$W"` and `-n "$NS"`.

### B. Repair Helm release state

Restoring the workload does **not** change Helm's record. Choose one:

| Option | When | How |
|--------|------|-----|
| Fix forward | Cause understood, adoption still wanted | Correct it and run `helm upgrade` with the same files. Helm can upgrade a `failed` first revision. Not possible while `pending-install` |
| Abandon | Adoption dropped, or `pending-install` | A person removes the release record by hand, as below |

Leaving the record in place is unsafe: a later `helm uninstall` would delete the restored objects.

**Manual removal of a release record.** Deliberately not scripted. It deletes Helm's history for this release only.
```bash
kubectl -n petclinic-dev get secret -l owner=helm,name=admin-server -o name
```
Check that every name is `secret/sh.helm.release.v1.admin-server.v{N}`. After a second person agrees, delete each listed record individually by its full name with `kubectl -n petclinic-dev delete`. Then remove the leftover `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace` annotations from the three restored objects, and decide separately whether to delete ConfigMap `admin-server-config`. Confirm with `helm list -n petclinic-dev --all`.

## Later work

| Item | State |
|------|-------|
| Stage 2 (after the baseline migration is verified): add `podAnnotations: {}`, render it conditionally at `spec.template.metadata.annotations`, and set `prometheus.io/scrape: "true"` for api-gateway only | **Not implemented**, kept as a separate upgrade for assignment revision-history evidence. The template already has an `annotations` block for the checksum: merge into it, do not add a second key |
| genai-service | Enter the OpenAI key (`docs/secret-rotation.md`), apply the optional ExternalSecret, confirm it is Ready, check capacity, then render and install. Eight-release verification stays pending until then |
| Prod | Needs released images, a registry and database host, prod ExternalSecrets, Metrics Server and capacity |

## ArgoCD integration

ArgoCD is not installed (E-17). Expected shape per Application: chart path `helm/petclinic-service`, release name equal to the service, value files `helm-values/{service}.yaml` then `helm-values/{env}.yaml`.

Open decisions for E-17 and E-10:

- `image.registry` and `database.host` must come from Application parameters or from Git. Committing the registry puts the account ID in the repository.
- CI should update `perService.{service}.image` in the environment file, not the service file.
- ArgoCD renders the chart and applies it itself, without Helm release history. After the handover, roll back through Git or ArgoCD, not `helm rollback`.
