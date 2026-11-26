# DNS and ingress (dns and lb-controller modules)

**Last Updated:** 2026-11-26

**Purpose:** Public Route 53 hosted zone for `godlonlabs.com.ng` (registered at DomainKing), a hostname-specific ACM certificate, the AWS Load Balancer Controller IAM/IRSA role, the dev Ingress and a conditional ALB alias record. Tickets: PETPLAT-28 to 32.

## Table of Contents

1. [Status](#status)
2. [Design decisions](#design-decisions)
3. [Certificate states: requested versus ready](#certificate-states-requested-versus-ready)
4. [Staged deployment sequence](#staged-deployment-sequence)
5. [Why no ALB appears without the api-gateway Service](#why-no-alb-appears-without-the-api-gateway-service)
6. [Load balancer security groups](#load-balancer-security-groups)
7. [TLS policy](#tls-policy)
8. [Versions](#versions)
9. [Cleanup and recreating the zone](#cleanup-and-recreating-the-zone)

## Status

Dev, verified 2026-11-26:

| Item | Result |
|------|--------|
| Delegation | Google and Cloudflare DNS return the four Route 53 nameservers for `godlonlabs.com.ng` |
| Certificate | `ISSUED`, validation `SUCCESS`, expires 2027-06-11. Terraform state `validated` |
| Controller | v2.14.1 running (one replica); Ingress reconciled on Kubernetes 1.37 |
| Load balancer | `petclinic-dev-alb`, internet-facing application type; gateway target healthy on 8080 |
| Alias record | `petclinic-dev.godlonlabs.com.ng` resolves |
| HTTP | 301 to HTTPS |
| HTTPS | 200, certificate verifies |

| TLS | `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`: TLS 1.2 and 1.3 accepted, 1.0 and 1.1 rejected ([TLS policy](#tls-policy)) |

**Known limitations (dev):**

- Seven services are deployed. genai-service is pending its OpenAI key, so `/api/genai/*` returns 503.
- The public demo routes have **no authentication**. Actuator paths (`/actuator`, `/actuator/metrics`, `/actuator/prometheus` and per-service `/api/{service}/actuator` paths) answer from the internet, and the application's write endpoints are routed (not exercised).
- The controller's backend security group widens the load balancer's outbound access ([security groups](#load-balancer-security-groups)).
- Prod is not applied.

## Design decisions

| Topic | Decision |
|-------|----------|
| Zone | One public zone, created by the **dev** root (`create_zone = true`). Prod uses `create_zone = false` and looks the zone up by name, so apply dev first. A second zone would get different nameservers and break delegation |
| Registrar | The domain is registered at DomainKing, so Route 53 does not hold it. `aws route53 list-hosted-zones` returned no zones, so Terraform creates the zone and outputs its four nameservers |
| Certificate | **Hostname-specific** (`petclinic-dev.godlonlabs.com.ng` for dev, `petclinic.godlonlabs.com.ng` for prod), `eu-central-1`. This departs from the tutorial and spec wildcard (`*.{domain}`). Reason: a wildcard is broader than needed, lets any subdomain reuse the certificate, and one name keeps validation to a single record |
| Zone deletion | No `prevent_destroy`, so course cleanup works |
| ALB security groups | The Ingress attaches the vpc module's `petclinic-{env}-alb-sg` (`alb_sg_id`, 80/443 from the internet, the CLAUDE.md ALB exception) through `alb.ingress.kubernetes.io/security-groups`. A custom frontend SG makes the controller add **no** node rules by default, so the Ingress also sets `manage-backend-security-group-rules: "true"`. The controller then attaches its shared backend SG to the ALB and opens pod port 8080 on the node SG. The existing static node rule only covers NodePorts 30000-32767, which `target-type: ip` does not use. The ALB SG already allows egress to the node SG on 8080. Each node ENI has exactly one SG (checked read-only), so the controller resolves the node SG without a `kubernetes.io/cluster/*` tag |
| Alias record | Created only when `alb_name` is set. The Ingress fixes the name (`petclinic-dev-alb`). `data.aws_lb` matches the name **and** the tag `elbv2.k8s.aws/cluster = <cluster name>` that the controller sets, and a postcondition requires an internet-facing application ALB. The alias uses the ALB's canonical hosted zone ID (`data.aws_lb.zone_id`), not the Route 53 zone ID |
| IAM policy | Upstream AWS policy for controller v2.14.1, vendored unmodified in `terraform/modules/lb-controller/policies/`. It is AWS's own scoped policy (no `*:*`), but several statements use `Resource: "*"` for describe and tagging calls, which AWS requires. This is a documented exception to the "specific resources" rule |

## Certificate states: requested versus ready

| Output | Meaning | Use on an Ingress? |
|--------|---------|--------------------|
| `dns_certificate_arn` | A certificate was **requested**. ACM status is probably `PENDING_VALIDATION` | **No** |
| `dns_certificate_status` | ACM status at the last refresh. It can lag: in the apply that completes validation it may still print `PENDING_VALIDATION` until the next refresh | Informational |
| `dns_certificate_state` | `validation_disabled` (waiting off, the default), `validation_pending` (waiting requested, not completed) or `validated` | Gate |
| `dns_certificate_ready` | `true` only in the `validated` state | Gate |
| `dns_validated_certificate_arn` | `null` until validation completed, then the ARN | **Yes** |

`scripts/render-ingress.sh` reads `dns_validated_certificate_arn` and `alb_sg_id`, checks the certificate is `ISSUED` and the security group exists, and refuses to print anything if a value is missing or a placeholder remains. In practice `validation_pending` is visible only if an apply was interrupted, because a failed apply does not write outputs. A timed-out wait leaves the certificate `PENDING_VALIDATION` in ACM.

## Staged deployment sequence

Every step that changes AWS or the cluster needs your approval. Do each plan with a saved plan file (`terraform plan -out`).

1. **Branch and validate** (done in code review): `terraform fmt -recursive`, then `terraform validate` in dev, then prod, one after the other.
2. **Plan dev** (`terraform -chdir=terraform/environments/dev plan -out dns-dev.plan`). Expect only additions: the hosted zone, certificate, validation record, the LB controller policy, role and attachment. Zero changes to VPC, EKS, ECR or RDS. Defaults keep `dns_wait_for_certificate_validation = false` and `alb_name = ""`.
3. **Apply dev** with the saved plan. The certificate is requested, and its status is `PENDING_VALIDATION`.
4. **Read the four nameservers**: `terraform -chdir=terraform/environments/dev output dns_name_servers`.
5. **Delegate at DomainKing**: replace the domain's nameservers with those four values. The domain is new, so no existing records need migrating.
6. **Wait for delegation**: confirm with `dig NS godlonlabs.com.ng +short` (or an online checker) that the four AWS nameservers answer. This can take minutes to hours.
7. **Enable validation**: set `dns_wait_for_certificate_validation = true` (in `terraform.tfvars`, which is git-ignored), plan, apply. The apply waits for ACM (up to 45 minutes).
8. **Confirm**: `dns_certificate_ready = true` and `dns_validated_certificate_arn` is set. Check `aws acm describe-certificate` reports `ISSUED`.
9. **Install the controller**: `./scripts/install-lb-controller.sh --env dev` (dry run), review, then `--execute`.
10. **Ingress** (only once the `api-gateway` Service exists in `petclinic-dev`): `./scripts/render-ingress.sh | kubectl apply -f -`. The script fills in the validated certificate ARN and the ALB security group ID. Prefer committing the rendered result through ArgoCD once it is installed.
11. **Alias record**: after `kubectl get ingress -n petclinic-dev` shows an address and `aws elbv2 describe-load-balancers --names petclinic-dev-alb` succeeds, set `alb_name = "petclinic-dev-alb"`, plan, apply.
12. **Prod** later: apply prod only after dev owns the zone. Prod's own certificate request validates through the same zone.

## Why no ALB appears without the api-gateway Service

In dev the Service and the load balancer now exist. This section applies to a fresh environment.

The controller builds the ALB from the Ingress and its backends. The Ingress routes `/` to Service `api-gateway` port 8080 in `petclinic-dev`. In a fresh environment that Service does not exist until the workloads are applied.

- If the Ingress is applied now, the controller logs an error such as "failed build model" for the missing Service, and **no ALB is created**. The Ingress has no address.
- The alias record needs an existing ALB (`data.aws_lb`), so `alb_name` must stay empty until then. With it empty, Terraform plans no alias and no lookup.
- Even with the Service present, the target group stays empty or unhealthy until `api-gateway` pods are Ready and pass `/actuator/health` on 8080. The ALB would answer 503 until then.
- No placeholder or dummy workload is deployed to force an ALB. Verify the alias, HTTP redirect and HTTPS after each environment is built.

## Load balancer security groups

Read from AWS on 2026-11-26. Nothing here was changed by hand.

| Group | Managed by | Inbound | Outbound |
|-------|-----------|---------|----------|
| `petclinic-dev-alb-sg` (`sg-0279dd081b8c394f2`) | Terraform (vpc module) | TCP 80 and 443 from `0.0.0.0/0` | To the node group: TCP 30000-32767 and 8080 |
| `k8s-traffic-petclinicdev-1c34bcde3e` (`sg-09bca4c7b10d997df`), shared backend group | AWS Load Balancer Controller | none | **All protocols to `0.0.0.0/0`** |
| `petclinic-dev-eks-node-sg` (`sg-0ed9cac09f3c14613`) | Terraform, plus one controller rule | Includes controller rule `sgr-0ced5a34b89737e39`: **TCP 8080 from the backend group** (`elbv2.k8s.aws/targetGroupBinding=shared`) | All |

- **Broader outbound access.** Both groups are attached to the load balancer and their rules combine. The backend group's allow-all egress therefore widens the load balancer's outbound access beyond the two Terraform rules. Its inbound access is unchanged. This is accepted controller behaviour, not edited here.
- **The 8080 node rule is required.** Targets are pod IPs behind the node security group. Removing the rule by hand risks breaking health checks and traffic, and the controller manages it. Terraform does not remove it: the vpc module uses separate `aws_security_group_rule` resources and no inline `ingress` blocks, so a plan reports it only as a change made outside Terraform. Keep it that way: adding an inline block would make Terraform delete the rule.
- The NodePort rules are unused with `target-type: ip`.
- The backend group and node rule are not in Terraform state. Delete the Ingress while the controller runs so it removes them.

Reference: [controller security groups](https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/v2.14.1/docs/deploy/security_groups.md).

## TLS policy

**Applied and verified in dev on 2026-11-26:** `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`, set in `k8s/base/ingress/ingress.yaml`:

```yaml
alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09
```

| Point | Detail |
|-------|--------|
| Protocols | TLS 1.2 and 1.3 only (`describe-ssl-policies`, eu-central-1) |
| TLS 1.2 ciphers | ECDHE with AES-GCM only. Clients that need CBC or RSA key exchange cannot connect. Client usage was not surveyed |
| TLS 1.3 | AES-GCM and ChaCha20. The policy also offers hybrid post-quantum key exchange; **this was not tested** |
| Why this one | AWS recommends it in the ALB documentation |
| Replaced | `ELBSecurityPolicy-2016-08`, the controller default when `ssl-policy` is not set |

### Rollout

The server dry run and `kubectl diff` showed the annotation as the only change. Applied at 17:17:22Z; the controller modified listener 443 and reported `SuccessfullyReconciled` with no errors logged. Security group rules, Deployments, pod restart counts and the port 80 listener were unchanged.

### Protocol tests

Client: OpenSSL 3.5.5 `s_client` with `-cipher 'DEFAULT:@SECLEVEL=0'`, against both load balancer addresses at the time of the test.

| Protocol | Before (`2016-08`) | After |
|----------|--------------------|-------|
| TLS 1.0 | accepted | rejected: ClientHello sent, server returned fatal `protocol_version` alert (70) |
| TLS 1.1 | accepted | rejected: ClientHello sent, server returned fatal `protocol_version` alert (70) |
| TLS 1.2 | accepted (`ECDHE-RSA-AES128-GCM-SHA256`) | accepted (`ECDHE-RSA-AES128-GCM-SHA256`) |
| TLS 1.3 | refused | accepted (`TLS_AES_128_GCM_SHA256`) |

The rejections are not a client limitation: the same client completed TLS 1.0 and 1.1 handshakes against the load balancer before the change, and against a temporary local test server afterwards.

### Public checks

Read requests only, 2026-11-26.

| Request | Result |
|---------|--------|
| `http://petclinic-dev.godlonlabs.com.ng/` | 301 to HTTPS |
| `/` over HTTPS | 200, certificate verifies (also 200 with TLS forced to 1.2 and to 1.3) |
| `/api/customer/owners` | 200, 10 items |
| `/api/customer/petTypes` | 200, 6 items |
| `/api/vet/vets` | 200, 6 items |
| `/api/visit/pets/visits?petId=7,8` | 200, 4 items |
| `/actuator`, `/actuator/info`, `/actuator/health`, `/actuator/metrics`, `/actuator/prometheus` | 200 (public, no authentication) |
| `/api/customer/actuator/health` and `/metrics`, `/api/vet/actuator/prometheus`, `/api/visit/actuator` | 200 (public, no authentication) |
| `/actuator/env`, `/api/customer/actuator/env` | 404 |
| `/api/genai/actuator/health` | 503 (not deployed) |

### Re-verify or roll back

```bash
aws elbv2 describe-listeners --region eu-central-1 --load-balancer-arn "$(aws elbv2 describe-load-balancers --region eu-central-1 --names petclinic-dev-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text)" --query 'Listeners[?Port==`443`].SslPolicy' --output text
openssl s_client -connect petclinic-dev.godlonlabs.com.ng:443 -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0' -msg </dev/null   # expect: fatal protocol_version from the server
openssl s_client -connect petclinic-dev.godlonlabs.com.ng:443 -tls1_2 </dev/null                                      # must succeed
openssl s_client -connect petclinic-dev.godlonlabs.com.ng:443 -tls1_3 </dev/null                                      # must succeed
```

A local "no protocols available" error means the client could not test: it is not a server rejection.

To roll back, with approval, set the annotation to `ELBSecurityPolicy-2016-08` (this re-enables TLS 1.0 and 1.1), review `./scripts/render-ingress.sh | kubectl diff -f -`, then `./scripts/render-ingress.sh | kubectl apply -f -`. References: [ALB security policies](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/describe-ssl-policies.html), [ssl-policy annotation](https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/v2.14.1/docs/guide/ingress/annotations.md#ssl-policy).

## Versions

| Component | Version | Source |
|-----------|---------|--------|
| AWS Load Balancer Controller | v2.14.1 | AWS EKS User Guide, "Install AWS Load Balancer Controller with Helm" |
| Helm chart `eks/aws-load-balancer-controller` | **1.14.1** (`appVersion: v2.14.1`, image tag `v2.14.1`) | `https://aws.github.io/eks-charts/index.yaml` and the chart's `Chart.yaml` and `values.yaml` |
| IAM policy | `iam_policy.json` at tag v2.14.1, byte-identical to the vendored copy (also identical at v2.14.0 and v2.15.0) | `kubernetes-sigs/aws-load-balancer-controller` |

**Correction:** the AWS guide's example uses `--version 1.14.0`, but chart 1.14.0 has `appVersion: v2.14.0`. The chart that ships controller v2.14.1 is 1.14.1, which is what this repo pins.

**Kubernetes version (checked 2026-11-24):** both `aws eks describe-cluster` (`petclinic-dev`: version `1.37`, platform version `eks.9`, `ACTIVE`) and `kubectl version` (server `v1.37.1-eks-91f89a9`) report 1.37. The v2.14.1 release notes and `docs/deploy/installation.md` state "requires Kubernetes 1.22+". That is a minimum, so 1.37 satisfies it. **No official source found states that v2.14.1 was tested on 1.37**, and the chart has no `kubeVersion` constraint. In dev the controller has since run and reconciled the Ingress (2026-11-26). Newer releases exist (chart 3.6.3 / controller v3.6.3 in the repo index). The AWS guide still documents v2.14.1, so it stays pinned. Moving to 3.x needs a separate review of its release notes and IAM policy.

**Gateway API CRDs:** not required for Ingress-only use. In the v2.14.1 source (`pkg/config/feature_gates.go`) `NLBGatewayAPI` and `ALBGatewayAPI` default to `false`, and `docs/guide/gateway/gateway.md` says the controller does not listen to Gateway API resources by default and lists the upstream Gateway API CRDs as a prerequisite only for enabling those flags. This repo does not enable them. The AWS guide's prerequisite line applies when Gateway API features are used. Controller CRDs (TargetGroupBinding, IngressClassParams, and the chart's own gateway and AGA CRDs) come from the chart itself.

**Controller CRDs:** `helm upgrade` never updates CRDs. The install script therefore applies `helm show crds ... --version <chart version>` with server-side apply and runs Helm with `--skip-crds`, so CRDs always match the controller version.

## Cleanup and recreating the zone

Destroying the dev zone and creating it again assigns **four new nameservers**. Update DomainKing with the new values, and expect the certificate to stay `PENDING_VALIDATION` until delegation points at the new zone. Certificate validation records live in the zone, so they are recreated with it. Cleanup order: remove the alias record first (set `alb_name = ""`, plan, apply), because the `data.aws_lb` lookup fails once the load balancer is gone. Then remove the Ingress while the controller runs (so it deletes the load balancer, backend group and node rule), then the rest. Destroy commands need explicit approval (CLAUDE.md).
