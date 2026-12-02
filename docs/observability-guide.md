# Observability Guide

**Last Updated:** 2026-12-02
**Purpose:** What the in-cluster observability stack (PETPLAT-55 to 60, 103) contains, what it needs before activation, and how to deploy and verify it. Prepared, **not deployed**.

## Contents

1. [What is in the repo](#1-what-is-in-the-repo)
2. [Validation results](#2-validation-results)
3. [Capacity and storage](#3-capacity-and-storage)
4. [Private inputs](#4-private-inputs)
5. [Deployment sequence](#5-deployment-sequence)
6. [Verification](#6-verification)
7. [Decisions and known limits](#7-decisions-and-known-limits)

## 1. What is in the repo

Entry points: `k8s/base/observability/overlays/{dev,prod}`. The shared stack is `k8s/base/observability/base` and is not applied directly. Nothing here is referenced from `k8s/base/kustomization.yaml` (the application stack).

| Component | Namespace | Kind | Image (all publish linux/arm64) |
|-----------|-----------|------|------|
| Prometheus | monitoring | StatefulSet, 10Gi PVC (dev) | `prom/prometheus:v3.16.0` |
| Alertmanager | monitoring | Deployment, emptyDir | `prom/alertmanager:v0.35.1` |
| Grafana | monitoring | Deployment, 5Gi PVC | `grafana/grafana:13.3.2` |
| Loki | monitoring | StatefulSet, 10Gi PVC (dev) | `grafana/loki:3.7.11` |
| Fluent Bit | monitoring | DaemonSet (all nodes) | `fluent/fluent-bit:5.2.1` |
| kube-state-metrics | monitoring | Deployment (pods only) | `registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.20.0` |
| Zipkin | tracing | Deployment, in-memory | `openzipkin/zipkin-slim:3.6.1` |

Versions are the latest upstream releases on 2026-12-02. Docker Hub manifests list arm64 for every image except kube-state-metrics, whose arm64 manifest was confirmed with `docker manifest inspect`.

Also changed for the applications (local, **uncommitted**; Argo CD reads `main`, so nothing is reconciled until you push):

- `helm-values/{api-gateway,customers-service,visits-service,vets-service,genai-service}.yaml`: three `config` keys (tracing endpoint, sampling, HTTP histogram).
- `helm/petclinic-service/values.yaml`: `tracing.samplingProbability: 0.1` (chart default, prod).
- `helm-values/dev.yaml`: `tracing.samplingProbability: 1.0` (demo sampling, dev only).
- `scripts/helm-validate/validate.py`: new explained difference D7 and the allowed `tracing` key, so the existing validator keeps passing.

### Metrics targets (inspected on the running 347f2d7 pods)

| Service | `/actuator/prometheus` | Scraped |
|---------|-----------------------|---------|
| api-gateway, customers, visits, vets | 200, Prometheus text | yes, every 15s |
| config-server | 200 but **Config Server JSON** (it treats the path as an app name) | no |
| discovery-server, admin-server | 404 (no `micrometer-registry-prometheus`) | no |
| genai-service | workload absent | prepared in `overlays/*/genai-target.example.yml`, not loaded |

Targets live in `overlays/{dev,prod}/targets.yml` (file service discovery), so `ServiceDown` (`up == 0`) never covers genai or unsupported services. To activate genai, append the example file to `targets.yml` and re-apply.

HTTP histograms were **off** (0 `_bucket` series). `MANAGEMENT_METRICS_DISTRIBUTION_PERCENTILESHISTOGRAM_HTTP_SERVER_REQUESTS=true` turns them on; p95/p99 panels and `HighLatency` need it.

### Alerts: one implementation

Standalone Prometheus loads rule files from ConfigMap `prometheus-rules` (`rule_files`). No operator and no `PrometheusRule` CRD. Loki evaluates its own LogQL rules (`loki-rules`, tenant `fake`). Both send to `alertmanager.monitoring.svc:9093`.

| Alert | Source | Notes |
|-------|--------|-------|
| ServiceDown, HighErrorRate, HighLatency, PodRestartLoop, HighMemoryUsage | Prometheus | Spec expressions fixed: error rate is aggregated by service and ignores `/actuator/*`; memory ratio ignores containers with no limit (`> 0`) |
| LogErrorSpike, JVMOutOfMemory | Loki | |

Missing sources found and added: **kube-state-metrics** (restart counter) and the **kubelet cAdvisor** scrape (memory and limit). Neither existed. Metrics API is also absent (`kubectl top` fails); it is not needed.

### Tracing

Spring Boot 4.0.10 (`spring-boot-zipkin`) reads `management.tracing.export.zipkin.endpoint`; `management.zipkin.tracing.*` is an error-level deprecation. The config repository's `docker` profile sets that property to `http://tracing-server:9411/api/v2/spans`, a host that does not exist here. Running pods log `ConnectException` from `ZipkinHttpClientSender`. The Helm config sets the env var `MANAGEMENT_TRACING_EXPORT_ZIPKIN_ENDPOINT=http://zipkin.tracing:9411/api/v2/spans`, which overrides the config server. Sampling: the config repository sets 1.0 everywhere; the env var makes dev 1.0 and prod 0.1.

## 2. Validation results

Run once, 2026-12-02, nothing applied to the cluster.

| Check | Result |
|-------|--------|
| `kubectl kustomize` overlays/dev and overlays/prod | both build, 40 objects each; dev 7d/10Gi/10Gi, prod 15d/50Gi/30d(720h)/50Gi |
| `kubectl apply --dry-run=client` on the dev render | all objects accepted |
| `promtool check config` (Prometheus 3.16.0) and `check rules` | valid, 5 rules |
| `amtool check-config` (0.35.1) | valid |
| `loki -verify-config` (3.7.11) | valid. Found and fixed a wrong flag (`-store.retention`, not `-limits.retention-period`) |
| Loki started once locally in Docker | ready; ruler loaded both rules, query text parses |
| `fluent-bit --dry-run` (5.2.1) | configuration test successful. Record-accessor labels are only proven at runtime (check 6.4) |
| Dashboard JSON | 3 dashboards, every panel and target has `datasource` (uid `prometheus` or `loki`) and `refId` |
| `scripts/validate-helm.sh --skip-client-dry-run` | 145 passed, 0 failed, 16 skipped |

Not run: Checkov (not installed here), Zipkin and Grafana start-up, and anything needing the cluster to create resources.

## 3. Capacity and storage

### Snapshot (2026-12-02 12:32 UTC, 4 x t4g.small, `kubectl get pods -A`)

| Node | CPU requests | Memory requests | Pods (max 11) |
|------|--------------|-----------------|---------------|
| ip-10-0-1-167 (1a) | 615m | 976Mi | 9 |
| ip-10-0-1-233 (1a) | 530m | 872Mi | 8 |
| ip-10-0-2-107 (1b) | 465m | 604Mi | 7 |
| ip-10-0-2-114 (1b) | 508m | 616Mi | 7 |
| **Total / allocatable** | 2118m / 7720m | 3068Mi / 5459Mi (56%) | 31 / 44 |

Added by this stack: Prometheus 256Mi, Loki 256Mi, Zipkin 192Mi, Grafana 128Mi, kube-state-metrics 48Mi, Alertmanager 32Mi (all single pods) and Fluent Bit 32Mi / 20m on **every** node.

**Correction (2026-12-02):** the first estimate forgot that the added node brings its own system DaemonSets. Per node, `aws-node` (50m), `kube-proxy` (100m), `ebs-csi-node` (30m / 104Mi) and Fluent Bit (20m / 32Mi) are 200m, 136Mi and 4 pods before any application runs. Corrected for 5 nodes:

| | 4 nodes | 5 nodes |
|--|---------|---------|
| Memory requests | 4108Mi / 5459Mi (75%) | 4244Mi / 6824Mi (62%) |
| Pod slots | 41 / 44 (93%) | 45 / 55 (82%) |
| CPU requests | 2528m / 7720m (33%) | 2728m / 9650m (28%) |

Per node, after the DaemonSets and a scheduler-like placement of the six single pods (the real scheduler may differ; any placement stays within the free figures below):

| Node | Free mem after DaemonSets | Free pod slots | Singles placed (simulation) | Final memory / pods |
|------|---------------------------|----------------|-----------------------------|---------------------|
| ip-10-0-1-233 (1a) | 460Mi | 2 | none | 904Mi (66%) / 9 |
| ip-10-0-1-167 (1a) | 356Mi | 1 | none | 1008Mi (73%) / 10 |
| ip-10-0-2-107 (1b) | 728Mi | 3 | zipkin | 828Mi (60%) / 9 |
| ip-10-0-2-114 (1b) | 716Mi | 3 | grafana | 776Mi (56%) / 9 |
| new node | 1228Mi | 7 | prometheus, loki, kube-state-metrics, alertmanager | 728Mi (53%) / 8 |

Node ip-10-0-1-167 is the tightest (1 free slot); nothing new is forced onto it. The largest single pod (Prometheus, 256Mi) fits on every node: each has at least 356Mi free. Four nodes still fit on paper but leave 3 spare slots in total and one node with none, so **5 nodes (+1), not 8** remains the recommendation. No request was reduced. The new node's AZ is chosen by the node group; if Prometheus and Loki land there, both volumes are pinned to that AZ.

### Terraform plan (saved, not applied)

`terraform/environments/dev/nodes-five-dev.tfplan` (git-ignored by `*.tfplan`), made 2026-12-02 from the local, uncommitted edit of `terraform/environments/dev/main.tf`:

```diff
-  node_max_size       = 4
-  node_desired_size   = 4
+  node_max_size       = 5
+  node_desired_size   = 5
```

```text
# module.eks.aws_eks_node_group.this will be updated in-place
  ~ scaling_config { ~ desired_size = 4 -> 5   ~ max_size = 4 -> 5 }
Plan: 0 to add, 1 to change, 0 to destroy.
```

No drift was reported, and nothing else changes (`min_size` stays 2). Apply only with `terraform apply nodes-five-dev.tfplan` after approval; a plan goes stale if state changes first, so re-plan if apply refuses. On this machine Terraform needs the provider-reattach workaround when the load is high.

Estimated cost (no pricing tool this session; check the AWS Pricing page): one t4g.small on-demand about 13 USD per month plus its 20Gi root volume about 2 USD. Karpenter is not assumed; no node is drained or deleted.

### Storage

- StorageClasses today: only `gp2` (`kubernetes.io/aws-ebs`, in-tree). The EBS CSI driver is installed (`ebs-csi-controller`, `ebs-csi-node` on all 4 nodes, add-on v1.68.0) and its IRSA role `petclinic-dev-ebs-csi-role` is attached.
- The stack adds a cluster-scoped `ebs-gp3` class (`ebs.csi.aws.com`, gp3, encrypted, `WaitForFirstConsumer`) instead of relying on the in-tree provisioner on Kubernetes 1.37.
- **Billable:** 3 PVCs create 3 EBS volumes: Prometheus 10Gi, Loki 10Gi, Grafana 5Gi = 25Gi gp3, about 2.5 USD per month (estimate). `reclaimPolicy: Delete`, so deleting a PVC deletes its volume.
- AZ: each volume is created in the AZ of the node its pod lands on and stays there. Both AZs have 2 nodes. If that AZ has no capacity later, the pod stays Pending.
- Unproven until activation: that the CSI role can actually create an encrypted volume. This is checked in 6.1; a stuck PVC shows the error in `kubectl describe pvc`.

## 4. Private inputs

Nothing below is in Git. One script creates both Secrets: it reads values interactively (passwords are not echoed), writes them to a private temporary directory and loads them with `kubectl create secret --from-file`, so they never reach shell history, process arguments or chat. Run it yourself in a terminal; in Claude Code prefix with `!`.

| Secret (namespace monitoring) | Contents | You supply |
|-------------------------------|----------|------------|
| `grafana-admin` | `admin-user`, `admin-password` | admin user (default `admin`) and a password |
| `alertmanager-config` | rendered `alertmanager.yml`, `smtp-password`, optional `slack-webhook-url` | SMTP host:port, SMTP username, sender address, recipient address(es), SMTP password; Slack webhook only if you want Slack |

```bash
./scripts/create-observability-secrets.sh grafana
./scripts/create-observability-secrets.sh alertmanager
```

For Gmail or similar, use an app password (not the account password), host `smtp.gmail.com:587`; Alertmanager requires STARTTLS. For Amazon SES SMTP use the SMTP credentials from the SES console and the regional endpoint, and a verified sender. The script prompts; answer "n" to the Slack question to use email only.

The email receiver is the required channel; Slack is optional and independent. The Alertmanager config template is `k8s/base/observability/base/alertmanager/alertmanager.yml.tpl`; the rendered config (which contains your sender and recipient) exists only inside the Secret. Alertmanager pods stay in `ContainerCreating` until `alertmanager-config` exists, and Grafana fails with `CreateContainerConfigError` without `grafana-admin`.

To change a value later, rerun the script and restart the pod: `kubectl -n monitoring rollout restart deploy/alertmanager`.

Delivery is **not verified**. See 6.6.

## 5. Deployment sequence

Run only after approval of section 3 and creation of the Secrets.

1. **Node capacity** (if approved): `cd terraform/environments/dev && terraform apply nodes-five-dev.tfplan`; wait for 5 Ready nodes (`kubectl get nodes`).
2. **Secrets**: section 4 (creates the `monitoring` namespace if missing).
3. **Stack**:
   ```bash
   kubectl apply -k k8s/base/observability/overlays/dev
   kubectl -n monitoring rollout status statefulset/prometheus statefulset/loki deploy/grafana deploy/alertmanager daemonset/fluent-bit
   kubectl -n tracing rollout status deploy/zipkin
   ```
   The stack has no CRDs. The namespaces are in the same kustomization; the `monitoring` namespace already exists from step 2.
4. **Application settings**: commit and push the `helm-values/` and chart changes to `main`. Argo CD auto-sync rolls api-gateway, customers, visits and vets (the config checksum changes); dev uses `maxSurge: 0`, so each service has a short outage. Do this after Zipkin is running.

## 6. Verification

Use `kubectl port-forward` in a second terminal for each UI/API; everything binds to localhost.

1. **Pods and volumes**
   ```bash
   kubectl get pods -n monitoring -o wide; kubectl get pods -n tracing
   kubectl get pvc -n monitoring     # 3 PVCs Bound, class ebs-gp3
   ```
   Expect Fluent Bit on every node (5 pods) and no restarts.
2. **Targets** (`kubectl -n monitoring port-forward svc/prometheus 9090:9090`)
   ```bash
   curl -s localhost:9090/api/v1/targets | python3 -c "import json,sys;[print(t['labels']['job'],t['labels'].get('service',''),t['health']) for t in json.load(sys.stdin)['data']['activeTargets']]"
   ```
   Expect `up`: petclinic x4 (api-gateway, customers, visits, vets), prometheus, alertmanager, loki, kube-state-metrics, cadvisor x one per node. If cadvisor is down with a 403/connection error, the kubelet is not reachable from pods on 10250 or lacks `nodes/metrics` authorisation: report it.
3. **Histograms and Grafana** (`port-forward svc/grafana 3000:3000`, log in with your admin Secret): data sources Prometheus and Loki show uid `prometheus` and `loki` (Connections, Data sources, test); open Petclinic Overview, Per-Service and JVM. Drive some requests first (6.5). Check `http_server_requests_seconds_bucket` exists: `curl -s 'localhost:9090/api/v1/query?query=count(http_server_requests_seconds_bucket)'`.
4. **Logs**: Grafana Explore, Loki, `{namespace="petclinic-dev", service="customers-service"}`. Check labels `namespace`, `pod`, `container`, `service` appear. Pods without an `app.kubernetes.io/name` label have no `service` label; that is expected. If no `service` label appears at all, the Fluent Bit record-accessor syntax needs adjusting.
5. **Real traces.** After step 4 of section 5 and the pods are Ready:
   ```bash
   kubectl -n petclinic-dev port-forward svc/api-gateway 8080:8080 &
   for i in $(seq 1 20); do curl -s -o /dev/null localhost:8080/api/customer/owners; done
   kubectl -n tracing port-forward svc/zipkin 9411:9411 &
   curl -s localhost:9411/api/v2/services
   curl -s 'localhost:9411/api/v2/traces?serviceName=api-gateway&limit=5' | python3 -c "import json,sys;[print(t[0]['traceId'],sorted({s.get('localEndpoint',{}).get('serviceName') for s in t})) for t in json.load(sys.stdin)]"
   ```
   Pass only when a trace's span set contains api-gateway **and** customers-service, and the application logs no more `ZipkinHttpClientSender` `ConnectException`. Do not accept a trace that was uploaded by hand.
6. **Rules and Alertmanager**
   ```bash
   curl -s localhost:9090/api/v1/rules | python3 -c "import json,sys;[print(r['name'],r['health'],r['lastEvaluation']) for g in json.load(sys.stdin)['data']['groups'] for r in g['rules']]"
   curl -s localhost:9090/api/v1/alertmanagers
   kubectl -n monitoring port-forward svc/loki 3100:3100 &
   curl -s localhost:3100/prometheus/api/v1/rules
   ```
   Expect 5 Prometheus rules with `health: ok` and a recent `lastEvaluation`, 1 active Alertmanager, 2 Loki rules. `HighLatency` returns no data until histograms exist (normal). For notifications, fire a synthetic alert only when you accept an email (and a Slack message if configured):
   ```bash
   kubectl -n monitoring exec deploy/alertmanager -- amtool alert add TestAlert severity=warning service=manual-test --annotation=summary="manual notification test" --alertmanager.url=http://localhost:9093
   ```
   Delivery counts as verified only when the email arrives in the recipient mailbox (check spam). An SMTP error appears in `kubectl -n monitoring logs deploy/alertmanager`. Until then it is configured, untested.

## 7. Decisions and known limits

- The dashboards are in `k8s/base/observability/base/grafana-dashboards/`, one level below the path written in PETPLAT-57, because Kustomize forbids a base and its overlays sharing a directory. The per-service dashboard has a `service` variable instead of eight copies.
- Alertmanager keeps silences in an emptyDir; a restart loses them. Maintenance windows: UI silences or `amtool silence add`.
- Zipkin stores in memory (cap 100000 spans): traces vanish on restart. Prod would need a persistent backend.
- Prometheus scrapes kubelets with `insecure_skip_verify` over the VPC. The alternative is `nodes/proxy` RBAC, which is broader.
- `HighMemoryUsage` uses the spec's 80% threshold. JVM containers with a 512Mi limit may sit near it; tune after seeing real values.
- `JVMOutOfMemory` only sees an `OutOfMemoryError` the JVM manages to log. A kernel OOM kill appears as a restart (`PodRestartLoop`).
- Fluent Bit offsets live in an emptyDir: a new Fluent Bit pod re-reads from the tail of current files, so a brief gap is possible. Buffering is capped at 5MB in memory, retries at 5, and kubelet owns file rotation.
- Fluent Bit ships all namespaces, including kube-system. Logs from the `monitoring` stack are small; nothing is excluded except Fluent Bit itself.
- Prod overlay builds but is untested; prod namespace, ArgoCD manual sync and its targets still need the prod cluster.

## 8. Activation record (2026-12-02)

- Stack applied from `overlays/dev`; 3 PVCs Bound on `ebs-gp3` (CSI provisioning and encryption worked); all pods Ready on 5 nodes.
- Prometheus: 14 targets up (4 petclinic services, 5 cAdvisor, kube-state-metrics, prometheus, alertmanager, loki); 5 rules `health: ok`; Alertmanager connected. Loki: 2 rules `ok`; logs carry `namespace`, `pod`, `container`, `service`.
- Grafana: data sources `prometheus` and `loki` provisioned with those UIDs; dashboard provisioning ran without errors (UI check is yours: needs your login).
- Histograms: about 414 bucket series per service, p95 computed. Traces: 60 of 60 `/api/` traces in Zipkin span api-gateway and a domain service, with database spans, and `ConnectException` no longer appears.
- **Incident during activation:** the first push used `MANAGEMENT_METRICS_DISTRIBUTION_PERCENTILES_HISTOGRAM_HTTP_SERVER_REQUESTS`. Spring bound it to `percentiles.histogram` (a `double[]`), so api-gateway, customers, visits and vets crash-looped on start for about 20 minutes (dev only). The correct variable for `percentiles-histogram` is `..._PERCENTILESHISTOGRAM_HTTP_SERVER_REQUESTS` (fixed in c1689af). The new alerts fired for real (ServiceDown, PodRestartLoop) and produced real emails.
- Fluent Bit now drops the `time` key and sends raw lines (`Drop_Single_Key Raw`).
- 100% dev sampling also traces health probes and Prometheus scrapes; filter on `uri` containing `/api/` in Zipkin.
- Grafana dashboards, Loki logs and Zipkin were checked in the browser by the operator (screenshots kept in the submission repository).
- **Email delivery: not verified.** A test alert (`TestAlert`, 14:34 UTC) was sent and Alertmanager reported 0 failed email notifications, but receipt in the recipient mailbox has not been confirmed.
- **Still pending:** genai-service (workload absent, target prepared but not loaded), the prod overlay (builds, never deployed), and Slack (optional, not configured).

