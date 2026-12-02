# Scaling and Cost Controls Guide

**Last Updated:** 2026-12-02
**Status:** Activated and tested on dev on 2026-12-02 (Terraform, Metrics Server, Karpenter with the isolated test pool, HPA test). The dev budget is applied (section 10). Default pool, Spot and prod are inactive. Results: [section 9](#9-activation-record).

**Purpose:** Metrics Server, Karpenter node autoscaling, a bounded HPA test and monthly budget alerts for the dev cluster (PETPLAT-72 to 75), with a safe, bounded verification plan.

## Table of Contents

1. [What exists and what is added](#1-what-exists-and-what-is-added)
2. [Metrics Server](#2-metrics-server)
3. [Karpenter](#3-karpenter)
4. [HPA](#4-hpa)
5. [Budgets](#5-budgets)
6. [Activation and verification sequence](#6-activation-and-verification-sequence)
7. [Cleanup and rollback](#7-cleanup-and-rollback)
8. [Known limits and open items](#8-known-limits-and-open-items)
9. [Activation record](#9-activation-record)
10. [Dev budget record](#10-dev-budget-record)

## 1. What exists and what is added

Inspected 2026-12-02 before writing anything:

| Item | Finding |
|------|---------|
| Nodes | 5 managed t4g.small (`petclinic-dev-nodes`, min 2 / max 5 / desired 5), AMI `amazon-eks-node-al2023-arm64-standard-1.37-v20261112` |
| Capacity (requests) | CPU 2728m of 9650m (28%), memory 4244Mi of 6824Mi (62%), pods 45 of 55. Free memory per node 332 to 716Mi; two nodes have one pod slot left |
| Metrics API | Absent (`kubectl top` fails) |
| HPA objects | None in the cluster. Dev has `autoscaling.enabled: false`. Prod values enable HPA for api-gateway (2 to 6) and customers-service (2 to 4) only |
| Karpenter | No module, no CRDs, no queue |
| Budgets | One existing, `Identity-Lab-Monthly-Cost` (25 USD, unrelated). No petclinic budget, so none is duplicated |
| Cost allocation tags | `Environment` and `Project` exist as user-defined tags with status **Inactive** |
| Kubelet serving certs | `serverTLSBootstrap: true` on the nodes |

| Added | Path |
|-------|------|
| Karpenter AWS resources | `terraform/modules/karpenter/` (wired into `environments/dev` and `environments/prod`) |
| Budgets | `terraform/modules/budgets/` (wired into dev and prod) |
| Metrics Server | `k8s/base/metrics-server/`, `scripts/install-metrics-server.sh` |
| Karpenter manifests | `k8s/base/karpenter/` (values, EC2NodeClass, test pool, default pool, optional Spot copy), `scripts/install-karpenter.sh` |
| Test workloads | `k8s/base/scaling-test/` (namespace, quota, node-scale), `k8s/base/scaling-test/hpa/` |

Existing Terraform resources modified by the saved plan: **none** (27 additions, 0 changes, 0 destroys). The two subnets and the node security group only gain a tag (see the correction in section 9: the tags are now owned by the vpc module).

## 2. Metrics Server

- Version v0.9.1; its compatibility table lists 0.9.x for Kubernetes 1.34 and later. The image `registry.k8s.io/metrics-server/metrics-server:v0.9.1` has an arm64 manifest (checked).
- The upstream `components.yaml` is vendored unchanged (sha256 in `k8s/base/metrics-server/README.md`). Kustomize patches only resources: 50m/100Mi request, 200Mi limit, one replica.
- **Kubelet TLS is verified.** No `--kubelet-insecure-tls`. The nodes use TLS-bootstrapped serving certificates, and the node security group already allows node-to-node and control-plane traffic on 10250.
- If `kubectl top` shows x509 errors: run `kubectl get csr`, and approve pending `kubernetes.io/kubelet-serving` requests only after checking the node name. `--kubelet-insecure-tls` is a last resort, would have to be added to the kustomize patch, and must be recorded here as an exception.

## 3. Karpenter

Version **1.15.3** (chart `oci://public.ecr.aws/karpenter/karpenter`, CRDs from the `karpenter-crd` chart, API `karpenter.sh/v1` and `karpenter.k8s.aws/v1`).

Compatibility caveat: the v1.15.3 tag's own matrix stops at Kubernetes 1.36. The `main` branch documentation lists 1.37 as supported by "1.15.x". Treat 1.37 support as documented upstream but unproven here until the test passes.

Terraform (`terraform/modules/karpenter/`):

- **Controller IRSA role** `petclinic-dev-karpenter-role`. Trust: subject `system:serviceaccount:kube-system:karpenter`, audience `sts.amazonaws.com`, both as `StringEquals`.
- **Permissions**, derived from the official CloudFormation template for this release, in three policies. Launch, tag and terminate are limited to resources tagged for this cluster and a NodePool. `iam:PassRole` is limited to the node role and to `ec2.amazonaws.com`. The instance profile is created by Terraform, so no `iam:Create/Tag/Delete*InstanceProfile` is granted. The only IAM read actions are `iam:GetInstanceProfile` on that one profile and `iam:ListInstanceProfiles`, which the official template also grants. Describe actions are `Resource: *` because EC2 does not support narrower scoping, bounded by the region condition. No `ec2:*`, and none of the old tutorial policies (`KarpenterControllerPolicy-*`, `iam:CreateServiceLinkedRole`, and similar).
- **Node role** `petclinic-dev-karpenter-node-role` (EKS worker, CNI, ECR pull-only, SSM core), **instance profile** `petclinic-dev-karpenter-node-profile`, and an **EKS access entry** of type `EC2_LINUX` for the node role. The cluster mode is `API_AND_CONFIG_MAP`, so no aws-auth edit is needed.
- **Interruption queue** `petclinic-dev-karpenter-interruption` (SSE on, 300 s retention). Four EventBridge rules with targets: health event, Spot interruption warning, rebalance recommendation, instance state change. The queue policy allows only `events.amazonaws.com`, only `sqs:SendMessage`, and only with `aws:SourceArn` equal to those four rules. A second statement denies non-TLS access.
- **Discovery tags** `karpenter.sh/discovery=petclinic-dev` on the two public subnets and on the node security group only, set by the vpc module (`enable_karpenter_discovery = true`). The cluster, RDS and ALB groups are not tagged, so the selector cannot match them.
- Outputs: `karpenter_role_arn`, `karpenter_queue_name`, `karpenter_instance_profile_name`, plus the node role, queue ARN and discovery tag key and value.

Cluster side (`k8s/base/karpenter/`):

- **Controller** on the managed nodes (`nodeSelector eks.amazonaws.com/nodegroup=petclinic-dev-nodes`, and the chart's own affinity refuses Karpenter-created nodes). One replica, 100m/256Mi request, 512Mi limit. The managed node group's min/max/desired are not touched by anything here.
- **EC2NodeClass `default`**: AL2023 ARM64 via the pinned alias `al2023@v20261119` (the current recommended 1.37 image; the managed nodes run `v20261112`), IMDSv2 required, 20Gi encrypted gp3 root, `instanceProfile` (the current static-profile field, not the old `role`-plus-created-profile flow).
- **NodePool `scaling-test`**: tainted `petclinic.io/pool=scaling-test:NoSchedule` and labelled `petclinic.io/pool=scaling-test`. Only on-demand `t4g.small`. Limits 4 CPU and 4Gi, which is at most **two** instances. Consolidation `WhenEmptyOrUnderutilized` after 30 s, one node disrupted at a time. Nodes expire after 24 h.
- **NodePool `default`** (`nodepool-default.yaml`, applied only after the test): on-demand, arm64, `t4g.small` and `t4g.medium`, limits **8 CPU / 32Gi**, consolidation after 2 minutes, one node at a time. The limits are accepted by the API. With these two instance types the CPU limit is reached first (at most 4 medium nodes, 16Gi), so 32Gi is a ceiling that is not reachable.
- **Spot** is prepared as `k8s/base/karpenter/optional/nodepool-default-spot-override.yaml`, a full copy of the default pool that adds `spot`. It is not in any kustomization or script and is not enabled.

What the NodePool limits mean: they cap the capacity of nodes **that pool creates**. They do not include the five managed nodes, EBS volumes, snapshots, RDS, load balancers, public IPv4 addresses or data transfer, so they are **not a billing cap**.

Protecting existing workloads:

- During the test only the `scaling-test` pool exists. It is tainted, so existing pods cannot land on it. With no default pool, pending existing pods cannot trigger any provisioning.
- Karpenter only disrupts nodes it created. The five managed nodes are not candidates, so Prometheus, Loki, Grafana and the services are never evicted by consolidation.
- When the default pool is added later, pods with EBS volumes (Prometheus, Loki, Grafana) stay where their volumes are: `WaitForFirstConsumer` volumes are bound to one AZ, and Karpenter honours volume topology. A Karpenter node holding such a pod is not removed until the pod moves. Do not annotate those pods for scheduling there without a decision first.
- DaemonSet overhead on each new node: aws-node 50m, kube-proxy 100m, ebs-csi-node 30m, Fluent Bit 20m (all tolerate any taint), roughly 200m CPU and 140Mi memory. A t4g.small has about 1.93 CPU and 1.36Gi allocatable, so about 1.7 CPU and 1.2Gi are left. The test requests 5 pods of 400m/256Mi: four fit on one node (1600m, 1024Mi), so the fifth forces a second node. The 11-pod limit per node is not the constraint.

## 4. HPA

- Metrics Server availability, an HPA reporting `ScalingActive=True`, and replicas actually changing are three separate checks. Record each.
- The seven application services are singletons in dev, and dev keeps `autoscaling.enabled: false`. No HPA is added to them. Prod values already carry HPA for api-gateway and customers-service; they take effect only when prod is deployed.
- Test only: `k8s/base/scaling-test/hpa/` holds `hpa-burner` (a busy loop capped at 200m, request 100m) and an HPA (`autoscaling/v2`, CPU 50%, min 1, max 3, scale-down stabilisation 60 s). It runs in `scaling-test` on the test pool, and the namespace quota (8 pods, 3 CPU and 2Gi memory requested) bounds it. Busybox comes from `public.ecr.aws`, which avoids Docker Hub rate limits.

## 5. Budgets

- `terraform/modules/budgets/`: one monthly COST budget per environment, 100 USD, **ACTUAL** notifications at 50%, 80% and 100% (greater than), email only. Names `petclinic-dev-monthly` and `petclinic-prod-monthly`.
- Recipients come from the sensitive variable `budget_alert_emails`, set with `TF_VAR_budget_alert_emails` (see section 6). It is never in Git. With no value, no budget is planned.
- A budget **only sends notifications**. It does not stop, scale down or delete anything, and charges can exceed 100 USD. Alerts are based on billing data that lags usage by hours.
- The filter is `TagKeyValue = user:Environment$<env>`. Facts found: the `Environment` and `Project` tags are **Inactive** as cost allocation tags. Until activated, tag-filtered budgets show no spend, and activation applies to costs from that point on. Earlier months are not filtered unless a backfill is requested from AWS. Untagged costs (Route 53 and some data transfer, for example) never match the filter. Activation is an account-wide change and is **not** part of the plan. Option: `aws ce update-cost-allocation-tags-status --cost-allocation-tags-status TagKey=Environment,Status=Active TagKey=Project,Status=Active`. Alternatively set `filter_by_environment_tag = false` for an account-wide budget.
- Graviton and the free trial are not assumed to be free anywhere in this work.

## 6. Activation and verification sequence

Each step needs approval. Run from the repo root with `kubectl` pointed at `petclinic-dev`.

1. **Private input (budgets only).** In your terminal, not in chat: `export TF_VAR_budget_alert_emails='["you@example.com"]'`. Then ask for a budget plan: `cd terraform/environments/dev && terraform plan -out budgets-dev.tfplan`. Before any apply, check that the plan adds only budgets and nothing else. Expected: 1 budget.
2. **Apply Terraform:** `terraform apply scaling-dev.tfplan` (27 additions). If state changed meanwhile the plan is stale, so re-plan and compare.
3. **Metrics Server:** `./scripts/install-metrics-server.sh`. Pass criteria: APIService `v1beta1.metrics.k8s.io` Available, `kubectl top nodes` shows 5 nodes, `kubectl top pods -A` returns values.
4. **Karpenter:** `./scripts/install-karpenter.sh`. Pass criteria: controller Running on a managed node, EC2NodeClass `Ready=True`, no AccessDenied or queue errors in `kubectl -n kube-system logs deploy/karpenter`. If it reports a missing IAM permission, report it; do not widen the policy blindly.
5. **Scale-up test** (record the time at each line):
   ```bash
   kubectl apply -k k8s/base/scaling-test
   date -u +%T; kubectl -n scaling-test scale deploy/node-scale --replicas=5
   kubectl get nodeclaims -w            # NodeClaim created, Launched, Registered, Initialized
   kubectl get nodes -l petclinic.io/pool=scaling-test    # Ready
   aws ec2 describe-instances --filters Name=tag-key,Values=karpenter.sh/nodepool Name=instance-state-name,Values=pending,running --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name,LaunchTime]' --output table
   kubectl -n scaling-test get pods -o wide
   ```
   Pass: 2 NodeClaims, 2 running EC2 instances, 2 Ready nodes, 5 Running pods, and no pod outside `scaling-test` placed on those nodes other than DaemonSets. Record time to NodeClaim, to EC2 running, to node Ready and to pods Running. Record what actually happens; section 9 has the measured values.
6. **Scale-down and consolidation:** `kubectl -n scaling-test scale deploy/node-scale --replicas=0`. Watch `kubectl get nodeclaims -w`. Pass only when the EC2 instances are `shutting-down` or `terminated` (same `aws ec2 describe-instances` filter, adding `shutting-down,terminated`), not merely when the Node object disappears. Record the times.
7. **HPA test (separately):** `kubectl apply -k k8s/base/scaling-test/hpa`, then `kubectl -n scaling-test get hpa hpa-burner -w` and `kubectl -n scaling-test describe hpa hpa-burner`. Record: metrics visible (`kubectl top pods -n scaling-test`), HPA conditions `AbleToScale` and `ScalingActive`, replicas 1 to 3. This creates one new test node. Delete the HPA and burner when done.
8. **Existing workloads unchanged:** `kubectl get pods -A | grep -v Running`, `kubectl -n argocd get applications`, and 5 managed nodes Ready, compared with before.
9. **Default pool (only if requested afterwards):** `kubectl apply -f k8s/base/karpenter/nodepool-default.yaml`. It is not needed for the test.

## 7. Cleanup and rollback

```bash
kubectl delete -k k8s/base/scaling-test/hpa --ignore-not-found
kubectl delete -k k8s/base/scaling-test --ignore-not-found     # namespace scaling-test and everything in it
kubectl get nodeclaims                                          # wait until none remain
aws ec2 describe-instances --filters Name=tag-key,Values=karpenter.sh/nodepool Name=instance-state-name,Values=pending,running --query 'Reservations[].Instances[].InstanceId'
kubectl delete nodepool scaling-test                            # only after the above is empty
```

Nothing here touches the managed nodes, Argo CD or the application namespaces. Karpenter itself can stay installed (idle), or be removed with `helm uninstall karpenter karpenter-crd -n kube-system` after all NodePools are gone. Terraform resources are removed only by an approved plan; `terraform destroy` stays blocked.

## 8. Known limits and open items

- Time to provision is measured, not promised.
- Karpenter 1.15.x support for Kubernetes 1.37 comes from upstream `main` documentation. The v1.15.3 tag matrix ends at 1.36.
- The pinned AMI alias will be out of date over time. Bump it deliberately and watch drift behaviour.
- Cost: the test uses at most two t4g.small on-demand instances. Prices read from the AWS Price List on 2026-12-02 (eu-central-1): t4g.small 0.0192 USD per hour, gp3 0.0952 USD per GB-month. Two nodes with 20Gi each for one hour is about 0.04 USD plus about 0.005 USD of storage. Public IPv4 charges, data transfer and the t4g.medium price were not checked. SQS, EventBridge and the interruption queue are negligible at this volume, which has not been measured. The default pool could add up to its 8 CPU limit if workloads need it.
- Prod: the karpenter and budgets modules are wired into `environments/prod` and pass `terraform validate`, but prod has not been planned or applied, and no prod EC2NodeClass or NodePool manifests exist yet (prod needs its own `petclinic-prod` names).
- Spot, the default pool, tag activation and the email input are decisions held back for approval.
- `checkov` is not installed in this environment; the Terraform modules were not scanned.

## 9. Activation record

Times are UTC on 2026-12-02. Stage times come from object timestamps (NodeClaim conditions, pod creation, EC2 launch and termination reasons), because the machine running `kubectl` was heavily loaded and polling was coarse.

| Step | Result |
|------|--------|
| Saved plan | Re-verified before apply: 27 additions, 0 changes, 0 destroys. Apply: `27 added, 0 changed, 0 destroyed` |
| Metrics Server v0.9.1 | Rolled out; APIService `v1beta1.metrics.k8s.io` Available; `kubectl top nodes` and `top pods -A` returned data. Kubelet TLS was verified: no `--kubelet-insecure-tls` was needed, so no exception exists |
| Karpenter 1.15.3 on Kubernetes 1.37 | Controller Running on a managed node. EC2NodeClass Ready 12 s after apply. No error, AccessDenied or queue message in the controller log. Kubernetes 1.37 compatibility is now demonstrated for this scenario |
| Scale-up | 5 pods (400m/256Mi) created 18:16:42. NodeClaims +1 s, EC2 launched +3 s (both t4g.small on-demand, AMI `ami-0d295786f6d26a1e2` = v20261119, instance profile `petclinic-dev-karpenter-node-profile`), nodes registered +22 s, Ready +31 to 33 s, pods Running +32 to 43 s. 4 pods on one node, 1 on the other, both eu-central-1b. Only DaemonSets and test pods ran there |
| Consolidation | Test deployment scaled to 0. Karpenter began disrupting at 18:22:33 and 18:22:59 (consolidateAfter 30 s, one node at a time). EC2 `TerminateInstances` at 18:22:39 and 18:23:04, NodeClaims deleted 18:23:09 and 18:23:29, both instances confirmed `terminated`. The `kubectl scale` call itself took about 90 s under load, so the delay from the last pod's removal to Karpenter acting is not precisely known |
| HPA (separate check) | Metrics: `kubectl top pods` showed about 200m per burner pod. HPA first reported `<unknown>` with two `FailedGetResourceMetric` events while Metrics Server scraped the new pod (about 70 s after creation). Then `ScalingActive=True` (18:28:15), `SuccessfulRescale` to 3, and `ScalingLimited=True TooManyReplicas`, utilisation 200% against the 50% target. Replicas went 1 to 3. One new test node was needed (NodeClaim 18:27:16, Initialized 18:27:48) |
| Cleanup | Namespace `scaling-test` deleted about 18:30:25. EC2 termination of the third node began 18:31:22, 0 NodeClaims by 18:34:48, then the `scaling-test` NodePool was deleted. No Karpenter-tagged EC2 instance remained |
| Existing workloads | 5 managed nodes Ready throughout (no node deleted or resized). The Argo CD applications and monitoring stack were not modified |

Problems and observations, stated plainly:

- `install-metrics-server.sh` and `install-karpenter.sh` first refused to run: `kubectl ... | grep -q .` under `pipefail` exits on SIGPIPE. Fixed by capturing the output first.
- With Metrics Server running, node working-set memory was 66 to 104% of allocatable (two nodes above 100%). Node conditions showed no memory pressure and there were no evictions, but headroom on the managed nodes is thin. This was not changed here.
- `ebs-csi-controller` showed 5 restarts and one `ebs-csi-node` 1 restart. These are older than this work and were not investigated.
- Timings on a loaded workstation are indicative: the 31 to 33 s node-ready figure is from cluster-side timestamps, the 22 to 90 s polling gaps are not.
- Not done: budgets (waiting for the recipient), tag activation, the default pool, Spot, prod, and any Prometheus alert or dashboard for these components.

### Corrections found while planning budgets (2026-12-02)

- **Tag ownership:** the first design added the discovery tags with `aws_ec2_tag`. After apply, a plan showed the owning `aws_subnet` and `aws_security_group` resources would remove those tags again (4 in-place changes). The plan was not applied. The tags are now owned by the vpc module (`enable_karpenter_discovery`), and the three `aws_ec2_tag` resources are released with `removed { destroy = false }`, so the tags in AWS stay in place. The karpenter module now needs Terraform 1.7 or later.
- **Budget filter:** the first version rendered the filter as the literal `user:Environment${var.environment}`. It is now built with `format()` and the plan shows `user:Environment$dev`.
- The budget plan (`budgets-dev.tfplan`, git-ignored, contains the recipient) is 1 to add, 0 to change, 0 to destroy, plus the three state releases. It has not been applied.

## 10. Dev budget record

Applied 2026-12-02 after verifying the saved plan: 1 addition, 0 changes, 0 destructions, three `aws_ec2_tag` entries released with `destroy = false`, filter `user:Environment$dev`, no modification of discovery tags. Result: `Apply complete! Resources: 1 added, 0 changed, 0 destroyed.`

| Check | Result |
|-------|--------|
| Budget | `petclinic-dev-monthly`, 100 USD, MONTHLY, COST, cost filter `TagKeyValue = user:Environment$dev` |
| Alerts | ACTUAL, GREATER_THAN 50, 80 and 100 PERCENT, subscriber type EMAIL (address not recorded here) |
| Discovery tags | `karpenter.sh/discovery=petclinic-dev` on both public subnets and on `sg-0ed9cac09f3c14613`; that SG is the only security group carrying it. Now owned by the vpc module |
| Unrelated budget | `Identity-Lab-Monthly-Cost` (25 USD) unchanged |
| Cost allocation tags | `Environment` and `Project` set to Active at 19:25:46 UTC |

Coverage limits of this budget:

- **Tag-activation delay:** AWS says an activated tag can take up to about 24 hours to show in billing data. Until then the filtered budget shows no spend, so no alert can fire. This delay was not measured here.
- **No history:** activation applies from that point on. Spend before 2026-12-02 is not tagged for filtering unless a backfill is requested from AWS, which was not done.
- **Untagged cost is excluded:** the filter counts only cost carrying `Environment=dev`. Resources without tags, some data transfer, the Route 53 hosted zone and anything outside this project are not counted. EBS volumes created by the CSI driver and Karpenter instances are tagged only if their tags propagate; this was not verified.
- **Alerts only, with a lag:** a budget sends email. It does not stop, scale down or delete anything, and charges can exceed 100 USD. Billing data lags real usage by hours.
- **Delivery not tested:** budget email delivery has not been confirmed.
- **Dev only:** the prod budget is wired in `environments/prod` but not planned or applied.

Keeping the budget under Terraform: the recipient is a private input. With no value, `budget_alert_emails` defaults to an empty list and the next plan would **destroy** this budget. Save it once to a git-ignored file, which Terraform loads automatically (run from the repo root; nothing is printed):

```bash
read -r -p "Budget alert email: " e; case "$e" in ?*@?*.?*) (umask 077; printf 'budget_alert_emails = ["%s"]\n' "$e" > terraform/environments/dev/budget.auto.tfvars); echo saved;; *) echo "not saved: invalid address";; esac; unset e
```

`*.tfvars` is git-ignored, which covers `budget.auto.tfvars`. Check with `git check-ignore -v terraform/environments/dev/budget.auto.tfvars`.
