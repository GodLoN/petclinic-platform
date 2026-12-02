# Security Audit Report (after HIGH-001 fix)

**Last Updated:** 2026-12-02
**Purpose:** Re-run of the Section 15 audit with the same scope and severity rules as `docs/security/audit-before.md`, to verify HIGH-001 and check for regressions.

## Overall Score: Critical: 0, High: 0, Medium: 6, Low: 16

Baseline was Critical 0, High 1, Medium 6, Low 16. HIGH-001 is resolved for anonymous writes. The re-audit agent reported 7 Medium findings because it raised one unverified item, MED-007 (possible bypass of the `/api*` rules through path variants). I tested that item live and could not reproduce a bypass (section 4), so it is not counted. MED-006 is still unverified.

## 1. Scope and revisions

| Item | Value |
|---|---|
| Platform repo | `petclinic-platform`, branch `epic-16-helm`, HEAD `5e7ed95` (before: `cb543e6`, baseline commit `2a62af5`) |
| Application repo (read-only) | `spring-petclinic-microservices`, `main`, `347f2d7` (unchanged) |
| Scope | Same as baseline: Terraform modules and environment roots, `k8s/**`, `helm/`, `helm-values/`, `scripts/`, `.github/workflows/`, Argo CD, and the application repo's workflows, Dockerfile, POMs and gateway config |
| Changed since baseline | `.gitignore`, `k8s/base/ingress/ingress.yaml`, `scripts/render-ingress.sh`, `docs/security/HIGH-001-remediation.md`. Nothing under `terraform/`, `helm/`, `helm-values/`, `.github/` or Argo CD. |

Because nothing else in scope changed, every finding other than HIGH-001 is carried over from the baseline evidence and was not re-audited line by line.

## 2. Tools actually run

- Re-audit agent: `git`, `grep`, `find`, file reads, `bash -n scripts/render-ingress.sh` (syntax OK). Its live `kubectl` read timed out, and its probe batch was blocked by the permission classifier and not retried.
- Me, live: HTTP requests to the public host from the operator workstation and from an in-cluster pod, ALB listener-rule listing, Argo CD application status, ALB target health (see `HIGH-001-remediation.md` and section 4).
- Not run: Checkov, Trivy, tfsec, kubeconform, shellcheck, gitleaks, actionlint (not installed; nothing was installed for this audit).

## 3. HIGH-001: resolved

| Check | Result |
|---|---|
| Rule order allow, then deny, then host rule | Confirmed in `k8s/base/ingress/ingress.yaml` and in the live ALB rules (priorities 1, 2, 3, default 404) |
| Methods denied | POST, PUT, PATCH, DELETE on `/api*`, fixed-response 403 |
| Operator IP in Git | None. Placeholder only. The local file is ignored (`.gitignore:68`) and was never committed |
| Renderer validation | Single IPv4 /32 only, octets at most 255, rejects `0.0.0.0/32` and `255.255.255.255/32`, refuses output if any `REPLACE_` remains |
| Write surface | Gateway routes are only `/api/vet`, `/api/visit`, `/api/customer`, `/api/genai`; all backend write mappings sit behind them. `ApiGatewayController` is GET only. `POST /fallback` exists outside `/api` and only returns a 503 body |
| Actuator writes | `MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE` is `health,info,metrics,prometheus` in all service values, so state-changing endpoints are not exposed. Not re-probed live |
| Live behaviour | Unauthorised pod: POST/PUT/PATCH/DELETE 403, GETs 200. Allowed workstation: malformed POST reached the app (400), reads 200. Target healthy, 7 of 7 Argo CD apps Synced/Healthy |

This is a network restriction, not authentication.

## 4. MED-007 validation (raised by the re-audit agent, tested by me)

Concern: the ALB might match the raw path while the gateway decodes it, so an encoded or normalised path could skip the `/api*` rules.

Tested from the in-cluster pod (a non-allowed source), with `curl --path-as-is`. POSTs were malformed JSON, so nothing could be created.

| Request | Result | Meaning |
|---|---|---|
| GET `/api/vet/vets` | 200 | baseline |
| GET `/%61pi/vet/vets` | 200 | gateway decodes the path (the precondition) |
| POST `/%61pi/customer/owners` | **403** | ALB decodes before matching; deny applies |
| POST `/api/../api/customer/owners` | **403** | ALB normalises; deny applies |
| GET and POST `//api/...`, `/API/...`, GET `/api%2F...` | 404 | no gateway route for these forms, so no write reaches the app |

Result: not reproduced. The only variant that the gateway accepts (`%61`-encoded) is still denied by the ALB, and the forms that slip past the ALB rule have no gateway route. I treat MED-007 as a closed hypothesis, not a finding. This covers the variants above only. It is not a proof against every possible encoding. The re-audit agent's suggested hardening (a deny on write methods for every path, not just `/api*`) would remove the question entirely and can be done later if wanted.

## 5. Findings

### High
None.

### Medium (unchanged from baseline)

| ID | Summary |
|---|---|
| MED-001 | Actuator metrics and info are publicly readable via the ingress (`helm-values/api-gateway.yaml:17`) |
| MED-002 | NetworkPolicy is not enforced (VPC CNI network policy agent disabled) |
| MED-003 | IMDS hop limit 2 on nodes (`terraform/modules/eks/main.tf`, `k8s/base/karpenter/ec2nodeclass.yaml`) |
| MED-004 | Three services use the RDS master account |
| MED-005 | Writable root filesystem on application, Grafana and Zipkin containers. Writable mounts needed first: `/tmp` for every Spring service, the Config Server Git clone area, the truststore init container's `/tmp` and `rds-tls` volume, Grafana `/tmp` and `/var/log/grafana`, Zipkin `/tmp` |
| MED-006 | Token that commits image tags may carry broad write access. Unverified: GitHub settings are not readable from this host |

### Low
All 16 baseline findings (LOW-001 to LOW-016) are carried over unchanged. Informational, not counted: `POST /fallback` is public and side-effect free; lowercase or custom HTTP methods are not matched by the ALB deny rule but have no known write path; `X-HTTP-Method-Override` is not enabled in the gateway code that was read, and was not tested.

## 6. Before and after

| ID | Before | After |
|---|---|---|
| HIGH-001 | High, confirmed | Resolved |
| MED-001 to MED-006 | Medium | Unchanged |
| MED-007 | not present | Raised unverified, tested, not reproduced; not counted |
| LOW-001 to LOW-016 | Low | Unchanged |

No new finding was introduced by the fix: no new secret, IAM, security-group or workload change.

## 7. Residual risk

- An IP allowlist is not authentication. Anyone behind the allowed address (shared NAT, same network, a compromised workstation) can still write, and there is no per-user audit trail.
- The allowed address is a workstation ISP address and can change. Writes then return 403 until the ignored file is updated and the ingress is re-rendered and applied. A stale entry that the ISP later reassigns would grant that party write access.
- Reads stay public, including `/actuator/prometheus`, `/metrics` and `/info` (MED-001).
- The app itself still accepts writes from anything that reaches the gateway, including in-cluster pods, because NetworkPolicy is not enforced (MED-002).
- The allowed address is visible in the live Ingress annotations to anyone with Ingress read access in the cluster.
- The unauthorised-source tests ran from a pod inside AWS, not from an arbitrary internet host. They exercise the same ALB rule.
- Not audited: external config repository, GitHub settings, prod and GenAI (code only), Java business logic.

## 8. Remediation order

MED-001, MED-005, MED-003, MED-002 (enable enforcement before any policy), MED-004, MED-006, then the Lows. Not started, per instruction.
