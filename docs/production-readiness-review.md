# Production Readiness Review (Section 16)

**Last Updated:** 2026-12-02
**Purpose:** Local configuration review of the prod environment against dev, with answers to the five assignment questions. Nothing was deployed or changed.

## Contents

1. [Scope and method](#scope-and-method)
2. [Q1 Terraform state](#q1-terraform-state)
3. [Q2 Replicas and HPA](#q2-replicas-and-hpa)
4. [Q3 Argo CD sync](#q3-argo-cd-sync)
5. [Q4 Deploy order (document only)](#q4-deploy-order-document-only)
6. [Deployment blockers](#deployment-blockers)
7. [Q5 Reflection](#q5-reflection)
8. [Source files](#source-files)

## Scope and method

| Item | Value |
|---|---|
| Reviewed revision | `02f6f0a2f8174e2a8e37af81dc3c1be0fb77a64f` (branch `epic-16-helm`, 2026-12-02). The local `origin/main` ref and one read-only `git ls-remote` both showed the same commit |
| Not done | No `terraform init/plan/apply`, no AWS or cluster access, no configuration change, no push. Private tfvars were not printed (only variable names were listed) |
| Rendered values | `helm template` ran locally for all eight services with `helm-values/{service}.yaml` + `helm-values/prod.yaml` and a fixture file kept outside the repo (fake registry, fake `petclinic-prod-mysql.` host, tag `fixture`). Every prod render succeeded. The table in Q2 is that output, and it matches the table in `docs/helm-guide.md` |

## Q1 Terraform state

| Environment | Key | Backend file |
|---|---|---|
| dev | `petclinic/dev/terraform.tfstate` | `terraform/environments/dev/backend.tf` |
| prod | `petclinic/prod/terraform.tfstate` | `terraform/environments/prod/backend.tf` |

The backend is in `backend.tf`, not `main.tf` (`main.tf` has no backend block). Both use the same S3 bucket (`petclinic-terraform-state-<account-id>`, passed at init with `-backend-config`), the same DynamoDB table `petclinic-terraform-locks`, region `eu-central-1` and `encrypt = true`.

Separate keys mean separate state objects and separate lock entries, so a plan or apply in one environment cannot read, overwrite or lock the other's state. That is state separation, not complete isolation: both share one bucket, one lock table and one AWS account, so anyone who can write the bucket can write both states, and prod reads dev's Route 53 zone by lookup (`create_zone = false`, "apply dev first" in `prod/main.tf`).

## Q2 Replicas and HPA

Effective prod values after resolving the chart defaults (`helm/petclinic-service/values.yaml`), the service file, `helm-values/prod.yaml` and its `perService` overrides (`petclinic.effective` in `_helpers.tpl`). Prod has no `strategy`, no affinity and no topology spread, so those are Kubernetes defaults.

| Service | Replicas (HPA off) or HPA min–max (on) | CPU target | CPU request / limit | Memory request / limit | PDB |
|---|---|---|---|---|---|
| config-server | 2 fixed | n/a | 100m / 500m | 128Mi / 512Mi | minAvailable 1 |
| discovery-server | 1 fixed (override: standalone Eureka) | n/a | 100m / 500m | 128Mi / 512Mi | none |
| api-gateway | HPA 2–6 | 70% | 128m / 500m | 256Mi / 512Mi | minAvailable 1 |
| customers-service | HPA 2–4 | 70% | 100m / 500m | 128Mi / 512Mi | minAvailable 1 |
| visits-service | HPA 2–4 | 70% | 100m / 500m | 128Mi / 512Mi | minAvailable 1 |
| vets-service | HPA 2–4 | 70% | 100m / 500m | 128Mi / 512Mi | minAvailable 1 |
| genai-service | HPA 1–3 | 70% | 100m / 500m | 128Mi / 512Mi | none |
| admin-server | 1 fixed | n/a | 100m / 500m | 128Mi / 512Mi | none |

Not every prod service has two replicas or an HPA: discovery-server and admin-server are fixed at 1, config-server is fixed at 2, and genai-service has an HPA with a minimum of 1. With the HPA on, the Deployment omits `replicas` (`deployment.yaml:13`). HPA `maxReplicas`, target (70) and PDB come from the chart defaults or `prod.yaml`; only api-gateway sets its own resources (`helm-values/api-gateway.yaml`). The 70% target is a percentage of the CPU *request*, not the limit. For api-gateway (128m request) it corresponds to 89.6m of average CPU per pod; for the services with a 100m request it corresponds to 70m. Both are well below the 500m limit.

**Highest effective CPU limit: 500m, shared by all eight services** (and by every init container). No service has a higher one, so there is no single highest. This also holds for the older Kustomize base (`k8s/base/*/deployment.yaml`).

Likely rationale (**inference**, not stated in the files): 500m is a quarter of a 2-vCPU `t4g.small` node, which stops one JVM from starving its neighbours, while requests of 100m let many pods fit on two small nodes. The files do show a cost of the cap: `docs/kubernetes-deployment.md` lists the 500m limit as a cause of slower startup than measured, and the startup probe allows about 5 minutes.

## Q3 Argo CD sync

A manual prod sync deploys the `helm/petclinic-service` chart at the Application's `targetRevision`, which is the moving branch `main` in all eight committed prod Applications, so the SHA to be deployed should be recorded and reviewed first, and the intended image must be an immutable tag or digest that exists in `petclinic-prod/{service}` and is set under `perService.{service}.image` in `helm-values/prod.yaml` (none is set today, so the chart refuses to render). The committed destination is `https://kubernetes.default.svc` in `petclinic-prod`, which is the cluster Argo CD itself runs in (currently the dev cluster), so a real prod cluster needs its own Argo CD or a registered cluster plus an edited destination and AppProject. Before syncing, `argocd app diff` should show a first sync of pure creates (Deployment, Service, ConfigMap, ServiceAccount, HPA, PDB) and later syncs only the intended change, and prune never happens unless the sync is run with `--prune` (`PruneLast=true` only moves deletions to the end), so any "to be pruned" entry means a workload would be deleted. The prerequisites (namespace, secrets, RDS CA, database schema, Metrics Server) must exist first; expect OutOfSync/Missing before the first sync and Synced/Healthy with every pod Ready and 0 restarts afterwards.

## Q4 Deploy order (document only)

Hypothetical. Nothing here has been run or approved. Commands run from the repo root unless a directory is given.

| # | Step | Commands | Gate |
|---|---|---|---|
| 1 | Backend and private inputs | State bucket and table already exist (shared with dev). In `terraform/environments/prod/terraform.tfvars` (git-ignored) add `eks_public_access_cidrs` (your /32; it has no default and is not currently set). Optional `budget.auto.tfvars` for alert emails | `git check-ignore -v terraform/environments/prod/terraform.tfvars` prints a rule; no value printed or committed |
| 2 | Init, plan, review, apply | `cd terraform/environments/prod && terraform init -backend-config="bucket=petclinic-terraform-state-<account-id>"`, `terraform fmt -check -recursive && terraform validate`, `terraform plan -out prod.tfplan`, then `terraform apply prod.tfplan` | Plan is creates only, zero destroys; RDS single-AZ, 30-day backups, deletion protection; ECR immutable; saved plan is the one applied. Dev must already be applied (hosted zone) |
| 3 | Outputs and context | `terraform output -raw eks_kubeconfig_command` and run it, then `kubectl config current-context` | Context is the prod cluster (`petclinic-prod`), not dev; `kubectl get nodes` shows 2 Ready nodes |
| 4 | Namespace and cluster prerequisites | `kubectl apply -f k8s/base/namespaces/petclinic-prod.yaml`; `./scripts/install-lb-controller.sh --env prod --execute`; `./scripts/install-eso.sh --env prod --execute`; RDS CA ConfigMap `kubectl -n petclinic-prod apply -k k8s/base/rds-ca`; Metrics Server (no prod-capable script, see blockers) | Namespace has the Pod Security labels; controllers Ready; ConfigMap name equals `rdsCa.configMapName` in `prod.yaml`; `kubectl top nodes` works |
| 5 | Images | `./scripts/build-push-images.sh --env prod --tag <git-sha> --dry-run`, then without `--dry-run` (arm64) | `aws ecr describe-images` lists each tag in `petclinic-prod/{service}`. Then a reviewed commit sets the tags under `perService` in `helm-values/prod.yaml` |
| 6 | Database and secrets | Create the prod schema and seed data (see blockers: SQL init is `never` in the charts). Prod ExternalSecrets and ClusterSecretStore for `petclinic-prod` | `petclinic-db-credentials` Ready in `petclinic-prod`; schema created in the order customers, vets, visits |
| 7 | Register the prod cluster | Option A: install Argo CD in the prod cluster. Option B: `argocd cluster add <prod-context> --name petclinic-prod`, then change `destination.server` in the prod Applications and `destinations` in `k8s/argocd/projects/petclinic-prod.yaml` through a reviewed commit | `argocd cluster list` shows the prod cluster; the AppProject allows only that server and `petclinic-prod`. As committed neither exists, and the in-cluster destination is not a second cluster |
| 8 | Render Applications | `./scripts/render-argocd-apps.sh --env prod` (reads prod `ecr_repository_urls` and `rds_endpoint`, writes git-ignored `k8s/.rendered/argocd/prod/`, applies nothing, leaves genai out). `kubectl apply -f k8s/argocd/projects/petclinic-prod.yaml`, then apply the rendered Applications one at a time | Rendered files contain `image.registry` and `database.host` parameters and no `automated` block |
| 9 | Manual sync in order | For each of config-server, discovery-server, then customers-service, visits-service, vets-service, admin-server, api-gateway: `argocd app diff $S-prod`, `argocd app sync $S-prod`, `argocd app wait $S-prod --sync --health --timeout 600` | Each is Synced/Healthy, pods Ready, 0 restarts, no OOM or Pending pods before the next one. Config first, Discovery second, as the init containers wait on them |
| 10 | Verify | `kubectl -n petclinic-prod get deploy,hpa,pdb,pods,endpoints`; ALB target health and certificate `ISSUED` for `petclinic.<domain>`; `curl` the homepage, owners and vets reads; observability targets (`k8s/base/observability/overlays/prod`) | HPAs show real CPU values (not `<unknown>`); Eureka lists the services; reads return 200 |
| 11 | Rollback | Reviewed `git revert` of the tag or config commit, merged to `main`, then `argocd app diff` and a manual `argocd app sync` for that service | Previous image runs again. Do not use `helm rollback`, and do not apply `k8s/overlays/prod` or other Kustomize directories over Argo-managed workloads |

Git cannot undo database changes. RDS backups (30 days) and the final snapshot setting are the only data rollback in the files.

## Deployment blockers

1. **No prod images selected.** `helm-values/prod.yaml` has no `perService` image tags, so every prod render fails by design. No prod ECR images are documented, and `update-image-tags.yml` only edits `helm-values/dev.yaml` (no prod promotion path).
2. **No prod CI role.** `terraform/environments/prod/main.tf` has no `github_oidc` module, so CI cannot push to the prod ECR repositories.
3. **Missing private input.** `eks_public_access_cidrs` is required, has no default, and is not among the keys in the prod `terraform.tfvars`. `budget_alert_emails` defaults to empty, so no prod budget would be created.
4. **No prod cluster in Argo CD.** All eight prod Applications target `https://kubernetes.default.svc`, and the AppProject allows only that server. No cluster Secret or registration is committed.
5. **Scripts are dev-only or dev-bound:** `apply-secrets-config.sh` (dev only), `install-metrics-server.sh` and `install-karpenter.sh` (dev cluster and dev Terraform), `render-ingress.sh` (dev Terraform and dev host). The ExternalSecret manifests are in `petclinic-dev`; `cluster-secret-store.yaml` says the prod copy "gets the same file" but it does not exist. Without Metrics Server the prod HPAs cannot scale (`overlays/prod/hpa.yaml` says so too).
6. **No prod ingress.** `k8s/base/ingress/ingress.yaml` uses the dev host and name, and the prod Applications' whitelist does not include Ingress or ExternalSecret, so these are applied outside Argo.
7. **Database schema.** The charts set `SPRING_SQL_INIT_MODE=never` and DDL `none`, and `customers-service.yaml` says the schema "already exists". A fresh prod RDS would be empty, and no committed prod procedure creates it. Engine 8.4 compatibility is untested (`docs/technical-spec.md`).
8. **GenAI.** It needs the real OpenAI key entered manually and a Ready `openai-api-key` ExternalSecret. The render script excludes it until then, and the HPA/PDB design for it is untested.
9. **Incomplete prod components.** The prod observability overlay is "prepared, not deployed". Capacity is two `t4g.small` nodes (max 4): about 12 pods at minimum replicas plus controllers. Whether that fits the per-node pod and memory limits is **unverified** (inference).
10. **Unverified in practice.** Prod has never been rendered against real values; the dev loop covered image rollback only partially (`docs/argocd-guide.md`); MED-001 to MED-006 from `docs/security/audit-after.md` are still open.

## Q5 Reflection

The most important reliability difference actually in our files is that prod's request path (config-server, api-gateway, customers, visits, vets) runs at least two replicas with `minAvailable: 1` PDBs and an HPA, whereas dev runs one replica and accepts a short outage per rollout (`maxSurge: 0`, `maxUnavailable: 1`). It is not full high availability: discovery-server, admin-server and genai-service have no PDB, `discovery-server` and `admin-server` stay at one replica, and no affinity or topology spread makes two replicas land on different nodes. Our two-AZ subnets and nodes do not make the database highly available, because RDS is single-AZ (the module rejects `multi_az = true`); PDBs only gate voluntary evictions such as drains, so rollout availability comes from the Kubernetes default rolling update (25% surge rounds up to 1 and 25% unavailable rounds down to 0 at two replicas; a default, not set in the files), and neither separate namespaces nor separate state keys isolate prod from dev when they share a bucket, an account and, as committed, a cluster.

## Source files

- State: `terraform/environments/{dev,prod}/backend.tf`, `terraform/environments/{dev,prod}/main.tf`, `terraform/environments/prod/variables.tf`, `outputs.tf`, `terraform/modules/rds/variables.tf` (`multi_az`), `terraform/modules/eks/main.tf`
- Helm: `helm/petclinic-service/values.yaml`, `templates/{_helpers.tpl,deployment.yaml,hpa.yaml,pdb.yaml}`, `helm-values/{prod,dev}.yaml`, `helm-values/{service}.yaml` (8), `docs/helm-guide.md`
- Kustomize (legacy, not applied over Argo): `k8s/overlays/{dev,prod}/`, `k8s/components/dev-settings/`, `k8s/base/*/deployment.yaml`
- Argo CD: `k8s/argocd/applications/prod/*.yaml`, `k8s/argocd/projects/petclinic-prod.yaml`, `scripts/render-argocd-apps.sh`, `docs/argocd-guide.md`
- Other: `k8s/base/{namespaces,external-secrets,rds-ca,ingress,observability}/`, `scripts/*.sh`, `.github/workflows/update-image-tags.yml`, `docs/technical-spec.md`, `docs/kubernetes-deployment.md`, `docs/security/audit-after.md`
