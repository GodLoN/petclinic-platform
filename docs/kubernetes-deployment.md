# Kubernetes deployment (Kustomize, Section 9)

**Last Updated:** 2026-11-27

> ## WARNING: all seven deployed dev services are now Helm-managed
>
> **Do not run a bulk `kubectl apply -k k8s/.rendered/dev` or `kubectl delete -k k8s/.rendered/dev`.** The old rendered directory still contains all seven: an apply would overwrite the Helm releases' objects, and a delete would remove them.
>
> - **admin-server, vets-service, visits-service, customers-service, discovery-server, config-server, api-gateway:** managed by Helm (migrated 2026-11-26 and 2026-11-27). Do not apply or delete them with Kustomize, even with a selector. Follow the [Helm guide](helm-guide.md).
> - **Still `kubectl`-managed:** shared resources only (namespace, RDS CA ConfigMap, secrets resources, Ingress). See [ownership](helm-guide.md#structure-and-ownership).
>
> The bulk commands below are kept as the record of the original deployment. Do not run them against the current dev environment.

**Purpose:** Layout, decisions and commands for the Kustomize manifests of the eight services (PETPLAT-38 to 47). Seven services run in dev. genai-service is excluded until its OpenAI secret exists.

## Table of Contents

1. [Status](#status)
2. [Layout](#layout)
3. [Service settings](#service-settings)
4. [Departures from the spec, backlog and assignment](#departures-from-the-spec-backlog-and-assignment)
5. [Config Server health checks](#config-server-health-checks)
6. [Database safety and TLS](#database-safety-and-tls)
7. [GenAI service](#genai-service)
8. [Capacity and rollout strategy](#capacity-and-rollout-strategy)
9. [The kubectl apply -k workflow](#the-kubectl-apply--k-workflow)
10. [Procedure: deploy only Config Server](#procedure-deploy-only-config-server)
11. [Procedure: deploy the rest of dev](#procedure-deploy-the-rest-of-dev)
12. [Prod (render only)](#prod-render-only)
13. [Unresolved runtime checks](#unresolved-runtime-checks)

## Status

| Item | Status |
|------|--------|
| Base, overlays, render script | Written. Rendered, client dry run (dev, prod) and server dry run (dev) passed |
| Deployment to dev | Seven services deployed and 1/1 Ready, 0 restarts (2026-11-26). Live objects matched the rendered directory (`kubectl diff`) before the Helm migration began |
| Helm migration | All seven deployed services are Helm releases ([Helm guide](helm-guide.md#status)). Latest result: [API Gateway revision 2, 2026-11-27](helm-guide.md#api-gateway-revision-2-upgrade-2026-11-27) |
| genai-service | **Incomplete**: not deployed; needs an OpenAI key |
| Eight-service readiness (PETPLAT-48) | **Incomplete**: seven of eight deployed. Write tests not run |
| Prod deployment | **Incomplete**: render only; nothing deployed |
| Public DNS, certificate, ingress | Verified: DNS resolves, certificate `ISSUED`, HTTP 301 to HTTPS, HTTPS 200, TLS 1.2/1.3 only ([DNS and ingress](../terraform/modules/dns/README.md)) |

## Layout

| Path | Content |
|------|---------|
| `k8s/base/<service>/` | `deployment.yaml`, `service.yaml`, `serviceaccount.yaml`, `configMapGenerator` in `kustomization.yaml` |
| `k8s/base/rds-ca/` | Public RDS root CA bundle for eu-central-1 |
| `k8s/base/kustomization.yaml` | Seven services. Excludes `genai-service/`, `namespaces/`, `external-secrets/`, `ingress/` |
| `k8s/components/dev-settings/` | Dev images (digests), 1 replica, rollout strategy. No resource patches |
| `k8s/overlays/dev/` | Seven services in `petclinic-dev` |
| `k8s/overlays/dev-genai/` | All eight in `petclinic-dev` |
| `k8s/overlays/prod/` | All eight, replicas, HPA, PDB. Placeholders kept |
| `scripts/render-k8s.sh` | Substitutes ECR registry and RDS host into a temporary copy, validates, writes the deployable directory `k8s/.rendered/<overlay>/` (gitignored) |

ECR account ID and RDS endpoint are never committed. The render script refuses output that has a placeholder, an image without a digest, a foreign namespace, or a digest that no longer matches the `v1.0.0` tag.

## Service settings

| Service | Port | `SPRING_PROFILES_ACTIVE` | Init containers | CPU request / limit |
|---------|------|--------------------------|-----------------|---------------------|
| config-server | 8888 | `docker` | none | 100m / 500m |
| discovery-server | 8761 | `docker` | config | 100m / 500m |
| api-gateway | 8080 | `docker` | config, discovery | 128m / 500m |
| customers-service | 8081 | `docker,mysql` | config, discovery, truststore | 100m / 500m |
| visits-service | 8082 | `docker,mysql` | config, discovery, truststore | 100m / 500m |
| vets-service | 8083 | `docker,mysql,production` | config, discovery, truststore | 100m / 500m |
| genai-service | 8084 | `docker,production` | config, discovery | 100m / 500m |
| admin-server | 9090 | `docker` | config, discovery | 100m / 500m |

Application containers: memory 128Mi request, 512Mi limit, except api-gateway (256Mi request). Init containers: 50m / 500m CPU, 128Mi / 512Mi memory.

**API Gateway resources** follow the later assignment values (requests 128m/256Mi, limits 500m/512Mi), set in `k8s/base/api-gateway/deployment.yaml` for Kustomize and in `helm-values/api-gateway.yaml` for the Helm release that now runs in dev. No overlay or component sets resources. Verified in the rendered output and on the live Deployment (2026-11-26). This replaces the earlier baseline of 200m/128Mi and 1000m/512Mi.

## Departures from the spec, backlog and assignment

| Source says | Implemented | Reason |
|-------------|-------------|--------|
| Assignment: every service, Config Server included, has dependency-wait init containers | Config Server has none | It is the first service and has nothing to wait for |
| Spec: all except Config Server wait for Discovery | Discovery waits for Config only | Otherwise it would wait for itself |
| Spec: waits and Config Server probes use `/actuator/health` | Waits use `/application/default` (config) and `/actuator/health/readiness` (discovery) | Config Server image has no Actuator |
| `CONFIG_SERVER_URL` and `DISCOVERY_SERVER_URL` | `CONFIG_SERVER_URL` only | Nothing reads `DISCOVERY_SERVER_URL`. The config repository sets Eureka to `discovery-server:8761` under the `docker` profile |
| Profiles `docker` / `docker,mysql` | `production` added for vets and genai | The environment variable replaces `spring.profiles.active` from `application.yml`; vets caching needs `production` |
| Config Server `GIT_REPO` URL | `SPRING_CLOUD_CONFIG_SERVER_GIT_URI` plus a pinned commit | `GIT_REPO` is a filesystem path for the `native` profile |
| `configmap.yaml` per service | `configMapGenerator` per service | Content hash restarts pods when a value changes |
| `k8s/base/namespaces.yaml` | One file per environment in `k8s/base/namespaces/` | Only the selected environment is applied |
| `managed-by: Helm`, components `server/service/gateway/admin` | `kubectl`, `infrastructure/frontend/backend` | `.claude/rules/kubernetes.md` |
| Commit SHA image tags | Existing `v1.0.0` images pinned by digest | Assignment; ECR tags are mutable |
| All actuator endpoints exposed (config repository) | `health,info,metrics,prometheus` on the seven Actuator services | Gateway routes would forward actuator paths publicly. Spring Boot Admin shows fewer features |
| Prod discovery-server 2 replicas, with PDB | 1 replica, no PDB | The repository runs Eureka standalone: two replicas are two separate registries, not a highly available one |
| Admin Server and Eureka show all services | Config Server and Discovery Server do not register | Their configuration does not register them |

## Config Server health checks

Evidence: the pushed `v1.0.0` arm64 image layers contain `spring-cloud-config-server-5.0.0.jar` and no Actuator or health jar. Behaviour was read from the `v5.0.0` source and checked by running the jar on a workstation (below), then confirmed in dev.

| Probe | Check | Meaning |
|-------|-------|---------|
| startup, liveness | TCP 8888 | The process accepts connections. Does not test Git |
| readiness, init-container wait | `GET /application/default` | Handled by `EnvironmentController`. 200 means the server resolved the pinned commit from its clone. A Git/label error maps to 404 or 500 |

Limits of the readiness check: `acceptEmpty` defaults to true, so 200 does not prove that property files were returned. With `refreshRate=-1` it does not test current GitHub reachability. `/actuator/health` would be treated as application `actuator`, profile `health`, and is not used.

In current dev, config-server is a Helm release. To move to a newer config commit, change `SPRING_CLOUD_CONFIG_SERVER_GIT_DEFAULTLABEL` in `helm-values/config-server.yaml` and upgrade the release with approval; the pod's `checksum/config` annotation restarts it ([Helm guide](helm-guide.md#common-changes)). For a fresh Kustomize environment, the value is in `k8s/base/config-server/kustomization.yaml`.

### Cluster check (2026-11-26)

The live Deployment has the probes above. Requests went through a port-forward.

| Observation | Result |
|-------------|--------|
| Pod | Ready, 0 restarts after about 21 hours. No Warning events retained, no `ERROR` log lines in the last 24 hours |
| `/application/default` and `/{service}/{profiles}` for api-gateway, discovery-server, admin-server, customers, visits and vets | 200, `version` = `323993ce2519c6d02df63e08bf4458d123d3b611`, property sources returned, about 0.4s including the port-forward |
| `/actuator/health/readiness` | 404, as expected without Actuator |
| Container memory (cgroup, one reading) | 241Mi total, 228Mi anonymous: above the 128Mi request, below the 512Mi limit |

Startup timings in the cluster were not measured.

### Local check (2026-11-25)

The jar run locally has the same `BOOT-INF/lib` and `BOOT-INF/classes` files as the image (67 identical). It ran on x86_64, JDK 17.0.21.1, bound to localhost, with the rendered Git settings, `-XX:MaxRAM=512m` and `-XX:ActiveProcessorCount=1`. CPU was not throttled.

| Observation | Result |
|-------------|--------|
| Startup including clone | port open after 16s (application start 12.5s) |
| Requests without a label (what clients send) | 200, `version` = `323993ce2519c6d02df63e08bf4458d123d3b611` |
| First `/application/default`, then repeats | about 0.9s, then under 0.1s |
| `/actuator/health` | 200, a config document for application `actuator` |
| `/actuator/health/readiness`, unknown label | 404 |
| Unknown application | 200 with the shared `application.yml` |
| Unknown default label, or unreachable repository | process exits with code 1 before the port opens |
| Resident memory after those requests | about 193Mi |

The services set no `spring.cloud.config.label`, so the client requests `/{application}/{profiles}` and the server applies its default label.

### Remaining risks

| Risk | Effect | Check |
|------|--------|-------|
| GitHub or DNS unavailable at start (clone on start; the clone is not persisted) | Exit, then CrashLoopBackOff. Every restart needs GitHub | `logs --previous` |
| 500m CPU limit | Slower start than measured. The startup probe allows about 5 minutes | pod events |
| Default heap 128Mi (25% of 512Mi), SerialGC, no JVM flags set | Enough for the local requests; load from seven clients is untested | memory and restarts |
| Request limit 128Mi below measured use (241Mi in the cluster) | The scheduler underestimates; the pod is an eviction candidate under node pressure | node `MemoryPressure` |
| Readiness requests are serialised in the server | Slow answers while many clients start; timeout is 10s. TCP liveness is unaffected | readiness events |

Writable paths: the JGit clone goes to `java.io.tmpdir` (`/tmp`, mode 1777 in the image) and the user home of UID 1000 is `/home/ubuntu`, owned by UID 1000. The root filesystem is writable, with no ephemeral-storage limit.

## Database safety and TLS

- Credentials: `secretKeyRef` to `petclinic-db-credentials`.
- `SPRING_SQL_INIT_MODE=never` overrides the `mysql` profile's `ALWAYS`. `SPRING_JPA_HIBERNATE_DDLAUTO=none`.
- JDBC: `sslMode=VERIFY_IDENTITY`, `fallbackToSystemTrustStore=false`. Init container `build-rds-truststore` imports the three regional root CAs into a PKCS12 file on an `emptyDir`. `keytool`, `awk` and `sh` are present in the image.
- The truststore password `changeit` protects public certificates only.
- CA bundle source: `https://truststore.pki.rds.amazonaws.com/eu-central-1/eu-central-1-bundle.pem`, SHA-256 `56a0cae044b6cc433971d964347401692a92ea0294e392753a3ebdaee54d8b84`. The dev instance uses `rds-ca-rsa2048-g1`.
- Do not run write requests against the application: existing schema and seed data are preserved. PETPLAT-48's write test stays pending until approved.

## GenAI service

**Incomplete: not deployed.**

`OPENAI_API_KEY` is a required `secretKeyRef`. It is excluded from `overlays/dev`, and `render-k8s.sh --with-genai` refuses until ExternalSecret `openai-api-key` is Ready. Without the requirement the app would start with its built-in `demo` value and fail on AI calls. To enable it: enter the key (`docs/secret-rotation.md`), run `./scripts/apply-secrets-config.sh --env dev --with-openai --execute`, then render with `--with-genai`.

## Capacity and rollout strategy

Dev has three Ready `t4g.small` nodes (two in eu-central-1b, one in eu-central-1a). The desired size is set by `node_desired_size = 3` in `terraform/environments/dev/main.tf` (minimum 2, maximum 4). Terraform manages it: a manual scale is reverted by the next apply. Prod stays at 2.

Readings on 2026-11-26 with seven services:

| Node | CPU requests | Memory requests |
|------|--------------|-----------------|
| `ip-10-0-1-167` | 615m (31%) | 976Mi (71%) |
| `ip-10-0-2-107` | 793m (41%) | 1116Mi (81%) |
| `ip-10-0-2-114` (added) | 280m (14%) | 232Mi (16%) |

| Service | Memory in use (cgroup total) |
|---------|------------------------------|
| config-server | 241Mi |
| discovery-server | 293Mi |
| api-gateway | 319Mi |
| customers-service | 391Mi |
| visits-service | 374Mi |
| vets-service | 374Mi |
| admin-server | 268Mi |

These are single readings under light load, about 2.2GiB in total. Every service uses more than its memory request, so the scheduler underestimates node memory. Metrics Server is not installed. Existing pods did not move when the third node joined.

**Dev rollout strategy:** `maxSurge: 0`, `maxUnavailable: 1`. No spare pod is needed; each update has a short outage of that service.

The third node adds instance, public IPv4 and disk charges. No cost figure has been verified.

## The kubectl apply -k workflow

**Not valid for the whole directory since services moved to Helm: see the warning at the top.** The original Kustomize deploy path was:

```bash
./scripts/render-k8s.sh --env dev
kubectl apply -k k8s/.rendered/dev
```

`k8s/.rendered/dev/kustomization.yaml` lists only `manifests.yaml`, so `-k` sends exactly the reviewed objects, with the digest-pinned images and the real RDS host. The script fails if the two differ. Where the assignment says `kubectl apply -k k8s/overlays/dev`, use this directory. `dev-genai` (`--with-genai`) is the eight-service variant; it is incomplete and has not been deployed. Re-render after any change under `k8s/`, and do not use `kubectl apply -f` for deployment.

### Limits of the invalid-label guard

The label value `NOT RENDERED.invalid` is a **limited guard, not comprehensive protection**.

| Source | Guarded | Effect of a direct apply |
|--------|---------|--------------------------|
| `k8s/overlays/dev`, `dev-genai`, `prod` | Yes | The invalid label is meant to make the API server reject the apply. A server dry run rejected `dev` and `dev-genai` (2026-11-25). `prod` was not server-tested: only the label's presence on its objects was checked. `kubectl kustomize` still succeeds |
| `k8s/base` and the directories under it | **No** | **Can be applied directly.** The service manifests have no label guard and no namespace, use image names without a registry or tag, and the database services carry a placeholder RDS host |

Applying base manifests in the `petclinic-dev` context could overwrite running objects with unusable images or settings. This is inferred from the manifests and was not tested. Never apply source directories: render first.

## Procedure: deploy only Config Server

**When:** a fresh environment (completed in dev), with approval. **Do not run the apply or rollback commands in current dev:** config-server is Helm-managed.
**Who:** platform engineer with cluster access and Terraform state read access.
**Time:** 10 minutes.

**Steps:**
1. Render, review and dry run:
   ```bash
   kubectl config current-context
   ./scripts/render-k8s.sh --env dev
   (cd k8s/.rendered/dev && sha256sum -c SHA256SUMS)
   kubectl kustomize k8s/.rendered/dev | less
   kubectl apply --dry-run=server -k k8s/.rendered/dev -l app.kubernetes.io/name=config-server
   ```
2. Apply the namespace labels, then four objects (ServiceAccount, ConfigMap, Service, Deployment):
   ```bash
   kubectl apply -f k8s/base/namespaces/petclinic-dev.yaml
   kubectl apply -k k8s/.rendered/dev -l app.kubernetes.io/name=config-server
   ```

**Verify:**

Readiness, restarts and events:
```bash
kubectl -n petclinic-dev rollout status deployment/config-server --timeout=6m
kubectl -n petclinic-dev get pods -l app.kubernetes.io/name=config-server -o wide
kubectl -n petclinic-dev get endpointslices -l kubernetes.io/service-name=config-server
kubectl -n petclinic-dev get events --sort-by=.lastTimestamp | grep config-server
kubectl -n petclinic-dev logs deployment/config-server --tail=60
```

Configuration response. In a second terminal: `kubectl -n petclinic-dev port-forward svc/config-server 8888:8888`
```bash
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' http://localhost:8888/application/default
curl -s http://localhost:8888/application/default | jq -r .version        # 323993ce2519c6d02df63e08bf4458d123d3b611
curl -s http://localhost:8888/customers-service/docker,mysql | jq '{version, sources: (.propertySources|length)}'   # sources greater than 0
```
Do not print `propertySources` values in shared output: the repository contains a sample database password.

Memory (no Metrics Server, so read the kubelet). Repeat after 5 minutes:
```bash
NODE=$(kubectl -n petclinic-dev get pod -l app.kubernetes.io/name=config-server -o jsonpath='{.items[0].spec.nodeName}')
kubectl get --raw "/api/v1/nodes/$NODE/proxy/stats/summary" | jq '{nodeAvailableMi: (.node.memory.availableBytes/1048576|floor), pods: [.pods[] | select(.podRef.namespace=="petclinic-dev") | {pod: .podRef.name, workingSetMi: (.memory.workingSetBytes/1048576|floor)}]}'
kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="MemoryPressure")].status}{"\n"}'
kubectl -n petclinic-dev get pods -l app.kubernetes.io/name=config-server -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}{" restarts, last state: "}{.items[0].status.containerStatuses[0].lastState}{"\n"}'
```
Continue only if the pod is Ready, has 0 restarts, working set stays well below 512Mi and `MemoryPressure` is `False`.

**Rollback (fresh environment only; never for a Helm release):** `kubectl delete -k k8s/.rendered/dev -l app.kubernetes.io/name=config-server`

## Procedure: deploy the rest of dev

**When:** a fresh environment (completed in dev for seven services), after Config Server is verified.
**Who:** as above.
**Time:** 30 to 45 minutes.

**Steps:**
1. Check the secret sync: `kubectl -n petclinic-dev get externalsecret petclinic-db-credentials`
2. Discovery Server (**fresh environment only; in current dev discovery-server is Helm-managed**):
   ```bash
   kubectl apply -k k8s/.rendered/dev -l app.kubernetes.io/name=discovery-server
   kubectl -n petclinic-dev rollout status deployment/discovery-server --timeout=6m
   ```
3. Customers first, to check TLS and memory (**fresh environment only; in current dev customers-service is Helm-managed**):
   ```bash
   kubectl apply -k k8s/.rendered/dev -l 'app.kubernetes.io/name in (rds-ca,customers-service)'
   kubectl -n petclinic-dev rollout status deployment/customers-service --timeout=8m
   kubectl -n petclinic-dev logs deployment/customers-service -c build-rds-truststore
   kubectl -n petclinic-dev get pods
   kubectl get nodes -o custom-columns='NODE:.metadata.name,MEMPRESSURE:.status.conditions[?(@.type=="MemoryPressure")].status'
   ```
4. The remaining services of the seven (this is the whole reviewed directory; **do not run it while any service is Helm-managed**):
   ```bash
   kubectl apply -k k8s/.rendered/dev
   kubectl -n petclinic-dev get deployments,pods
   ```

**Verify** (read-only; run `kubectl -n petclinic-dev port-forward svc/api-gateway 8080:8080` in a second terminal):

```bash
curl -s http://localhost:8080/api/customer/owners | jq length                      # expect 10
curl -s http://localhost:8080/api/customer/petTypes | jq length                   # expect 6
curl -s http://localhost:8080/api/vet/vets | jq length                            # expect 6
curl -s 'http://localhost:8080/api/visit/pets/visits?petId=7,8' | jq '.items | length'   # expect 4
```

Discovery: port-forward `svc/discovery-server 8761:8761`, then `curl -s -H 'Accept: application/json' http://localhost:8761/eureka/apps | jq -r '.applications.application[].name'`. Admin: port-forward `svc/admin-server 9090:9090` and open `http://localhost:9090`.

**Rollback:**
- A failed update (`kubectl`-managed services only; **none in current dev**): `kubectl -n petclinic-dev rollout undo deployment/{service}`. For Helm releases see [rollback](helm-guide.md#configuration-changes-and-rollback).
- Remove the application (leaves namespace, secrets and database): `kubectl delete -k k8s/.rendered/dev`. **Do not run it while any service is Helm-managed.**

## Prod (render only)

**Prod deployment is incomplete.**

```bash
kubectl kustomize k8s/overlays/prod
```

Image tags, registry and RDS host stay as `.invalid` placeholders, so the output cannot run. Do not apply it. Before prod can deploy it needs: released images, prod ExternalSecret manifests, Metrics Server for HPA (PETPLAT-72), and capacity (at least 14 pods; two t4g.small nodes are not enough).

## Unresolved runtime checks

Verified in dev (2026-11-26):

- Config Server serves the pinned commit ([cluster check](#cluster-check-2026-11-26)).
- Seven pods Ready with 0 restarts. API-GATEWAY, CUSTOMERS-SERVICE, VISITS-SERVICE, VETS-SERVICE and ADMIN-SERVER are `UP` in Eureka.
- Read requests through the public gateway returned 10 owners, 6 pet types, 6 vets and 4 visits for pets 7 and 8. The live datasource URL uses `sslMode=VERIFY_IDENTITY` with no system-trust fallback, so these reads also show Connector/J working against RDS over verified TLS.
- `petclinic-db-credentials` is `SecretSynced` and consumed by the database services.
- HTTPS listener uses `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`. TLS 1.2 and 1.3 connect; TLS 1.0 and 1.1 are rejected by the server with a `protocol_version` alert. HTTP returns 301, HTTPS and the API reads above return 200. Post-quantum key exchange was not tested ([protocol tests](../terraform/modules/dns/README.md#protocol-tests)).

Still open:

- genai-service: no OpenAI key, not deployed. `/api/genai/*` returns 503.
- PETPLAT-48 write tests; row counts after any write.
- Load balancer egress: the controller's backend security group allows all outbound traffic ([security groups](../terraform/modules/dns/README.md#load-balancer-security-groups)).
- Public demo routes: no authentication, and `/actuator`, `/actuator/metrics`, `/actuator/prometheus` and the per-service `/api/{service}/actuator` paths answer 200 from the internet. `env` returns 404. The routes also front the services' write endpoints (not exercised).
- Admin Server UI with the reduced actuator exposure.
- Startup timing, memory under load and over time; no load test.
- Trace export errors are expected: no Zipkin server is deployed.
- Prod deployment is incomplete: render only.
