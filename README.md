# Petclinic Platform: AWS EKS Platform Engineering

**Last Updated:** 2026-12-02
**Purpose:** Infrastructure, GitOps and operations code that runs [Spring Petclinic Microservices](https://github.com/spring-petclinic/spring-petclinic-microservices) (8 services) on Amazon EKS. This is a hands-on learning project (DMI Cohort 3 final project), not a production system. The application repository is read-only and is never modified here.

## Contents

1. [Status](#status)
2. [Technology stack](#technology-stack)
3. [Architecture](#architecture)
4. [Setup sequence](#setup-sequence)
5. [Documentation map](#documentation-map)
6. [Repository layout](#repository-layout)
7. [Known limitations](#known-limitations)
8. [Operating costs](#operating-costs)

## Status

| Area | State (as of 2026-12-02) |
|---|---|
| Dev environment | **Seven of eight services deployed** in `petclinic-dev`, served over public HTTPS. **GenAI is pending** (needs a real OpenAI key entered into Secrets Manager) |
| Container images | **Eight `linux/arm64` images** built, tested, Trivy-scanned (CRITICAL gate) and pushed to ECR by GitHub Actions, tag `347f2d7` |
| GitOps | Argo CD runs in dev with auto-sync (prune and self-heal) for the seven services. A Git change reached the cluster in about 4 minutes in the recorded test |
| Observability | Prometheus, Alertmanager, Grafana, Loki, Fluent Bit and Zipkin run in dev. **Email delivery of alerts is unconfirmed**: Alertmanager reported no failed sends, but receipt in a mailbox was not confirmed |
| Scaling | Metrics Server and Karpenter are installed in dev. Karpenter provisioning and consolidation and an HPA were **demonstrated only with isolated test workloads**, then removed. **Application autoscaling is not enabled and Spot is not enabled.** **Five managed `t4g.small` nodes remain the baseline** |
| Security | Baseline audit found 1 High. After the fix the re-audit scores **Critical 0, High 0, Medium 6, Low 16**. The fix is a source-IP restriction on public write methods. It **mitigates anonymous public writes but is not user authentication** |
| Prod | **Prepared and reviewed, not deployed.** No prod cluster, images, CI role or schema exist. Ten deployment blockers are listed in the [production review](docs/production-readiness-review.md) |

## Technology stack

| Layer | Tools |
|---|---|
| Cloud | AWS, `eu-central-1` |
| Infrastructure as code | Terraform (AWS provider ~> 5.0), S3 state with DynamoDB locking, one state key per environment |
| Compute | Amazon EKS 1.37, ARM64 managed nodes (`t4g.small`), Karpenter 1.15.3, Metrics Server 0.9.1 |
| Data | Amazon RDS MySQL (single-AZ), TLS with `VERIFY_IDENTITY` |
| Network and edge | VPC with public subnets and security groups as the perimeter (no NAT, cost-driven), Route 53, ACM, AWS Load Balancer Controller (ALB) |
| Registry | Amazon ECR, scan-on-push, lifecycle policies (dev tags are mutable; prod is configured immutable) |
| Secrets | AWS Secrets Manager, External Secrets Operator (ESO) |
| Packaging and delivery | One generic Helm chart, per-service and per-environment values, Argo CD v3.6.3 |
| CI | GitHub Actions with OIDC federation to AWS, Buildx and QEMU for arm64, Trivy |
| Observability | Prometheus, Alertmanager, Grafana, Loki, Fluent Bit, kube-state-metrics, Zipkin |
| Cost control | AWS Budgets (dev, alerts only) |

## Architecture

Several small diagrams rather than one crowded one. Solid arrows are request or data flow. Dotted arrows are control, configuration or registration.

### 1. Request path

Requests go from the ALB to the API Gateway and then directly to the backend services. Eureka is only a registry the gateway and services consult to find each other; no request passes through it.

```mermaid
flowchart LR
    user([Browser]) -->|HTTPS| r53[Route 53 alias]
    r53 --> alb[ALB<br/>ACM certificate, TLS 1.2/1.3]
    alb -->|"GET /, /api reads"| gw[api-gateway]
    alb -.->|"writes on /api: 403 unless source IP allowed"| gw
    gw --> cust[customers-service]
    gw --> visits[visits-service]
    gw --> vets[vets-service]
    gw -.->|"GenAI route: service not deployed"| genai[genai-service]
    cust -->|"MySQL over verified TLS"| rds[(RDS MySQL)]
    visits --> rds
    vets --> rds
    eureka[discovery-server<br/>Eureka]
    cfg[config-server]
    gw -.->|"look up instances"| eureka
    cust -.-> eureka
    visits -.-> eureka
    vets -.-> eureka
    gw -.->|"fetch config at start"| cfg
    cust -.-> cfg
    visits -.-> cfg
    vets -.-> cfg
    admin[admin-server] -.->|"reads registry"| eureka
```

Startup order is enforced with init containers: Config Server, then Discovery Server, then everything else.

### 2. Delivery: CI to GitOps

```mermaid
flowchart LR
    dev([Developer]) -->|push to main| appRepo[Application fork<br/>build-push workflow]
    appRepo -->|"OIDC, short-lived role"| ecr[(ECR<br/>arm64 images, SHA tags)]
    appRepo -->|"repository_dispatch"| platRepo[Platform repo<br/>update-image-tags workflow]
    platRepo -->|"commit new tag to helm-values/dev.yaml"| git[(Git main)]
    argo[Argo CD in EKS] -->|"polls, renders chart + values"| git
    argo -->|"sync (auto in dev)"| eks[EKS workloads]
    ecr -->|"image pull"| eks
```

GitHub Actions never runs `kubectl` or `helm`. Prod Applications exist but have no automated sync and are not activated.

### 3. Secrets

```mermaid
flowchart LR
    tf[Terraform RDS module] -->|"creates credentials"| sm[(AWS Secrets Manager)]
    sm -->|"IRSA role"| eso[External Secrets Operator]
    eso -->|"refresh every 1h"| ks[Kubernetes Secret<br/>petclinic-db-credentials]
    ks -->|"secretKeyRef"| pods[customers, visits, vets pods]
    openai[openai-api-key container<br/>empty, awaiting value] -.-> sm
```

### 4. Observability

```mermaid
flowchart LR
    apps[api-gateway, customers,<br/>visits, vets] -->|"/actuator/prometheus"| prom[Prometheus]
    kubelet[kubelet cAdvisor,<br/>kube-state-metrics] --> prom
    prom --> graf[Grafana]
    prom -->|"5 alert rules"| am[Alertmanager]
    nodes[Fluent Bit on every node] -->|logs| loki[Loki]
    loki --> graf
    loki -->|"2 log alert rules"| am
    am -->|"email (receipt unconfirmed)"| mail([Recipient])
    apps -->|"spans"| zip[Zipkin, in-memory]
```

### 5. Scaling components

```mermaid
flowchart LR
    subgraph installed["Installed in dev"]
        ms[Metrics Server]
        kp[Karpenter controller<br/>on managed nodes]
    end
    subgraph managed["Baseline: 5 managed t4g.small nodes"]
        svc[Seven application services<br/>1 replica each, no HPA]
    end
    subgraph testonly["Test only, removed after the run"]
        pool[NodePool scaling-test<br/>on-demand, tainted, 4 CPU cap]
        hpa[hpa-burner + HPA]
    end
    ms --> hpa
    kp --> pool
    kp -. "never disrupts" .-> managed
```

The default NodePool, Spot and application HPAs (prod values only) are **not enabled**.

## Setup sequence

Everything is run from this repository after AWS credentials are configured. Each step is a saved plan or script with its own verification section. Commands, gates and rollback live in the linked guides and are not repeated here.

1. **State backend:** `scripts/bootstrap-state.sh`, then `terraform init` per environment (`docs/technical-spec.md`).
2. **Network, EKS, ECR, RDS, DNS, secrets:** `terraform plan -out` and `terraform apply` in `terraform/environments/dev`, always from a saved plan. Module READMEs under `terraform/modules/` describe each module.
3. **Cluster add-ons and ingress:** `scripts/install-lb-controller.sh`, `scripts/install-eso.sh`, `scripts/render-ingress.sh`. See [kubernetes-deployment.md](docs/kubernetes-deployment.md).
4. **Images and CI:** [ci-guide.md](docs/ci-guide.md) (OIDC role, secrets, first run). `scripts/build-push-images.sh` is the manual fallback.
5. **Helm and Argo CD:** [helm-guide.md](docs/helm-guide.md), then [argocd-guide.md](docs/argocd-guide.md) (install, adoption, auto-sync).
6. **Observability:** [observability-guide.md](docs/observability-guide.md) (private Secrets are created by script, never committed).
7. **Scaling and budgets:** [scaling-guide.md](docs/scaling-guide.md).
8. **Validate locally at any time:** `./scripts/validate-helm.sh`.

`*.tfvars` and plan files are git-ignored. Destructive commands are blocked by project hooks.

## Documentation map

| Topic | Document |
|---|---|
| Backlog (epics, stories, status) | [docs/jira-backlog.md](docs/jira-backlog.md) |
| Technical specification | [docs/technical-spec.md](docs/technical-spec.md) |
| CI pipeline | [docs/ci-guide.md](docs/ci-guide.md) |
| GitOps (Argo CD) | [docs/argocd-guide.md](docs/argocd-guide.md) |
| Helm chart | [docs/helm-guide.md](docs/helm-guide.md) |
| Kubernetes deployment, DB TLS | [docs/kubernetes-deployment.md](docs/kubernetes-deployment.md) |
| Secret handling and rotation | [docs/secret-rotation.md](docs/secret-rotation.md) |
| Observability | [docs/observability-guide.md](docs/observability-guide.md) |
| Scaling and budgets | [docs/scaling-guide.md](docs/scaling-guide.md) |
| Security audit, baseline | [docs/security/audit-before.md](docs/security/audit-before.md) |
| HIGH-001 fix | [docs/security/HIGH-001-remediation.md](docs/security/HIGH-001-remediation.md) |
| Security audit, after fix | [docs/security/audit-after.md](docs/security/audit-after.md) |
| Production readiness review | [docs/production-readiness-review.md](docs/production-readiness-review.md) |
| Portfolio and interview preparation | [docs/portfolio-and-interview.md](docs/portfolio-and-interview.md) |

## Repository layout

```
terraform/environments/{dev,prod}/   Root modules, one state key each
terraform/modules/                   vpc, eks, ecr, rds, dns, secrets, eso, lb-controller,
                                     github-oidc, karpenter, budgets, observability
helm/petclinic-service/              Generic chart shared by all 8 services
helm-values/                         Per-service files plus dev.yaml and prod.yaml
k8s/argocd/                          Argo CD install, AppProjects, 16 Applications (8 x 2 envs)
k8s/base/                            Namespaces, ESO, ingress, observability, Karpenter,
                                     Metrics Server, scaling tests (older Kustomize service
                                     manifests remain for reference; Helm and Argo own dev)
.github/workflows/                   update-image-tags.yml (the build workflow is in the app fork)
scripts/                             Install, render, validate and cost-control helpers
docs/                                Guides, audits, reviews, backlog
```

## Known limitations

- **GenAI** is not deployed; its route returns 503.
- **Prod is not deployed.** It has never been planned, rendered against real values or synced.
- **No user authentication.** The IP allowlist on write methods is a network control. Anyone behind the allowed address can still write, the address can change, and reads (including `/actuator/prometheus`) remain public (MED-001).
- **Open Medium findings (6):** public actuator metrics, NetworkPolicy not enforced, IMDS hop limit 2, three services using the RDS master account, writable root filesystems, and an unverified CI token scope. Remediation has not started.
- **Single-AZ database** and mostly single-replica dev services: a rollout causes a short outage.
- **Thin node headroom:** during the scaling test, node memory was 66% to 104% of allocatable on the five managed nodes.
- **In-memory tracing** (Zipkin) and alert silences are lost on restart.
- **Alert email receipt is unconfirmed**, and budget email delivery has not been tested.
- **Checkov, Trivy on IaC, tfsec and gitleaks were not run** in the audits (not installed); secret scanning was pattern-based.
- **Screenshots and browser checks** for several application views are still pending in the submission document.

## Operating costs

No billing totals are recorded in this repository, so none are claimed. What is documented:

- Baseline dev footprint: 5 `t4g.small` nodes, one `db.t4g.micro` RDS instance, an ALB, a Route 53 zone, 25 GiB of gp3 volumes for monitoring, ECR storage. Free-tier and free-trial eligibility were **not verified** for the nodes or the database.
- Reference prices read on 2026-12-02: `t4g.small` 0.0192 USD per hour on-demand, gp3 0.0952 USD per GB-month (eu-central-1). Public IPv4, data transfer and ALB charges were not itemised.
- The Karpenter test used at most two extra `t4g.small` nodes for minutes. It is bounded by NodePool limits, which are **not** a billing cap.
- `petclinic-dev-monthly` is a 100 USD budget with email alerts at 50%, 80% and 100%. It only notifies; it does not stop spend. It filters on the `Environment` tag, which was activated on 2026-12-02, so spend before that is not counted and untagged costs are excluded.
- `scripts/stop-env.sh` and `scripts/start-env.sh` exist for pausing the environment; `terraform destroy` requires explicit approval.
