# Cleanup guide: dev teardown (Task A8)

**Last Updated:** 2026-12-03

**Purpose:** a project-scoped, ordered procedure to remove the Petclinic dev environment while preserving the
Terraform state backend, Git repositories and evidence.

**Status:** prepared, not executed. Verified read-only on 3 December 2026. Nothing in this guide has been run.

**Contents:** 1 Decisions · 2 Verified inventory and expected plan counts · 3 Conventions · P0 Evidence gate ·
P1 Freeze CI · P2 Stop GitOps · P3 Alias-only plan · P4 Ingress and workloads · P5 Monitoring volumes ·
P6 Karpenter · P7 ECR · P8 Full destroy plan · P9 Post-destroy · P10 Verify · 11 Retained · 12 Decision record ·
13 After cleanup

Scope: the Petclinic **dev** environment in account `171452894258`, region `eu-central-1`.
Everything else in the account is out of scope and is expected to remain.

Roles: **Claude Code prepares and checks; the operator runs every destructive command** (`terraform destroy` and
`terraform apply -destroy` are blocked for Claude by `.claude/hooks/block-destroy.sh`). Each gate marked **STOP**
needs the operator's explicit go-ahead.

## 1. Decisions required before any deletion

Cleanup must not start until all four are recorded in section 12.

| # | Decision | Options and effect |
|---|---|---|
| D1 | Database | **a)** no snapshot: the module has `skip_final_snapshot = true`, so the instance and its automated backups are deleted and the data (seed data and the demonstration visit) is lost. **b)** manual snapshot first (P0b): the snapshot survives the destroy and is a retained, billable resource until deleted. |
| D2 | Hosted zone `Z03432181S8PFM8SXH62Z` | **a)** destroyed with the stack, after which the operator decides separately about the registrar delegation. **b)** retained: its one state entry is removed first with `terraform state rm`, and the registrar is untouched. The registrar delegation is never changed by this guide. |
| D3 | Budget `petclinic-dev-monthly` | **a)** destroyed with the stack. **b)** retained: its state entry is removed first with `terraform state rm`. It is not removed from state for any other reason. |
| D4 | CloudWatch log group `/aws/eks/petclinic-dev/cluster` (not Terraform-owned, no retention, about 2.8 GB stored on 3 Dec) | **a)** delete after destroy. **b)** retain unchanged. **c)** retain and set a retention period. |

Domain check done on 3 Dec: the zone holds only the apex NS and SOA, the `petclinic-dev` A record and one ACM
validation CNAME. Nothing else in AWS is served from it. Records kept at the registrar cannot be seen from AWS.

## 2. Verified inventory (3 December 2026)

Cluster context `arn:aws:eks:eu-central-1:171452894258:cluster/petclinic-dev`.

| Item | Exact value |
|---|---|
| Argo CD Applications (namespace `argocd`) | `admin-server-dev`, `api-gateway-dev`, `config-server-dev`, `customers-service-dev`, `discovery-server-dev`, `vets-service-dev`, `visits-service-dev`. No finalizers, no ownerReferences, no ApplicationSet. `genai-service-dev` was never applied. |
| Helm releases | `petclinic-dev`: the seven service releases; `kube-system`: `aws-load-balancer-controller`, `karpenter`, `karpenter-crd`; `external-secrets`: `eso` |
| Karpenter objects | EC2NodeClass `default`; no NodePool and no NodeClaim |
| PVC / PV / EBS (namespace `monitoring`) | `data-loki-0` / `pvc-e4cf4dda-f92a-4afd-be24-2f04b6976b38` / `vol-086fcb469ff3cb964` (10 Gi); `data-prometheus-0` / `pvc-36f438d2-2156-4219-b846-08ed8fd4bd9a` / `vol-007804e74b31870e1` (10 Gi); `grafana-data` / `pvc-af66129c-6b75-4808-a93d-804661665946` / `vol-0584fa2ee74b78bd7` (5 Gi). Reclaim policy `Delete`. |
| Ingress | `petclinic-dev/api-gateway`, ALB `petclinic-dev-alb` (`…/2186e4bcc7395ac2`), target group `k8s-petclini-apigatew-bb20e56b25` |
| Controller-created security group (not in Terraform) | `sg-09bca4c7b10d997df` (`k8s-traffic-petclinicdev-1c34bcde3e`) |
| VPC and Terraform security groups | `vpc-06afdb30b2f31491f`; node `sg-0ed9cac09f3c14613`, RDS `sg-017dffb7cd448c47f`, ALB `sg-0279dd081b8c394f2`, cluster `sg-022d1c53d6393a9a2` |
| RDS | `petclinic-dev-mysql` (deletion protection off) |
| Secrets Manager | `petclinic/dev/rds-credentials`, `petclinic/dev/openai-api-key` |
| SQS | `petclinic-dev-karpenter-interruption` |
| Route 53 | zone `Z03432181S8PFM8SXH62Z` (`godlonlabs.com.ng`, 4 records) |
| ECR (8 repos, `petclinic-dev/<name>`) | `config-server`, `discovery-server`, `api-gateway`, `customers-service`, `visits-service`, `vets-service`, `admin-server`, `genai-service`. Image counts: 4 each, `api-gateway` 6. |
| CI workflows | `GodLoN/spring-petclinic-microservices` `.github/workflows/build-push.yml`; `GodLoN/petclinic-platform` `.github/workflows/update-image-tags.yml`. Both active on 3 Dec. `maven-build.yml` never pushes to ECR and is left alone. |

### Terraform state (dev), exact

`terraform state list` returned **117 entries: 102 managed resources and 15 data sources.**

| Module | Managed | | Module | Managed |
|---|---|---|---|---|
| `vpc` | 22 | | `karpenter` | 24 |
| `eks` | 18 | | `lb_controller` | 3 |
| `ecr` | 16 | | `eso` | 3 |
| `rds` | 6 | | `github_oidc` | 3 |
| `dns` | 5 | | `secrets` | 1 |
| `budgets` | 1 | | **Total** | **102** |

The `dns` entries are `aws_route53_zone.this[0]`, `aws_acm_certificate.this`,
`aws_route53_record.validation["petclinic-dev.godlonlabs.com.ng"]`, `aws_acm_certificate_validation.this[0]` and
`aws_route53_record.alias[0]`. The `data.aws_lb.app[0]` read in `module.dns` is a data source and is counted in
the 15.

### Expected plan counts

| Plan | Expected `Plan:` line |
|---|---|
| Alias-only (P3) | `0 to add, 0 to change, 1 to destroy` (`module.dns.aws_route53_record.alias[0]`) |
| Full destroy (P8), D2a and D3a | `0 to add, 0 to change, 101 to destroy` |
| Full destroy, D2b or D3b (one retained) | 100 to destroy |
| Full destroy, D2b and D3b | 99 to destroy |

Any other number, any `to add` or `to change`, or any resource that is not in the inventory above is a **stop
signal**: do not apply, investigate. Do not expect every Terraform resource to carry tags; verification is by the
recorded IDs and names, not by tag filters.

## 3. Conventions

* Run each phase from the platform root, `PLATFORM_ROOT`. Terraform commands use `-chdir`, so the working
  directory never changes.
* AWS commands are pinned to the verified account and Region. The default CLI Region on the workstation is **not**
  `eu-central-1` (it was `us-east-2` on 3 Dec), so every `aws` command carries `--region "$REGION"`.
* `kubectl` and `helm` are pinned to the verified cluster context.
* Plan files are written **outside** the repository (they can contain sensitive values) to `$WORK`.
* The account ID appears here because it is already in the public submission evidence; it is not a secret.

```bash
export PLATFORM_ROOT="$HOME/spring-petclinic/petclinic-platform"
export ACCOUNT=171452894258 REGION=eu-central-1 AWS_PAGER=""
export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION
export CTX="arn:aws:eks:eu-central-1:171452894258:cluster/petclinic-dev"
export TF="$PLATFORM_ROOT/terraform/environments/dev"
export WORK="$HOME/petclinic-cleanup"; mkdir -p -m 700 "$WORK"
```

Preflight, which must pass at the start of every session:

```bash
cd "$PLATFORM_ROOT"
[ "$(aws sts get-caller-identity --region "$REGION" --query Account --output text)" = "$ACCOUNT" ] || { echo "WRONG ACCOUNT"; exit 1; }
[ "$(kubectl config current-context)" = "$CTX" ] || { echo "WRONG CLUSTER CONTEXT"; exit 1; }
```

Terraform uses the existing initialised S3 backend. Do **not** run `terraform init` with a bucket argument. If
Terraform reports that init is needed, stop and ask.

## P0. Gate: evidence preserved

1. **Submission repo** (`devops-micro-internship-pravinmishra`, branch `main`): `git status` has no modified file and
   no untracked file that the document references, and `git rev-parse HEAD` equals `git ls-remote origin refs/heads/main`.
   Verified on 3 Dec: HEAD `78b6ce4` is on `origin/main`. Fourteen untracked `s*` screenshots are not referenced by
   the document; commit them or keep them local, as the operator prefers.
2. **Platform repo:** every commit the submission cites must be on GitHub. **Not yet true on 3 Dec:** the local branch
   `epic-16-helm` is two commits ahead of `origin/main` (`e2447fe`, Section 16 review; `26c5db0`, portfolio
   documentation), and the submission cites both. Push them, and this guide once it is committed, before any
   deletion. Check with `git fetch && git log origin/main..HEAD` (it must be empty), or confirm the branch is on origin.
3. "Before" screenshots for A8-2 are taken (section 2 commands, P0a). Do not clean up the cluster before they exist.

**STOP: the operator confirms items 1 to 3.**

### P0a. Baseline (read-only)

```bash
cd "$PLATFORM_ROOT"
aws eks describe-cluster --region "$REGION" --name petclinic-dev --query 'cluster.[name,status]' --output text
aws elbv2 describe-load-balancers --region "$REGION" --names petclinic-dev-alb --query 'LoadBalancers[].[LoadBalancerName,State.Code]' --output text
aws ec2 describe-volumes --region "$REGION" --volume-ids vol-086fcb469ff3cb964 vol-007804e74b31870e1 vol-0584fa2ee74b78bd7 --query 'Volumes[].[VolumeId,Size,State]' --output text
aws rds describe-db-instances --region "$REGION" --db-instance-identifier petclinic-dev-mysql --query 'DBInstances[].[DBInstanceIdentifier,DBInstanceStatus]' --output text
aws route53 list-resource-record-sets --hosted-zone-id Z03432181S8PFM8SXH62Z --query 'ResourceRecordSets[].[Name,Type]' --output text
terraform -chdir="$TF" state list > "$WORK/state-before.txt"
wc -l < "$WORK/state-before.txt"                                   # expect 117
grep -vc '^data\.\|\.data\.' "$WORK/state-before.txt"               # expect 102
```

### P0b. Database snapshot (only if D1b)

```bash
aws rds create-db-snapshot --region "$REGION" --db-instance-identifier petclinic-dev-mysql \
  --db-snapshot-identifier petclinic-dev-mysql-manual-pre-cleanup
aws rds wait db-snapshot-available --region "$REGION" --db-snapshot-identifier petclinic-dev-mysql-manual-pre-cleanup
```
The snapshot is then a retained resource (section 11).

## P1. Freeze CI

`gh` is not installed on the workstation. In the GitHub UI, **Actions > workflow > ... > Disable workflow** for
`build-push.yml` (application fork) and `update-image-tags.yml` (platform repo). Files and history are untouched.

Verify with the public API:
```bash
for r in GodLoN/spring-petclinic-microservices GodLoN/petclinic-platform; do
  echo "== $r"
  curl -s "https://api.github.com/repos/$r/actions/workflows" \
    | python3 -I -c 'import json,sys;[print(w["path"],w["state"]) for w in json.load(sys.stdin)["workflows"]]'
done
# expect build-push.yml and update-image-tags.yml: disabled_manually
```
Re-run the "no jobs running" check (P7) immediately before emptying ECR.

## P2. Stop GitOps (seven named Applications only)

```bash
cd "$PLATFORM_ROOT"
kubectl --context "$CTX" -n argocd get applications,applicationsets
kubectl --context "$CTX" -n argocd get application admin-server-dev api-gateway-dev config-server-dev \
  customers-service-dev discovery-server-dev vets-service-dev visits-service-dev \
  -o custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers,OWNER:.metadata.ownerReferences   # all <none>
kubectl --context "$CTX" -n argocd delete application admin-server-dev api-gateway-dev config-server-dev \
  customers-service-dev discovery-server-dev vets-service-dev visits-service-dev
kubectl --context "$CTX" -n argocd get applications,applicationsets    # expect none
```
If any Application shows a finalizer, an ownerReference, or an ApplicationSet exists, **stop**: do not patch or force.
The Applications carry no resources-finalizer by design, so the workloads keep running; they are removed in P4.

## P3. Alias-only saved plan, while the ALB still exists

`module.dns` reads the live ALB with `data.aws_lb.app[0]` (name `petclinic-dev-alb`, tag `elbv2.k8s.aws/cluster`).
Once the ALB is deleted, any plan that still evaluates that data source fails, so the alias record is removed first
and later plans pass `-var alb_name=""` (which sets `create_alias` false and drops the data source from config).

```bash
cd "$PLATFORM_ROOT"
terraform -chdir="$TF" plan -destroy -target='module.dns.aws_route53_record.alias[0]' -out="$WORK/alias-destroy.plan"
terraform -chdir="$TF" show "$WORK/alias-destroy.plan"
```
Expected: `Plan: 0 to add, 0 to change, 1 to destroy`, and the only resource is
`module.dns.aws_route53_record.alias[0]`. Terraform's "-target" warning is expected.

**STOP: Claude presents the saved plan; the operator confirms and runs:**
```bash
terraform -chdir="$TF" apply "$WORK/alias-destroy.plan"
```
The public site is offline from this point (expected).

## P4. Ingress, then workloads

```bash
cd "$PLATFORM_ROOT"
kubectl --context "$CTX" -n petclinic-dev delete ingress api-gateway
# wait until the ALB is gone (LoadBalancerNotFound):
aws elbv2 describe-load-balancers --region "$REGION" --names petclinic-dev-alb
aws elbv2 describe-target-groups --region "$REGION" --names k8s-petclini-apigatew-bb20e56b25   # expect TargetGroupNotFound
aws ec2 describe-security-groups --region "$REGION" --group-ids sg-09bca4c7b10d997df           # controller SG: gone or present?
aws ec2 describe-security-group-rules --region "$REGION" --filters Name=group-id,Values=sg-0ed9cac09f3c14613 \
  --query "SecurityGroupRules[?ReferencedGroupInfo.GroupId=='sg-0279dd081b8c394f2' || ReferencedGroupInfo.GroupId=='sg-09bca4c7b10d997df']"
kubectl --context "$CTX" delete namespace petclinic-dev
```
`petclinic-dev` is this project's own namespace (seven services, ConfigMaps, ExternalSecret, Helm release secrets).

* If `sg-09bca4c7b10d997df` still exists after the ALB is gone, **stop** and present it. It may be deleted by ID
  only after confirming that it carries `elbv2.k8s.aws/cluster=petclinic-dev` and has no network interfaces.
* If node security group `sg-0ed9cac09f3c14613` still has a rule that references either group, present the rule
  IDs. Do not delete rules in bulk.

## P5. Monitoring volumes, by exact name

```bash
cd "$PLATFORM_ROOT"
kubectl --context "$CTX" -n monitoring scale statefulset/prometheus statefulset/loki --replicas=0
kubectl --context "$CTX" -n monitoring scale deployment/grafana --replicas=0
kubectl --context "$CTX" -n monitoring delete pvc data-prometheus-0 data-loki-0 grafana-data
aws ec2 describe-volumes --region "$REGION" \
  --volume-ids vol-007804e74b31870e1 vol-086fcb469ff3cb964 vol-0584fa2ee74b78bd7    # expect InvalidVolume.NotFound
kubectl --context "$CTX" get pv                                                      # the three PVs are gone
kubectl --context "$CTX" delete -k k8s/base/observability/overlays/dev               # only after the PVCs are gone
```
No namespace-wide PVC deletion. If a volume remains `available`, **stop** and present it; delete by exact ID only
after the operator confirms. Other volumes in the account are not touched and are expected to remain.

## P6. Karpenter

```bash
cd "$PLATFORM_ROOT"
kubectl --context "$CTX" get nodepool,nodeclaims                                      # expect none
aws ec2 describe-instances --region "$REGION" \
  --filters Name=tag-key,Values=karpenter.sh/nodepool Name=instance-state-name,Values=pending,running \
  --query 'Reservations[].Instances[].InstanceId'                                     # expect []
helm --kube-context "$CTX" list -n kube-system                                        # confirm: karpenter, karpenter-crd
kubectl --context "$CTX" delete ec2nodeclass default
helm --kube-context "$CTX" uninstall karpenter -n kube-system
helm --kube-context "$CTX" uninstall karpenter-crd -n kube-system
```
Both releases were verified on 3 Dec. Keep the LB controller, ESO and Argo CD; they create nothing in AWS and
disappear with the cluster.

## P7. Empty the eight dev ECR repositories

First confirm no CI job is running or queued, and that P1 is still in effect:
```bash
for r in GodLoN/spring-petclinic-microservices GodLoN/petclinic-platform; do
  for s in in_progress queued waiting requested pending; do
    n=$(curl -s "https://api.github.com/repos/$r/actions/runs?status=$s&per_page=1" \
        | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["total_count"])')
    echo "$r $s $n"; [ "$n" = 0 ] || echo "STOP: $r has $s runs"
  done
done
```
All must be `0`. Then, with pagination and failures handled explicitly:
```bash
cd "$PLATFORM_ROOT"
(
set -euo pipefail    # subshell: a failure stops this block without closing your terminal
for r in config-server discovery-server api-gateway customers-service visits-service vets-service admin-server genai-service; do
  repo="petclinic-dev/$r"
  aws ecr describe-repositories --region "$REGION" --repository-names "$repo" >/dev/null     # must exist, else stop
  prev=-1
  for pass in $(seq 1 50); do                                                               # bounded loop
    ids=$(aws ecr list-images --region "$REGION" --repository-name "$repo" --max-items 100 --query 'imageIds' --output json)
    n=$(printf '%s' "$ids" | python3 -I -c 'import json,sys;print(len(json.load(sys.stdin)))')
    [ "$n" = 0 ] && break
    [ "$n" = "$prev" ] && { echo "STOP: no progress in $repo ($n images)"; exit 1; }   # require progress each pass
    prev=$n
    out=$(aws ecr batch-delete-image --region "$REGION" --repository-name "$repo" --image-ids "$ids" --output json)
    # Images are manifest lists: children deleted in the same batch as their parent fail with
    # ImageReferencedByManifestList and are removed on the next pass. Any other failure code stops the loop.
    printf '%s' "$out" | python3 -I -c '
import json,sys
bad=[x for x in json.load(sys.stdin)["failures"] if x["failureCode"]!="ImageReferencedByManifestList"]
if bad: print("UNEXPECTED failure:",bad); sys.exit(1)'
  done
  [ "$(aws ecr list-images --region "$REGION" --repository-name "$repo" --query 'length(imageIds)' --output text)" = "0" ] \
    || { echo "STOP: $repo is not empty after 50 passes"; exit 1; }
  echo "$repo: empty"
done
)
```
Only these eight names are touched. The repositories are left for Terraform to destroy.

## P8. Full destroy plan

```bash
cd "$PLATFORM_ROOT"
# Only for D2b / D3b, each as a recorded decision (section 12), never for convenience:
#   terraform -chdir="$TF" state rm 'module.dns.aws_route53_zone.this[0]'
#   terraform -chdir="$TF" state rm 'module.budgets.aws_budgets_budget.monthly[0]'
terraform -chdir="$TF" plan -destroy -var alb_name="" -out="$WORK/destroy-dev.plan"
terraform -chdir="$TF" show "$WORK/destroy-dev.plan" | grep -E '^(Plan:|  # .* will be destroyed)'
```
Expected: the `Plan:` line in section 2 for the chosen decisions, every resource within the inventory, and no `prod`
resource. Both the plan and apply carry the same `alb_name` override because it is baked into the saved plan.

**STOP: Claude presents the full saved plan; the operator confirms and runs:**
```bash
terraform -chdir="$TF" apply "$WORK/destroy-dev.plan"
```
If the apply fails midway, do not retry blindly: re-run `terraform plan -destroy` (same `-var`) and compare.

## P9. Post-destroy steps

```bash
cd "$PLATFORM_ROOT"
# D4a only: delete the EKS control-plane log group
aws logs delete-log-group --region "$REGION" --log-group-name /aws/eks/petclinic-dev/cluster
# D4c only: keep it but cap retention (for example 30 days)
aws logs put-retention-policy --region "$REGION" --log-group-name /aws/eks/petclinic-dev/cluster --retention-in-days 30
```
The Secrets Manager secrets stay in their normal recovery window. **Do not** use `--force-delete-without-recovery`.
Registrar delegation is not changed by this guide.

## P10. Verify, by recorded IDs and names

```bash
cd "$PLATFORM_ROOT"
terraform -chdir="$TF" state list                                   # expect empty (minus any D2b/D3b entries removed by state rm)
aws eks describe-cluster --region "$REGION" --name petclinic-dev    # ResourceNotFoundException
aws ec2 describe-vpcs --region "$REGION" --vpc-ids vpc-06afdb30b2f31491f                                          # InvalidVpcID.NotFound
aws ec2 describe-security-groups --region "$REGION" --group-ids sg-0ed9cac09f3c14613 sg-017dffb7cd448c47f sg-0279dd081b8c394f2 sg-022d1c53d6393a9a2 sg-09bca4c7b10d997df   # NotFound
aws ec2 describe-volumes --region "$REGION" --volume-ids vol-086fcb469ff3cb964 vol-007804e74b31870e1 vol-0584fa2ee74b78bd7   # NotFound
aws elbv2 describe-load-balancers --region "$REGION" --names petclinic-dev-alb                                      # LoadBalancerNotFound
aws rds describe-db-instances --region "$REGION" --db-instance-identifier petclinic-dev-mysql                       # DBInstanceNotFound
for r in config-server discovery-server api-gateway customers-service visits-service vets-service admin-server genai-service; do
  aws ecr describe-repositories --region "$REGION" --repository-names petclinic-dev/$r 2>&1 | grep -q RepositoryNotFound && echo "$r gone"
done
aws sqs get-queue-url --region "$REGION" --queue-name petclinic-dev-karpenter-interruption                          # NonExistentQueue
aws route53 list-hosted-zones-by-name --dns-name godlonlabs.com.ng --query 'HostedZones[].Id'                        # [] (D2a) or the zone (D2b)
aws secretsmanager describe-secret --region "$REGION" --secret-id petclinic/dev/rds-credentials --query DeletedDate  # set: scheduled for deletion
aws secretsmanager describe-secret --region "$REGION" --secret-id petclinic/dev/openai-api-key --query DeletedDate   # set
aws logs describe-log-groups --region "$REGION" --log-group-name-prefix /aws/eks/petclinic-dev                       # per D4
```
Take the "after" screenshots (A8-1 and A8-2) from these. Unrelated resources in the account are expected to remain
and are not part of the check. Do not claim "no resources remain" unless this list is clean.

## 11. Retained after cleanup (exact)

* **Terraform state backend:** the S3 bucket named in the existing backend initialisation and DynamoDB table
  `petclinic-terraform-locks`. The object `petclinic/dev/terraform.tfstate` remains (empty state, with its versions).
  The bucket also holds the (unused) `prod` key. Neither is touched.
* **Git repositories and evidence:** `GodLoN/petclinic-platform`, `GodLoN/spring-petclinic-microservices`, the
  submission repository, workflow files (disabled), screenshots, the published blog and the LinkedIn post, and the
  local plan, `terraform.tfvars` and `budget.auto.tfvars` files.
* **Secrets Manager:** `petclinic/dev/rds-credentials` and `petclinic/dev/openai-api-key`, in the normal
  recovery window until it expires.
* **By decision:** the hosted zone (D2b), the budget (D3b), the RDS manual snapshot (D1b), the log group (D4b or D4c).

Billable resource **types** that remain: S3 storage and requests, the DynamoDB table, CloudWatch Logs storage (if
the log group is kept), Route 53 hosted zone (D2b), RDS snapshot storage (D1b), and Secrets Manager secrets during
the recovery window (billing treatment there not verified). No cost totals are claimed.

## 12. Decision record (complete before P2)

| Decision | Choice | Confirmed by / date |
|---|---|---|
| D1 database | **a)** no final snapshot; data deleted | Operator, 3 Dec 2026 |
| D2 hosted zone | **b)** retained (`Z03432181S8PFM8SXH62Z`). Terraform ownership was **relinquished**: `terraform state rm 'module.dns.aws_route53_zone.this[0]'` after `terraform state pull` to a mode-600 backup. The zone remains in AWS unmanaged (its tags still say `ManagedBy=terraform`); re-adopt with `terraform import 'module.dns.aws_route53_zone.this[0]' Z03432181S8PFM8SXH62Z`. The ACM validation CNAME was still destroyed. Full destroy therefore planned 100 resources, not 101. Registrar untouched. | Operator, 3 Dec 2026 |
| D3 budget | **a)** destroyed with the stack | Operator, 3 Dec 2026 |
| D4 log group | **a)** deleted after destroy | Operator, 3 Dec 2026 |
| P0 evidence pushed | Platform branch `epic-16-helm` pushed at `0b61d90`; submission `main` equal to `origin/main` | Verified 3 Dec 2026 |

## 13. After cleanup

Update A8 in the submission with only the commands actually run, the screenshots taken and the retained resources
from section 11. Do not describe the environment as fully removed while any retained billable resource exists.
