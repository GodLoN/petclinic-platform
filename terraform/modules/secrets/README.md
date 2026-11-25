# Secret delivery: secrets and eso modules, ESO, ExternalSecrets

**Last Updated:** 2026-11-25

**Purpose:** Design, pinned versions, scoping and deployment sequence for delivering Secrets Manager secrets to pods (PETPLAT-33 to 37). Operational procedures: `docs/secret-rotation.md`.

## Table of Contents

1. [Status](#status)
2. [Design decisions](#design-decisions)
3. [ESO release verification](#eso-release-verification)
4. [Permission scoping](#permission-scoping)
5. [Staged deployment sequence](#staged-deployment-sequence)

## Status

Dev status as of 2026-11-25:

| Item | Status |
|------|--------|
| Terraform apply (dev) | Done: 4 added, 0 changed, 0 destroyed (OpenAI secret container, ESO policy, role, attachment) |
| ESO (chart 2.15.0) | Installed. All three pods healthy |
| `ClusterSecretStore/aws-secrets-manager` | `Valid`, Ready. This confirms the [duplicate STS audience fix](#sts-audience) |
| `ExternalSecret/petclinic-db-credentials` | `SecretSynced`, Ready |
| `scripts/verify-db-secret.sh --env dev` | `username` MATCH, `password` MATCH |
| OpenAI synchronization (PETPLAT-36) | **Pending**: no key value has been entered, and the ExternalSecret is not applied |
| Application-pod consumption | **Pending**: no service is deployed, so no pod has read `petclinic-db-credentials` |
| Prod | **Pending**: nothing applied or deployed |

Section 7 DNS delegation, certificate validation and HTTPS are also still pending (`terraform/modules/dns/README.md`).

## Design decisions

| Topic | Decision |
|-------|----------|
| RDS secret | `petclinic/{env}/rds-credentials` is reused exactly as the RDS module created it. Nothing changes its contents or the database |
| Kubernetes Secret name | `petclinic-db-credentials`, keys `username` and `password`. Departs from the spec and tutorial name `rds-credentials` |
| OpenAI secret | Terraform creates the container only (`aws_secretsmanager_secret`). No `aws_secretsmanager_secret_version` and no API key variable, so the value stays out of tfvars, plans, logs and state. The spec and tutorial pass it as a sensitive variable. This is a deliberate departure. The value is entered manually (`docs/secret-rotation.md`) |
| OpenAI ExternalSecret | Manifest exists but is excluded from `k8s/base/external-secrets/kustomization.yaml`. `scripts/apply-secrets-config.sh --with-openai` applies it only if the secret already has an `AWSCURRENT` version |
| Store | One `ClusterSecretStore` named `aws-secrets-manager`, API `external-secrets.io/v1`. `spec.conditions[].namespaces` restricts it to `petclinic-dev`, so ExternalSecrets in other namespaces cannot use it |
| Auth | The store references service account `external-secrets/external-secrets-sa` (JWT). ESO exchanges its token, with audience `sts.amazonaws.com`, for the IRSA role. The store does not set `audiences` (see [STS audience](#sts-audience)). No static credentials |
| Install method | Helm chart, not `kubectl apply` as in the backlog. Helm gives a pinned, reproducible version and installs matching CRDs |
| Namespaces | Only `k8s/base/namespaces/petclinic-{env}.yaml` for the selected environment is applied. The `external-secrets` namespace is created by Helm |
| Prod | Prod roots and role are wired. Prod manifests (namespace condition, secret names) are not written yet (pending) |

### STS audience

Do not set `serviceAccountRef.audiences` in the store. ESO v2.15.0 (`providers/v1/aws/auth/auth.go`) starts the token audiences with `sts.amazonaws.com`, or the service account's `eks.amazonaws.com/audience` annotation, and appends the manifest list. Listing `sts.amazonaws.com` again produced a two-audience token, and STS rejected it with `InvalidIdentityToken: Token audience contains more than one audience while authorized party is not present`. Removing the field fixed it. The IAM trust policy was not changed.

## ESO release verification

Checked 2026-11-25 against the upstream repository, release assets and the container registry.

| Check | Result |
|-------|--------|
| Release | `v2.15.0` published 2026-11-10 (chart `2.15.0`, `appVersion v2.15.0`). Not a pre-release. The release notes list fixes and features, with no breaking-change or Kubernetes-version notice |
| Kubernetes constraint | The chart declares `kubeVersion >= 1.19.0-0`. That is only a lower bound and does not show upstream tested 1.37. On the dev cluster (1.37), ESO ran and synced the RDS ExternalSecret (2026-11-25). Other ESO features are not exercised there |
| Served API versions | The bundled CRDs serve `v1` only for `ExternalSecret`, `ClusterSecretStore` and `SecretStore`. `v1beta1` is `served: false`. The chart can re-enable it with `crds.unsafeServeV1Beta1`, flagged for removal, which is not used. The spec's `external-secrets.io/v1beta1` examples are replaced by `v1` |
| Manifest check | The three manifests were validated against the pinned CRD schemas (`ClusterSecretStore` v1, `ExternalSecret` v1): no schema errors |
| ARM64 | `ghcr.io/external-secrets/external-secrets:v2.15.0` is a manifest list with `linux/arm64`, `linux/amd64`, `ppc64le`, `s390x`. The controller, webhook and cert-controller all use this one image, so Graviton nodes can run it |
| Rendered chart | `helm template` renders 3 Deployments, 3 service accounts and the CRDs. With `helm-values/external-secrets.yaml` every container has requests and limits and liveness and readiness probes (the chart disables liveness for the controller, webhook and cert-controller by default, so the values enable them) |

## Permission scoping

- Policy resources are the exact ARNs `module.rds.secret_arn` and `module.secrets.openai_secret_arn`. The module rejects any ARN containing `*` or `?`, so a broader pattern such as `petclinic/*` cannot be passed in.
- Actions: `secretsmanager:GetSecretValue` and `DescribeSecret` only.
- Each environment's role gets only its own environment's ARNs, so the dev role cannot read prod secrets.
- Trust: federated OIDC provider of that cluster, `sub = system:serviceaccount:external-secrets:external-secrets-sa`, `aud = sts.amazonaws.com`.
- No `kms:Decrypt` statement: the secrets use the AWS managed key `aws/secretsmanager`.
- The store's namespace condition limits which Kubernetes namespaces may reference the role's access.

## Staged deployment sequence

Steps 1 to 5 are complete in dev. Step 6 is pending. Every step needs your approval, including repeats and prod. Section 7 stage 2 items (delegation, certificate validation, controller, ingress) are separate and still pending.

1. Plan dev with a saved plan. Expect only additions: the OpenAI secret container, the ESO policy, role and attachment. No changes to the RDS secret, RDS, VPC, EKS, ECR or Route 53.
2. Apply dev. The OpenAI secret now exists, empty.
3. `./scripts/install-eso.sh --env dev` (dry run), review, then `--execute`.
4. `./scripts/apply-secrets-config.sh --env dev` (dry run), then `--execute`. This creates only `petclinic-dev`, the store and the RDS ExternalSecret.
5. `./scripts/verify-db-secret.sh --env dev` (reads the AWS value in memory to compare digests, prints only MATCH or FAIL).
6. Later, when genai-service needs a key: enter it manually, then `apply-secrets-config.sh --env dev --with-openai --execute`.
