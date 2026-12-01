# Helm guide

**Last Updated:** 2026-11-27

**Purpose:** Structure, values conventions, validation and migration plan for the generic chart `helm/petclinic-service/` (PETPLAT-107 to 111). **All seven services deployed in dev are Helm releases.** genai-service is not deployed. Shared resources, including the Ingress, are still applied outside Helm ([Structure and ownership](#structure-and-ownership)).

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
10. [Procedure: adopt a database service](#procedure-adopt-a-database-service)
11. [API Gateway revision 2 upgrade (2026-11-27)](#api-gateway-revision-2-upgrade-2026-11-27)
12. [Procedure: recover from a failed initial adoption](#procedure-recover-from-a-failed-initial-adoption)
13. [Later work](#later-work)
14. [ArgoCD integration](#argocd-integration)

## Status

| Item | State |
|------|-------|
| Chart, values, `scripts/validate-helm.sh` | Written and validated locally |
| Admin Server rehearsal (isolated namespace) | **Passed** 2026-11-26: adoption, upgrade, rollback ([results](#rehearsal-results-2026-11-26)) |
| admin-server in dev | **Migrated** 2026-11-26, release revision 1 ([result](#adoption-result-2026-11-26)). Acceptance pending: `last-applied` annotations kept |
| vets-service in dev | **Migrated** 2026-11-27, release revision 1 ([result](#vets-adoption-result-2026-11-27)). Acceptance pending |
| visits-service in dev | **Migrated** 2026-11-27, release revision 1 ([result](#visits-adoption-result-2026-11-27)). Acceptance pending |
| customers-service in dev | **Migrated** 2026-11-27, release revision 1 ([result](#customers-adoption-result-2026-11-27)). Acceptance pending |
| discovery-server in dev | **Migrated** 2026-11-27, release revision 1. The run's rollout command failed on local connectivity; later checks passed; outage measurement incomplete ([result](#discovery-adoption-result-2026-11-27)). Acceptance pending |
| config-server in dev | **Migrated and accepted** 2026-11-27, release revision 1. The configuration comparison gate failed as written; only clone directory names differed. Outage not measured ([result](#config-server-adoption-result-2026-11-27)) |
| api-gateway in dev | **Migrated and accepted** 2026-11-27 as revision 1 ([adoption](#api-gateway-adoption-result-2026-11-27)). **Upgraded to revision 2** 2026-11-27 with the scrape annotation, commit `a975214` ([upgrade](#api-gateway-revision-2-upgrade-2026-11-27)). Rollback **not tested** |
| Services in dev | **Seven deployed**, all Helm releases: api-gateway at revision 2, the other six at revision 1. genai-service, the eighth, is pending |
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

If the CA bundle changes, apply `k8s/base/rds-ca`, put the new name in `rdsCa.configMapName` and upgrade the three database releases (customers, visits, vets).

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
| D5 | Pod annotations declared in the service file's `podAnnotations`. Committed: `prometheus.io/scrape: "true"` on api-gateway only | Added after the migration |
| D6 | Dev only: an image tag in `dev.yaml` in place of the baseline digest | Written by CI ([CI guide](ci-guide.md)) |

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
| Pod annotations | `podAnnotations` in `helm-values/{service}.yaml`: valid annotation names with string values (quote `"true"` and numbers); `checksum/config` is reserved. Restarts the pod |
| Add a service | New service file; image (and exceptions) under `perService`; ECR repository; the service lists in `scripts/helm-validate/validate.py`; an ArgoCD Application once E-17 exists |

Then run the validation script. Its comparison with the Kustomize reference protects the migration: apart from differences D1 to D6 it fails on any change, including an intended one, so update or retire it in the same change. Annotations declared in a service file's `podAnnotations` are accepted (D5). A separate check requires `prometheus.io/scrape` on api-gateway and on no other service.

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
- Each adoption restarts the pod once (D2 to D4). With no surge, the service is down for at least its startup time (41 to 81 seconds when first deployed), plus the time the gateway takes to route to the new instance.
- After a service migrates, **do not run `kubectl apply -k` or `kubectl delete -k` on `k8s/.rendered/dev`**, even with a selector that includes it. It would overwrite or delete Helm-managed objects.

Order used: admin-server, vets, visits, customers, discovery-server, config-server, api-gateway. All are migrated.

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
   # The context must be the exact EKS ARN of petclinic-dev in eu-central-1. Continue only on "context OK".
   ARN=$(timeout 120 aws eks describe-cluster --region eu-central-1 --name petclinic-dev --query cluster.arn --output text)
   [[ "$ARN" == arn:aws:eks:eu-central-1:*:cluster/petclinic-dev && "$(kubectl config current-context)" == "$ARN" ]] \
     && echo "context OK" || echo "STOP: wrong context"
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
   # The context must be the exact EKS ARN of petclinic-dev in eu-central-1. Continue only on "context OK".
   ARN=$(timeout 120 aws eks describe-cluster --region eu-central-1 --name petclinic-dev --query cluster.arn --output text)
   [[ "$ARN" == arn:aws:eks:eu-central-1:*:cluster/petclinic-dev && "$(kubectl config current-context)" == "$ARN" ]] \
     && echo "context OK" || echo "STOP: wrong context"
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

## Procedure: adopt a database service

**When:** after Admin, one service per approval. Run for vets-service, visits-service and customers-service.
**Who:** platform engineer, with approval.
**Time:** 20 minutes, with a public outage of that service's API.

Follow [Admin Server adoption](#procedure-admin-server-adoption) with the service name substituted, plus:

1. Supply the database host from the live ConfigMap. It is not a secret, but do not commit it.
   ```bash
   SVC={service}
   REGISTRY=$(kubectl -n petclinic-dev get deploy "$SVC" -o jsonpath='{.spec.template.spec.containers[0].image}' | cut -d/ -f1)
   OLDCM=$(kubectl -n petclinic-dev get deploy "$SVC" -o jsonpath='{.spec.template.spec.containers[0].envFrom[0].configMapRef.name}')
   DB_HOST=$(kubectl -n petclinic-dev get configmap "$OLDCM" -o jsonpath='{.data.SPRING_DATASOURCE_URL}' | sed -E 's#^jdbc:mysql://([^:/]+):.*#\1#')
   REL=("$SVC" helm/petclinic-service -n petclinic-dev -f "helm-values/$SVC.yaml" -f helm-values/dev.yaml
        --set-string image.registry="$REGISTRY" --set-string database.host="$DB_HOST")
   ```
2. Capacity: compare each node's **available memory** (kubelet `stats/summary`, as in [Capacity checks](kubernetes-deployment.md#procedure-deploy-only-config-server)) with the running pod's working set. The scheduler places by requests, which are far below actual use here, so it can choose a node without enough memory. If it can, stop and get approval to [cordon that node](#temporarily-excluding-a-node).
3. Preflight: ExternalSecret `petclinic-db-credentials` Ready and ConfigMap `rds-ca-9779bd495h` present. Do not read Secret values.
4. Compare env, secret references, init containers, volumes and ConfigMap data with live. `SPRING_SQL_INIT_MODE` must be `never` and DDL `none`.
5. Record the service's read response before adopting and compare it afterwards. Take the routes from the controller source and the gateway configuration. Run no write requests. For visits (`VisitResource`, behind `/api/visit/**`):
   ```bash
   B=https://petclinic-dev.godlonlabs.com.ng
   curl -s "$B/api/visit/pets/visits?petId=1,2,3,4,5,6,7,8,9,10,11,12,13" | jq '.items | length'   # 4 seeded visits
   curl -s "$B/api/visit/owners/6/pets/7/visits" | jq length                                       # 2
   curl -s "$B/api/visit/owners/6/pets/8/visits" | jq length                                       # 2
   ```
   For customers (`OwnerResource` and `PetResource`, behind `/api/customer/**`):
   ```bash
   curl -s "$B/api/customer/owners" | jq '{owners: length, pets: ([.[].pets[]] | length)}'        # 10 and 13
   curl -s "$B/api/customer/petTypes" | jq length                                                  # 6
   ```
6. Poll the service's public route and the other public reads during the rollout to measure the outage.

**Verify:** as for Admin, plus three certificates in the `build-rds-truststore` log, no TLS or SQL errors, and the same read data through the public gateway.

**Rollback:** the recovery procedure below, with the service name substituted.

### Temporarily excluding a node

Only with approval: it changes a node. Cordoning stops new pods from being scheduled there; running pods stay. Do not drain.

1. Record the starting state. If it is already `true`, someone else cordoned the node: do not uncordon it.
   ```bash
   NODE={node-name}
   kubectl get node "$NODE" -o jsonpath='{.spec.unschedulable}{"\n"}'    # expect empty
   ```
2. `kubectl cordon "$NODE"`, then recheck that every remaining node has enough free memory, requests and pod slots. If not, uncordon and stop.
3. Adopt and wait for the rollout.
4. **Always** uncordon afterwards, including after a failure, and confirm:
   ```bash
   kubectl uncordon "$NODE"
   kubectl get node "$NODE" -o jsonpath='{.spec.unschedulable}{"\n"}'    # expect empty
   ```

Run steps 2 to 4 in one script with an exit trap, so an interrupted session does not leave the node cordoned. Retry the uncordon and verify it with a successful read of the node; a failed read is not proof. A trap cannot run after `kill -9` or a workstation shutdown, so check the node afterwards.

If more than one node must be excluded, get approval for each and record each starting state. State the capacity gate **after** placement, for every node left eligible: available memory, plus the old pod's working set if it runs there, minus the replacement estimate. The Config Server run required at least 450Mi.

### Vets adoption result (2026-11-27)

| Check | Result |
|-------|--------|
| Release | `vets-service` in `petclinic-dev`, revision 1 `deployed`, four objects |
| Preflight | Live matched the baseline; 25 of 25 compared fields matched the render; diff showed only D1 to D4; server dry run passed |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `vets-service-config` created |
| Unchanged | Selectors, cluster IP, image digest, profiles `docker,mysql,production`, probes, three init containers, secret references |
| Database | Truststore with 3 certificates; running URL uses `VERIFY_IDENTITY` with no system-trust fallback; SQL init `never`, DDL `none`; no TLS, SQL or schema-script log matches |
| Rollout | New pod created 00:07:41Z, Ready 00:08:43Z, 0 restarts |
| Health | Endpoint ready; health, readiness and liveness 200; no `ERROR` log lines; cache and trace-export warnings |
| Reads | 6 vets, 5 specialty links, identical response before and after, direct and public |
| Eureka | One VETS-SERVICE entry, the new instance |
| **Public outage** | `/api/vet/vets` returned 503 or timed out from about 00:07:41Z until 00:09:02Z (**about 80s**, sampled every few seconds), ending about 20s after the pod was Ready. Homepage and owners: no failed samples |
| Other resources | Other pods, releases, Eureka entries, shared resources and checked objects unchanged |
| Retained | `petclinic.io/rendered` label and `last-applied-configuration` on adopted objects; ConfigMap `vets-service-config-9647c86g66`; previous ReplicaSet at 0 |
| Not tested | `helm rollback`, failed-adoption recovery, return to Kustomize, writes |

### Visits adoption result (2026-11-27)

| Check | Result |
|-------|--------|
| Release | `visits-service` in `petclinic-dev`, revision 1 `deployed`, four objects, chart from commit `d52f7d0` |
| Preflight | Live matched the baseline; 25 of 25 compared fields matched the render; diff showed only D1 to D4; server dry run passed |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `visits-service-config` created |
| Unchanged | Selectors, cluster IP, image digest, profiles `docker,mysql`, probes, three init containers, secret references |
| Database | Truststore with 3 certificates; `VERIFY_IDENTITY` with no system-trust fallback; SQL init `never`, DDL `none`; no TLS, SQL or schema-script log matches |
| Rollout | New pod created 00:20:59Z, Ready 00:22:10Z, 0 restarts, init containers exited 0 |
| Health | Endpoint ready; health, readiness and liveness 200; no `ERROR` log lines; load-balancer cache, deprecation and trace-export warnings |
| Reads | 4 seeded visits (IDs 1 to 4, pets 7 and 8). Four direct visit routes and the gateway owner aggregate identical before and after |
| Eureka | One VISITS-SERVICE entry, the new instance, `UP` |
| **Public outage** | `/api/visit/pets/visits` returned only 503 from 00:20:58.8Z to 00:22:32.9Z; first success 00:22:33.5Z (**about 95s**), 23s after the pod was Ready |
| Other public reads | Homepage, owners, vets: no failed samples |
| Other resources | Other pods, releases, Eureka entries, shared resources and checked objects unchanged |
| Retained | `petclinic.io/rendered` label and `last-applied-configuration` on adopted objects; ConfigMap `visits-service-config-9647c86g66`; previous ReplicaSet at 0 |
| Not tested | `helm rollback`, failed-adoption recovery, return to Kustomize, writes |

### Customers adoption result (2026-11-27)

| Check | Result |
|-------|--------|
| Release | `customers-service` in `petclinic-dev`, revision 1 `deployed`, four objects, chart from commit `d52f7d0` |
| Preflight | No release or other owner; live matched the baseline; 25 of 25 compared fields matched the render; diff showed only expected changes; server dry run passed |
| Capacity stop | The first attempt stopped before any change: `ip-10-0-2-114`, the likely placement, had about 375Mi available and the pod used 399Mi |
| Cordon | Approved. `ip-10-0-2-114` was schedulable, cordoned from about 08:18Z, uncordoned and verified schedulable at 08:24:02Z. No drain; its pods kept running |
| Placement | New pod on `ip-10-0-1-167`; about 400Mi available there afterwards |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `customers-service-config` created |
| Unchanged | Selectors, cluster IP, image digest, profiles `docker,mysql`, resources, probes, three init containers, secret references |
| Database | Truststore with 3 certificates; `VERIFY_IDENTITY` with no system-trust fallback; SQL init `never`, DDL `none`; no TLS, SQL or schema-script errors in the log |
| Rollout | New pod created 08:20:36Z, Ready 08:21:58Z, 0 restarts, init containers exited 0 |
| Health | Endpoint ready; health, readiness and liveness 200; no `ERROR` log lines; load-balancer cache, deprecation and trace-export warnings |
| Reads | 10 owners, 13 pets, 6 pet types. Owner list, one owner, pet types and all 13 pet routes identical before and after, public and direct |
| Eureka | One CUSTOMERS-SERVICE entry, the new instance, `UP` |
| **Public outage** | `/api/customer/owners` returned only 503 from 08:20:37.0Z to 08:22:05.6Z; first success 08:22:08.2Z (**about 90s**). `/api/gateway/owners/6`, which depends on it, failed over about the same period |
| Other public reads | Homepage and Visits: no failed samples. Vets: one request timed out (08:22:00.8Z, 5s limit); the next sample succeeded. Cause not determined; the Vets pod did not restart |
| Other resources | Other pods, releases, Eureka entries, shared resources and checked objects unchanged |
| Retained | `petclinic.io/rendered` label and `last-applied-configuration` on adopted objects; ConfigMap `customers-service-config-9647c86g66`; previous ReplicaSet at 0 |
| Not tested | `helm rollback`, failed-adoption recovery, return to Kustomize, writes |

### Discovery adoption result (2026-11-27)

Times are UTC.

**The run.** Helm succeeded, but the run's rollout command failed on this workstation's connection to the cluster API, so the script stopped as designed.

| Time | Event |
|------|-------|
| 09:23:08 | `ip-10-0-2-114` confirmed cordoned (approved; no drain) |
| 09:25:17 | Capacity recheck on the other two nodes passed |
| 09:25:54 to 09:26:58 | `helm upgrade --install --take-ownership` returned 0, revision 1 `deployed`. No `--atomic`, no `--force` |
| 09:29:10 | `kubectl rollout status` returned 1: DNS lookup of the cluster API endpoint timed out (`i/o timeout` from the local resolver) |
| 09:30:15 | Script stopped. Its Eureka wait and extended sampling did not run |
| about 09:37 | An uncordon command succeeded; earlier attempts could not be verified |
| 09:40:43 | `ip-10-0-2-114` **verified schedulable** |

**Later read-only checks** (09:42 to 09:45):

| Check | Result |
|-------|--------|
| Rollout | `kubectl rollout status` successful. Pod on `ip-10-0-1-167`, created 09:26:57, Ready 09:27:38, 0 restarts, init container exited 0 |
| Health | Pod Ready, endpoint ready, registry API answering; 98 log lines, no `ERROR`, 11 `WARN` (including clients re-registering). Actuator health URLs were not requested separately |
| Eureka | **Exactly five entries, all `UP`**, no duplicates, matching the running Admin, Gateway, Customers, Vets and Visits pods; registered 09:27:42 to 09:27:51 |
| Public data | Homepage 200; 10 owners, 13 pets, 6 pet types, 6 vets, 4 visits; **content unchanged** from before the adoption |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `discovery-server-config` created |
| Unchanged | Selectors, cluster IP, 1 replica, image digest, resources, probes. Before adoption, 23 of 23 compared fields (including the Config Server wait, configuration and standalone Eureka settings) matched the render |
| Other resources | Other six pods, other releases, shared resources and checked objects unchanged; ConfigMap `discovery-server-config-cfdd9c84t6` unchanged and unowned |
| Nodes | All schedulable, no taints, no `MemoryPressure` |

**Public routing: measurement incomplete.** No outage duration is claimed.

- The only HTTP errors sampled were on Visits: four 503 responses between 09:27:39.8 and 09:28:06.8, with one request without a response in the same run; the next 200 was at 09:28:12.8.
- Every sampled route, including the homepage, also had requests with no response within 5 seconds, some before the adoption. Their causes were not recorded, so they cannot be attributed to the service or to the workstation.
- Sampling ended at 09:40:42.

**Not tested:** `helm rollback`, failed-adoption recovery, return to Kustomize, writes. The retained `petclinic.io/rendered` label and `last-applied-configuration` annotation were not rechecked after the run.

### Config Server adoption result (2026-11-27)

Times are UTC. **Migration accepted 2026-11-27. One gate failed as written** (configuration comparison); it was accepted after the offline comparison below.

| Check | Result |
|-------|--------|
| Release | `config-server` in `petclinic-dev`, revision 1 `deployed`, four objects, chart and values equal to commit `d52f7d0`. No `--atomic`, `--force` or prior deletion |
| Preflight | No release or other owner; live matched the baseline; render validation 7 of 7; render matched live in image, environment, probes, resources, configuration data, selector and ports; server dry run passed; pinned commit fetchable and image digest in ECR. One API request timed out and succeeded on retry |
| Capacity gate | Only `ip-10-0-2-107` left eligible. Projected remaining after the replacement (estimate 233Mi): 711Mi before cordon, 709Mi after; gate 450Mi; 9 of 11 pods with the replacement |
| Cordon | Approved for `ip-10-0-2-114` and `ip-10-0-1-167`, both initially schedulable; cordons verified 18:14:52 and 18:15:31. No drain. **Verified schedulable** 18:17:28 and 18:17:35; all three nodes checked again by 18:18:31 |
| Helm | 18:16:12 to 18:16:19, returned 0 |
| Rollout | New pod on `ip-10-0-2-107`, created 18:16:19, Ready 18:16:50, 0 restarts. Two startup probe "connection refused" warnings while starting |
| Logs | 54 lines, no `ERROR` or `WARN` |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `config-server-config` created |
| Unchanged | Selectors, cluster IP, image digest, probes; ConfigMap `config-server-config-t42g8k94mk` unchanged and unowned |
| Endpoint | One ready endpoint, the new pod |
| Other workloads | Other six pods unchanged and Ready; other five releases unchanged |
| Eureka | The same five instances as before, all `UP` |
| Public reads | Homepage 200; 10 owners, 13 pets, 6 pet types, 6 vets, 4 visits; API response content unchanged |
| Node memory after | One reading at 18:21:27: `ip-10-0-2-107` 717Mi available; Config Server working set 201Mi. All three nodes Ready, schedulable, no taints, no memory, disk or PID pressure |
| Retained | `petclinic.io/rendered` label and `last-applied-configuration` on the three adopted objects; the old ConfigMap; previous ReplicaSet at 0 |

**Configuration comparison.** Eight responses (`/application/default` and `/{service}/docker` for api-gateway, customers, visits, vets, discovery-server, admin-server and genai) were saved before and after.

- The gate required identical responses and **failed**: the raw responses differed in 24 places, all in `propertySources[].name`.
- The raw differences were only the temporary clone directory (`/tmp/config-repo-{number}`), which changes with each fresh clone. None remained after normalising that number.
- Property values and source ordering (compared position by position) were equivalent, and every response reported commit `323993ce2519c6d02df63e08bf4458d123d3b611` before and after.

A future comparison must normalise the clone directory.

**Exit codes.** The migration script exited **4** (one failed check). The background wrapper reported **exit code 0**, which was misleading: it reflected the wrapper's last command, which printed the log, not the script.

**Outage not measured.** Nothing sampled Config Server or the public routes during the rollout. No duration is claimed.

**Not tested:** `helm rollback`, failed-adoption recovery, return to Kustomize, a client service restarting against the new pod, writes.

### API Gateway adoption result (2026-11-27)

Times are UTC. Every scripted check passed; the script exited 0. **Migration accepted 2026-11-27.** Revision 1, recorded here, was later superseded by [revision 2](#api-gateway-revision-2-upgrade-2026-11-27).

| Check | Result |
|-------|--------|
| Release | `api-gateway` in `petclinic-dev`, revision 1 `deployed`, four objects, chart and values equal to commit `d52f7d0`. `--take-ownership`; no `--atomic`, `--force` or prior deletion |
| Preflight | No release or other owner; live matched the baseline; render validation 7 of 7; render matched live in image, environment, resources, probes, dependency waits, security context, configuration data, selector and ports; server dry run passed; Ingress matched its template |
| Capacity gate | Only `ip-10-0-2-107` left eligible. Remaining after the replacement (estimate 335Mi): 705Mi before cordon, 699Mi after; gate 450Mi; 9 of 11 pods with the replacement |
| Cordon | Approved for `ip-10-0-2-114` and `ip-10-0-1-167`, both initially schedulable; cordons verified 18:50:51 and 18:51:19. No drain. **Verified schedulable** 18:53:35 and 18:53:44; all three nodes again by 18:56:43 |
| Helm | 18:52:12 to 18:52:24, returned 0 |
| Rollout | New pod on `ip-10-0-2-107` (`10.0.2.27`), created 18:52:24, Ready 18:53:15, 0 restarts, both init containers exited 0. Four startup probe "connection refused" warnings |
| ALB target | New IP `healthy` on 8080 and the single ready Service endpoint, first observed 18:53:53. Old IP `10.0.2.171` was `draining` |
| Public reads | Three consecutive rounds (18:53:57 to 18:54:32): homepage, owners, owner 6, pet types, vets, visits, owner aggregate and `/actuator/health` 200 with content unchanged; GenAI 503 as before. Counts before adoption: 10 owners, 13 pets, 6 pet types, 6 vets, 4 visits |
| Objects | ServiceAccount, Service, Deployment adopted with the same UIDs; ConfigMap `api-gateway-config` created |
| Unchanged | Service ClusterIP, ports and selectors; image digest; resources (128m/256Mi requests, 500m/512Mi limits); probes, waits, security context, strategy; ConfigMap `api-gateway-config-cfdd9c84t6` |
| Routing unchanged | Ingress and TargetGroupBinding; load balancer, listeners, rules, TLS policy, certificate (`ISSUED`), target group settings and attributes |
| Other workloads | Other six pods unchanged and Ready; other six releases unchanged |
| Eureka | Five clients `UP`; the Gateway entry is the new pod; the other four unchanged |
| Logs | 163 lines, no `ERROR`; 53 `WARN` ([review](#gateway-warning-review-2026-11-27)) |
| Retained | `petclinic.io/rendered` label and `last-applied-configuration` on the three adopted objects; the old ConfigMap |

**Public outage: bounded, not measured exactly.** Samples were sequential, from one workstation, on `/`, `/api/customer/owners`, `/api/vet/vets` and `/api/visit/pets/visits?petId=7,8`, with the ALB's HTTP redirect as control.

| Bound | Time |
|-------|------|
| Last successful samples before | 18:52:09.8 to 18:52:12.1 |
| First failed samples | 18:52:30.8 to 18:52:32.6 |
| Last failed samples | 18:52:59.1 to 18:53:02.2 |
| Next successful samples | 18:53:45.2 to 18:53:48.8 |

- **HTTP failures observed:** 15 responses of 503 with `Server: awselb/2.0`, from 18:52:31.4 to 18:53:02.2. All four routes returned them.
- **Inconclusive:** one request to `/` got no response (18:52:30.8). The control earlier in that round succeeded.
- **Enclosing window:** 95 to 97 seconds per route, from the last success to the next success. If the outage was one continuous period, it was no longer than this.
- **Sampling gaps:** no route was sampled between 18:52:12.2 and 18:52:30.7, while Helm ran; there was another gap of about 18s between 18:52:32 and 18:52:50; and **each route had a gap of about 46 to 48s between its last failure (18:52:59 to 18:53:02) and its next success (18:53:45 to 18:53:49)**, covering the rollout check and uncordon. Recovery may have occurred anywhere in that last gap.
- The control had no failures.

**Readiness and the ALB:** the namespace has no pod readiness gate, so Kubernetes Ready does not prove the ALB is serving. Check target health after any Gateway rollout.

**Later node check** (one reading, 19:03:55): `ip-10-0-2-107` 708Mi available, no pressure, schedulable; Gateway working set 304Mi, Config Server 223Mi; both pods Ready, 0 restarts.

**Not tested or measured:** `helm rollback`, failed-adoption recovery, return to Kustomize, writes.

#### Gateway warning review (2026-11-27)

The 53 `WARN` lines in the log saved at 18:56. The count was still 53 at about 19:04.

| Count | Source | Finding | Action |
|-------|--------|---------|--------|
| 27 | `ObservationThreadLocalAccessor`, observation details | All `http.server.requests` GET, status 200, no error; logged 18:54:01 to 18:54:29, during the verification reads | None for the migration. Same logger dominated the old pod's log. Cause not confirmed |
| 21 | `ObservationThreadLocalAccessor`, "no current scope in thread local" | Same period | As above. Optional follow-up in the application dependencies, which are outside this repository |
| 3 | `RoundRobinLoadBalancer`, no instance for `genai-service` | One per verification round requesting `/api/genai/chatclient` | Expected until genai is deployed |
| 2 | Zipkin span reporter, `ConnectException` | 2 spans dropped at startup. No Zipkin server is deployed. The reporter logs later failures at a lower level, so tracing is likely still failing quietly | Expected. Deploy a collector or disable export when tracing is decided |

## API Gateway revision 2 upgrade (2026-11-27)

Times are UTC. The first upgrade of a dev release since adoption. It deployed the `podAnnotations` feature from commit `a975214` (`feat(helm): support optional pod annotations`), which adds `prometheus.io/scrape: "true"` to api-gateway. Every scripted check passed; the script exited 0.

| Revision | Updated | Status | Chart | Description |
|----------|---------|--------|-------|-------------|
| 1 | 18:52:20 | `superseded` | `petclinic-service-0.1.0` | Install complete |
| 2 | 20:05:20 | `deployed` | `petclinic-service-0.1.0` | add prometheus.io/scrape pod annotation (commit a975214) |

The chart version did not change, so the history does not tell the two charts apart by version. The revision 2 description records the commit.

| Check | Result |
|-------|--------|
| Preflight | Chart, values and scripts equal to `a975214`; validation 161 of 161; values equal to revision 1 plus `podAnnotations`; the annotation was the only rendered change; Helm server dry run passed; server-side diff added only the annotation, leaving aside the generation number and the retained render label |
| Capacity gate | Only `ip-10-0-2-107` left eligible. Remaining after the replacement (estimate 377Mi): 618Mi before cordon, 616Mi after; gate 450Mi; 9 of 11 pods with the replacement |
| Cordon | Approved for `ip-10-0-2-114` and `ip-10-0-1-167`, both initially schedulable; cordons verified 20:03:22 and 20:04:37. No drain |
| Nodes restored | Both **verified schedulable** 20:06:19 and 20:06:26; all three nodes again by 20:08:20 |
| Helm | 20:05:16 to 20:05:23, returned 0. Committed values files plus `image.registry`. No `--force`, `--atomic` or `--reuse-values` |
| Rollout | **Successful.** Pod `api-gateway-7fcdbc88b7-d7l9t` on `ip-10-0-2-107`, created 20:05:22, Ready 20:06:04, 0 restarts, both init containers exited 0. Three startup probe "connection refused" warnings |
| Annotation | `prometheus.io/scrape: "true"` **verified** on the Deployment pod template (`spec.template.metadata.annotations`) and on the running pod |
| ALB target | `10.0.2.171:8080` **healthy** and the single ready Service endpoint, first observed 20:06:33. Old IP `10.0.2.27` was `draining` |
| Public reads | **Unchanged** for three consecutive rounds (20:06:36 to 20:07:01) against a baseline taken earlier in the same run: homepage, owners, owner 6, pet types, vets, visits, owner aggregate and `/actuator/health` 200; GenAI 503 as before |
| Unchanged | `checksum/config`; object UIDs, ClusterIP, selectors; image, resources (128m/256Mi requests, 500m/512Mi limits), probes, waits, security context, pod labels, strategy; Service, ServiceAccount and ConfigMaps |
| Routing unchanged | Ingress and TargetGroupBinding; load balancer, listeners, rules, TLS policy, certificate (`ISSUED`), target group settings and attributes |
| Customers | **No scrape annotation** on its Deployment pod template, running pod or release manifest |
| Other workloads | **The other six releases unchanged** at revision 1; their pods unchanged and Ready |
| Eureka | Five clients `UP`; the Gateway entry is the new pod; the other four unchanged |
| Revision 1 | Saved values, manifest and hooks unchanged after the upgrade |
| Logs | 163 lines, no `ERROR`; 53 `WARN`, not reviewed for this revision |
| Retained | `petclinic.io/rendered` label on the ServiceAccount, Service, Deployment and old ConfigMap |

**Public outage: upper bound of 52 to 54 seconds per route.** This is not a measured duration. Samples were sequential, from one workstation, with the ALB's HTTP redirect as control.

| Route | Last success before | Next success after | Enclosing window (upper bound) |
|-------|---------------------|--------------------|--------------------------------|
| `/` | 20:05:14.5 | 20:06:06.9 | 52s |
| `/api/customer/owners` | 20:05:15.3 | 20:06:08.8 | 53s |
| `/api/vet/vets` | 20:05:15.4 | 20:06:09.5 | 54s |
| `/api/visit/pets/visits?petId=7,8` | 20:05:15.9 | 20:06:10.1 | 54s |

- **What the bound assumes:** one continuous outage per route inside its window. The time without service may have been shorter.
- **HTTP failures observed:** 31 responses of 503 with `Server: awselb/2.0`, from 20:05:28.9 to 20:06:05.1, across all four routes.
- **Inconclusive:** one request to `/` got no response (20:05:28.5).
- **Largest sampling gaps:** about 14s per route between the last success and the first failed sample, spanning the Helm command, then about 12s more (between about 20:05:29 and 20:05:41).
- The control had no failures.

**Still open:**

- **Prometheus is not deployed**, so nothing scrapes the annotation. No port or path annotations are set.
- **Gateway rollback is not tested.** `helm rollback api-gateway 1` would create revision 3 and restart the pod, with another public outage. It needs approval and a fresh capacity check.
- genai-service is not deployed.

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
| Prometheus scraping of api-gateway | `podAnnotations` is implemented and **deployed to dev** in api-gateway revision 2 (commit `a975214`, [result](#api-gateway-revision-2-upgrade-2026-11-27)). The annotation is in `helm-values/api-gateway.yaml`, so prod renders it too; prod is not deployed. **Prometheus is not deployed**, so nothing scrapes yet. Gateway rollback is not tested |
| genai-service | Enter the OpenAI key (`docs/secret-rotation.md`), apply the optional ExternalSecret, confirm it is Ready, check capacity, then render and install. Eight-release verification stays pending until then |
| Prod | Needs released images, a registry and database host, prod ExternalSecrets, Metrics Server and capacity |

## ArgoCD integration

ArgoCD is not installed (E-17). Expected shape per Application: chart path `helm/petclinic-service`, release name equal to the service, value files `helm-values/{service}.yaml` then `helm-values/{env}.yaml`.

Open decisions for E-17 and E-10:

- `image.registry` and `database.host` must come from Application parameters or from Git. Committing the registry puts the account ID in the repository.
- Settled: CI updates `perService.{service}.image.tag` in `dev.yaml` and removes that service's digest, not the service file ([CI guide](ci-guide.md)). It is written but not activated.
- ArgoCD renders the chart and applies it itself, without Helm release history. After the handover, roll back through Git or ArgoCD, not `helm rollback`.
