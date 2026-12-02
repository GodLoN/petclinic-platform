# HIGH-001 Remediation: restrict public API writes by source IP

**Last Updated:** 2026-12-02
**Environment:** dev (`petclinic-dev`, host `petclinic-dev.godlonlabs.com.ng`)
**Purpose:** Record the exact change, the ALB rule order and the verification evidence for HIGH-001 from `docs/security/audit-before.md`.

## Finding

The public ALB forwarded every method on `/api/*` to the gateway. The application has no authentication, so anyone on the internet could POST, PUT, PATCH or DELETE customer, visit and GenAI data.

## Write routes inspected (application repo, read-only)

| Gateway path | Write mappings behind it |
|---|---|
| `/api/customer/**` | `POST /owners`, `PUT /owners/{id}`, `POST /owners/{ownerId}/pets`, `PUT /owners/*/pets/{petId}` |
| `/api/visit/**` | `POST owners/*/pets/{petId}/visits` |
| `/api/genai/**` | `POST /chatclient` (service inactive) |
| `/api`, `/api/` | no route, but blocked for completeness |

All writes live under `/api`, so one path pattern, `/api*`, covers them.

## Before (live ingress, ARN and SG redacted)

```yaml
annotations:
  alb.ingress.kubernetes.io/scheme: internet-facing
  alb.ingress.kubernetes.io/target-type: ip
  alb.ingress.kubernetes.io/certificate-arn: <redacted>
  alb.ingress.kubernetes.io/security-groups: <redacted>
  alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09
  alb.ingress.kubernetes.io/healthcheck-path: /actuator/health
spec:
  rules:
    - host: petclinic-dev.godlonlabs.com.ng
      http:
        paths:
          - path: /
            pathType: Prefix
            backend: {service: {name: api-gateway, port: {number: 8080}}}
```

ALB 443 listener rules before: priority 1 (path + host, forward) and the default 404.

## After

Added annotations (the allowed address is a placeholder in Git):

```yaml
alb.ingress.kubernetes.io/actions.allow-api-writes: '{"type":"forward","forwardConfig":{"targetGroups":[{"serviceName":"api-gateway","servicePort":"8080"}]}}'
alb.ingress.kubernetes.io/conditions.allow-api-writes: '[{"field":"source-ip","sourceIpConfig":{"values":["REPLACE_WITH_WRITE_ALLOW_CIDR"]}}]'
alb.ingress.kubernetes.io/actions.deny-api-writes: '{"type":"fixed-response","fixedResponseConfig":{"contentType":"text/plain","statusCode":"403","messageBody":"Write requests are not allowed from this address"}}'
alb.ingress.kubernetes.io/conditions.deny-api-writes: '[{"field":"http-request-method","httpRequestMethodConfig":{"Values":["POST","PUT","PATCH","DELETE"]}}]'
```

Two new path rules, ahead of the existing host rule:

```yaml
rules:
  - http:
      paths:
        - {path: "/api*", pathType: ImplementationSpecific, backend: {service: {name: allow-api-writes, port: {name: use-annotation}}}}
        - {path: "/api*", pathType: ImplementationSpecific, backend: {service: {name: deny-api-writes,  port: {name: use-annotation}}}}
  - host: petclinic-dev.godlonlabs.com.ng   # unchanged
```

Unchanged: certificate, SSL policy, `ssl-redirect`, listen ports, health check settings and security groups.

Renderer (`scripts/render-ingress.sh`) now takes the allowed address from `--write-cidr`, `INGRESS_WRITE_ALLOW_CIDR` or the git-ignored file `k8s/base/ingress/write-allow-cidr.local`. It accepts only a single valid IPv4 `/32` and refuses to render otherwise.

### Live ALB rules after apply (applied 21:28 UTC)

```
prio 1 | path-pattern=/api* AND source-ip=<allowed-ip>/32                  -> forward
prio 2 | http-request-method=POST,PUT,PATCH,DELETE AND path-pattern=/api*  -> fixed-response 403
prio 3 | path-pattern=/* AND host-header=petclinic-dev.godlonlabs.com.ng    -> forward
default |                                                                  -> fixed-response 404
```

The allow rule sits before the deny rule. ALB conditions cannot be negated, so this order is what makes the allowlist work. Each rule stays within the 5-condition-value limit.

## Verification (2026-12-02, via `https://petclinic-dev.godlonlabs.com.ng`)

Dry runs: `kubectl apply --dry-run=client` and `--dry-run=server` both succeeded before the apply.

**Allowed source (workstation, IP re-checked as unchanged):**

| Request | Result |
|---|---|
| GET `/`, `/api/customer/owners`, `/api/vet/vets`, `/actuator/health` | 200 |
| POST `/api/customer/owners` with malformed JSON (cannot create data) | 400, reached the application |
| POST `/api` with malformed body | 404, not 403, so it passed the ALB restriction |

**Unauthorised source:** a pod in the cluster. Its egress IP, checked from inside the pod, differs from the workstation IP, so it is an independent source.

| Request | Result |
|---|---|
| POST, PUT, PATCH, DELETE `/api/customer/owners` | 403 |
| POST `/api`, `/api/` | 403 |
| POST `/api/visit/owners/1/pets/1/visits`, POST `/api/genai/chatclient` | 403 |
| GET `/`, `/api/customer/owners`, `/api/vet/vets`, `/actuator/health` | 200 |

Denial body: `Write requests are not allowed from this address`.

**Platform state after the change:**
- ALB target group: 1 target, `healthy`.
- Argo CD: all 7 applications (admin-server, api-gateway, config-server, customers-service, discovery-server, vets-service, visits-service) Synced/Healthy.

## Residual risk

- An IP allowlist is not user authentication. Anything behind the allowed address, such as a shared NAT or an attacker on the same network, can still write.
- The allowed address is the workstation's current ISP address and can change. If it does, write requests from the workstation return 403 until the file is updated and the ingress is re-rendered and applied.
- Reads stay public by design. This includes `/actuator/*` on the gateway (MED-001) and `/actuator/prometheus`, which are not addressed by this change.
- The unauthorised-source test ran from inside AWS (a pod), not from an arbitrary internet host. It exercises the same ALB rule, since the source IP is not the allowed one.
- Requests carrying `X-HTTP-Method-Override` are not relevant: the gateway does not enable that filter, but this was not separately tested.
- Rollback: re-apply the previous ingress (`git show HEAD~1:k8s/base/ingress/ingress.yaml`, rendered with the same script).
