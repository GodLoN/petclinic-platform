# Security Audit Baseline (Section 15, before remediation)

**Last Updated:** 2026-12-02
**Purpose:** Read-only baseline of the platform and application CI before any Section 15 fix, so each remediation can be verified and committed on its own.

## Overall Score: Critical: 0, High: 1, Medium: 6, Low: 16

One Medium (MED-006) is unverified because it depends on GitHub settings that cannot be read from this host.

## Contents

1. [Scope and revisions](#1-scope-and-revisions)
2. [Method and tools actually run](#2-method-and-tools-actually-run)
3. [Findings](#3-findings)
4. [Checked, not an issue](#4-checked-not-an-issue)
5. [Not audited and limits](#5-not-audited-and-limits)
6. [Compliance summary](#6-compliance-summary)
7. [Remediation order](#7-remediation-order)

## 1. Scope and revisions

| Item | Value |
|------|-------|
| Platform repo | `petclinic-platform`, branch `epic-16-helm`, commit `cb543e6c9fa6a0d418a893514f4966482e4b3e1e` (2026-12-02) |
| Application repo (read-only) | `spring-petclinic-microservices`, branch `main`, commit `347f2d7c18b43404713d9e9be5ab7b6a1f2db5f1` |
| In scope | `terraform/modules/*`, `terraform/environments/{dev,prod}`, `k8s/**`, `helm/`, `helm-values/`, `scripts/`, `.github/workflows/`, Argo CD projects/applications/install, and the application repo's `.github/workflows/*`, `docker/Dockerfile`, POMs and gateway config |
| Live state read | Dev cluster `petclinic-dev` (CNI, namespaces, Argo CD, deployed pod specs) and AWS (node metadata options, EKS endpoint, cost tags), plus status-code probes of the public dev URL |
| Evidence classes | **DEPLOYED** runs in dev now. **INACTIVE** GenAI, prod, optional Spot. **HISTORICAL** superseded or generated files. **VENDORED** unchanged upstream manifests (Argo CD `install.yaml`, Metrics Server `components.yaml`, the AWS Load Balancer Controller policy JSON) |
| Not opened | `*.tfvars`, plan files, state and `.terraform/` contents. No secret values were printed |

Not findings by themselves: account IDs, ARNs, public certificates, the public truststore password `changeit`.

## 2. Method and tools actually run

Run: `grep`, `find`, `git ls-files`, `git check-ignore`, `terraform fmt -check -recursive`, `helm template` and `helm lint` (chart with dev and prod values), `kubectl kustomize` (offline), `kubectl apply --dry-run=client`, read-only `kubectl get` and `aws ... describe-*` calls, and HTTPS status-code probes of the public dev hostname (one request with a deliberately malformed JSON body to a write route, which the application rejected with 400 and did not store).

**Not run, because not installed (and not installed for this audit):** Checkov, Trivy, tfsec, kubeconform, kubesec, shellcheck, hadolint, gitleaks, trufflehog, actionlint, yamllint. Secret scanning was therefore pattern-based `grep` only. `gh` is not installed, so GitHub branch protection and secret scopes were not read.

How findings were validated: the auditor's candidates were re-checked against live evidence where possible. **C** = confirmed by file plus live or rendered evidence. **U** = unverified, with the command that would settle it.

## 3. Findings

### High

**HIGH-001 | DEPLOYED | C | Public unauthenticated application writes**
- Where: `k8s/base/ingress/ingress.yaml:24,47-51` (internet-facing ALB, single rule `/` Prefix to `api-gateway:8080`, no WAF or ALB auth annotation); `terraform/modules/vpc/main.tf:206-225` (ALB SG 80/443 from `0.0.0.0/0`, allowed by project policy). Application: no `spring-boot-starter-security` or `spring-security` in any `pom.xml`.
- Evidence: public GET of `/api/customer/owners`, `/api/vet/vets` returned 200; a malformed `POST /api/customer/owners` reached the application (400, not 403/401). Port 80 redirects to HTTPS (301).
- Risk: anyone on the internet can create, change and delete owners, pets and visits (all POST/PUT/DELETE routes the gateway forwards), writing to RDS and filling it with junk.
- Fix: block write methods on `/api` at the ALB with a fixed-response listener rule (annotations `actions.*` plus `conditions.*` with `http-request-method`), optionally allowing a trusted source CIDR; alternatives are WAFv2 or ALB OIDC auth. The application repo is read-only, so app-level auth is out of reach.
- Verify: malformed `POST` returns 403 from the ALB, GETs still return 200, targets stay healthy.

### Medium

**MED-001 | DEPLOYED | C | Actuator metrics publicly readable**
- Where: `helm-values/api-gateway.yaml:17` (`MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE: health,info,metrics,prometheus`); ingress forwards all of `/`.
- Evidence: public `/actuator/prometheus` 200 (about 155 KB), `/actuator/metrics` 200, `/actuator/info` 200, `/actuator/health` 200 with status only (no components). `/actuator/env`, `/heapdump`, `/loggers`, `/gateway/routes` returned 404.
- Risk: public disclosure of service names, JVM and request metrics, build info and route counts. No secrets exposed.
- Fix: ALB fixed-response 403 for `/actuator` except `/actuator/health`; the ALB health check and Prometheus scrapes go straight to pods and do not use this path. Only drop `metrics` from the include list if nothing needs it.
- Warning: do not move to a separate management port without changing probes, `healthcheck-port` and `k8s/base/observability/overlays/dev/targets.yml`.

**MED-002 | DEPLOYED | C | NetworkPolicy not enforced, no policies for app or monitoring**
- Evidence: VPC CNI `v1.23.3-eksbuild.1`; the `aws-eks-nodeagent` container runs with `--enable-network-policy=false`; no PolicyEndpoints; no NetworkPolicy in `petclinic-dev`, `monitoring` or `tracing` (only 7 vendored Argo CD ones exist, unenforced). `terraform/modules/eks/main.tf:326` (`aws_eks_addon.vpc_cni`, no `configuration_values`); `terraform/modules/vpc/main.tf` `eks_node_ingress_self` allows all node-to-node traffic.
- Risk: a compromised pod can reach Eureka 8761, Config Server 8888, admin 9090, Prometheus, Loki (`auth_enabled: false`, `k8s/base/observability/base/loki/loki.yaml:1`), Grafana, Zipkin and RDS 3306 (RDS trusts the node SG).
- Fix: first enable enforcement (`configuration_values = jsonencode({ enableNetworkPolicy = "true" })`), then add policies one namespace at a time, starting with `petclinic-dev`. Nothing changes until policies exist. Policies must allow: Config Server 8888 and Eureka 8761 from all services; DNS UDP/TCP 53; RDS 3306 only from customers, visits, vets; Prometheus scrapes of `/actuator/prometheus` and Fluent Bit to Loki 3100; Zipkin 9411; ALB to api-gateway 8080 (target-type `ip`, so allow the VPC subnet CIDRs); kubelet probes; API server 443; config-server to GitHub 443.
- Verify: `--enable-network-policy=true`, PolicyEndpoints appear, then a probe pod is denied while all seven services stay Ready.

**MED-003 | DEPLOYED | C | IMDS hop limit 2**
- Where: `terraform/modules/eks/main.tf:188`; `k8s/base/karpenter/ec2nodeclass.yaml` (`httpPutResponseHopLimit: 2`).
- Evidence: the 5 running nodes report `HttpTokens=required`, `HttpPutResponseHopLimit=2`.
- Risk: any pod can obtain node-role credentials (worker, CNI, ECR read).
- Fix: hop limit 1 in the launch template and EC2NodeClass. Warning: workloads that need IMDS from a pod network namespace break (check the Load Balancer Controller, Karpenter and EBS CSI configuration for explicit region and VPC settings), and a launch template change rolls the managed node group. Canary one node.

**MED-004 | DEPLOYED | C | Three services use the RDS master account**
- Where: `terraform/modules/rds/main.tf:16,91,139` (`petclinic` master user in the single secret); `helm-values/customers-service.yaml:29-33`.
- Risk: one compromised service gets full database administration, including DDL.
- Fix: per-service MySQL users with `petclinic.*` DML only, separate Secrets Manager secrets, matching ExternalSecrets, and an update to the ESO role `secret_arns` first.

**MED-005 | DEPLOYED | C | Writable root filesystem on application, Grafana and Zipkin containers**
- Where: `helm/petclinic-service/values.yaml:115` (`readOnlyRootFilesystem: false`); deployed `api-gateway` and both init containers show `readOnlyRootFilesystem: false`; `grafana.yaml` and `zipkin.yaml` set none.
- Controls already present (deployed spec): `runAsNonRoot`, UID/GID 1000, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `automountServiceAccountToken: false`.
- Fix: set it to `true` only together with writable mounts: an `emptyDir` at `/tmp` (with `sizeLimit`) for every Spring service; Config Server also needs the Git clone area (it sets `HOME=/tmp`); the truststore init container writes `/tmp` and the `rds-tls` volume. Grafana needs `/tmp` and `/var/log/grafana` (or console logging) beside its PVC; Zipkin needs `/tmp`. Already read-only: Prometheus, Loki, Alertmanager, kube-state-metrics, Fluent Bit, Metrics Server.
- Verify: canary one service first and check logs for "Read-only file system".

**MED-006 | DEPLOYED | U | Token that triggers image-tag commits may carry broad write access**
- Where: application `build-push.yml:252` (`PLATFORM_REPO_TOKEN`); platform `.github/workflows/update-image-tags.yml:13,54` (`contents: write`, `git push`); dev Applications track `main` with prune and self-heal.
- Risk: repository-dispatch needs write on the platform repo, so the secret may also push directly to `main`, which Argo CD deploys to dev.
- Good: payload is validated (7 hex characters, service allow-list) and passed through env variables.
- Unverified because: branch protection, token type, scope and expiry cannot be read here. Check in GitHub settings or with `gh api repos/<owner>/petclinic-platform/branches/main/protection`.
- Fix: a fine-grained token or GitHub App limited to the platform repo with an expiry, plus a ruleset on `main`.

### Low

| ID | Class | Finding and location | Fix |
|----|-------|----------------------|-----|
| LOW-001 | DEPLOYED C | No customer-managed KMS keys: RDS `rds/main.tf:97`, Secrets Manager, ECR (AES256), state bucket SSE-S3. The RDS master password also sits in Terraform state, which the S3 state bucket protects | Acceptable for learning; consider CMKs and tight state-bucket access |
| LOW-002 | DEPLOYED C | RDS does not force TLS: parameter group `rds/main.tf:66-75` has only charset and collation. Clients already use `VERIFY_IDENTITY` | Add `require_secure_transport = 1` after confirming all clients use TLS |
| LOW-003 | DEPLOYED C | Broader SG rules than needed: NodePort range 30000-32767 between ALB and nodes (`vpc/main.tf:172-180,226-234`) although the ingress uses `target-type: ip`; all-protocol control-plane ingress; all-protocol egress | Remove NodePort rules after checking targets stay healthy; narrow the rest; keep the controller-managed backend rule |
| LOW-004 | DEPLOYED C | ALB has no access logs, no `drop_invalid_header_fields`, no deletion protection (`ingress.yaml`). TLS policy and HTTPS redirect are good | Add load-balancer attributes (deletion protection interacts with Terraform teardown) |
| LOW-005 | DEPLOYED C | Managed node role uses `AmazonEC2ContainerRegistryReadOnly` (all ECR repos, `eks/main.tf`) | Custom policy for `petclinic-dev/*` |
| LOW-006 | VENDORED | `terraform/modules/lb-controller/policies/iam_policy_v2.14.1.json` has broad `Resource: "*"` entries (upstream AWS policy) | Context only; track upstream |
| LOW-007 | DEPLOYED C | `petclinic-dev` enforces PSA `baseline` and warns on `restricted` (`k8s/base/namespaces/petclinic-dev.yaml:11-12`); `monitoring`, `tracing`, `external-secrets` have no labels; app pods already meet `restricted` | Server-side dry-run, then enforce `restricted` on `petclinic-dev`; `monitoring` cannot be restricted while Fluent Bit uses hostPath and root |
| LOW-008 | DEPLOYED C | Fluent Bit runs as root and mounts all of `/var/log` read-only (`fluent-bit.yaml:78,88`) | Mount only `/var/log/pods` and `/var/log/containers` |
| LOW-009 | DEPLOYED C | Grafana admin and Alertmanager SMTP/Slack secrets are created by hand, not through Secrets Manager and ESO (script itself handles values safely) | Optional: move to ESO for rotation and audit |
| LOW-010 | DEPLOYED C | Application CI: `maven-build.yml` has no `permissions:` and tag-pinned actions; `check-pr-template.yml` uses `pull_request_target` (`:4`) with a PAT and floating `@v7`. No checkout of PR code and no injection path found | Pin to SHAs; add `permissions: contents: read` |
| LOW-011 | DEPLOYED C | `docker/Dockerfile:1,8`: `eclipse-temurin:17` full JDK, no digest, no `USER`; Kubernetes forces UID 1000. Trivy scans vulnerabilities only; ECR dev tags are mutable | `USER 1000`, digest-pin, consider JRE image |
| LOW-012 | DEPLOYED C | State bootstrap has versioning, SSE and public-access block, but no TLS-only bucket policy, access logs or DynamoDB point-in-time recovery | Add them |
| LOW-013 | DEPLOYED C | EKS: control-plane logs api/audit/authenticator only, no retention set, no secrets KMS config. Public endpoint is restricted to one `/32` and `0.0.0.0/0` is rejected by validation | Add log types and retention |
| LOW-014 | DEPLOYED C | Positive with a note: AppProjects are scoped to one repo and one namespace each with no Secret/RBAC kinds; dev tracks `main` with prune and self-heal, so any merge deploys (see MED-006) | None |
| LOW-015 | INACTIVE | GenAI needs `OPENAI_API_KEY` from an ExternalSecret that has no value; prod Applications and values are render-only; the Spot NodePool copy is not referenced | None until activation |
| LOW-016 | DEPLOYED C | Argo CD built-in `admin` account is enabled (default); `argocd-initial-admin-secret` is already absent and the server is ClusterIP, but `docs/argocd-guide.md:36` still says the password hardening is open. Auditor rated this Medium; I lowered it because no initial credential remains and there is no external exposure | Confirm the admin password was changed, set `admin.enabled: "false"` with named accounts if wanted, and correct the doc |

## 4. Checked, not an issue

- No real secrets in tracked files: pattern scan for AWS keys, GitHub and Slack tokens, private keys and OpenAI-style keys found none; no `kind: Secret` in tracked YAML; only `terraform.tfvars.example` files are tracked; `.gitignore` covers `*.tfvars`, `.env`, `*.pem`, `*.key`, kubeconfig, state, plans and `k8s/.rendered`.
- RDS: encrypted, not public, SG source is the node SG on 3306 only. S3 state: versioned, encrypted, public access blocked. ESO, GitHub OIDC (pinned to one repo and `refs/heads/main`), EBS CSI, Load Balancer Controller and Karpenter roles all carry `sub` and `aud` conditions; Karpenter policy is tag-scoped and `iam:PassRole` is limited to the node role.
- Build workflow: actions pinned to commit SHAs, least-privilege `permissions`, no `pull_request_target`, Trivy CRITICAL gate (`exit-code: 1`) runs before AWS credentials and before the push, OIDC with `allowed-account-ids`, payload handled through env variables.
- Helm chart: probes, requests and limits on every container, digest-pinned busybox, no `latest` tags, `helm lint` passes. No privileged, hostPath or hostNetwork on application pods. All Services are ClusterIP; Grafana sign-up and anonymous access are off.
- `/actuator/env`, `/heapdump`, `/loggers` and gateway routes are not reachable publicly (404).
- HISTORICAL: `k8s/.rendered/` is untracked and ignored; `k8s/base/<service>` and `k8s/overlays/*` are superseded by Helm and Argo CD. Ingress, ESO, Karpenter, observability, namespaces, RDS CA and Metrics Server manifests are still applied directly and are counted as DEPLOYED.

## 5. Not audited and limits

- External config repository (pinned commit `323993c`) was not readable: actuator `show-details` and exposure defaults are known only through live probes.
- GitHub settings (branch protection, secret scopes, environments) not visible.
- Prod and GenAI reviewed from code only. Java business logic and application-level injection were not tested.
- The api-gateway route file was read only up to line 40.
- Findings from scanners that were not installed (misconfiguration and secret scanners) are not represented.

## 6. Compliance summary

| Check | Status | Notes |
|-------|--------|-------|
| Encryption at rest | Pass | AWS-managed keys only (LOW-001) |
| Encryption in transit | Pass with gaps | ALB TLS 1.3 policy; RDS TLS verified by clients but not enforced (LOW-002) |
| Least-privilege IAM | Pass with gaps | OIDC/IRSA scoped; IMDS hop limit and ECR read (MED-003, LOW-005) |
| No public access | Fail | Unauthenticated writes and public metrics (HIGH-001, MED-001) |
| Secrets management | Pass with gaps | None in Git; shared DB master user (MED-004) |
| Network segmentation | Fail | No enforced NetworkPolicy (MED-002) |
| CI/CD | Pass with gaps | Token scope and branch protection unverified (MED-006) |

## 7. Remediation order

HIGH-001, then MED-001 (same ingress change area), MED-005, MED-003, MED-002 (enable enforcement before any policy), MED-004, MED-006, then the Lows. Fix and verify one finding at a time and commit each separately.
