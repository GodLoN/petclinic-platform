# Portfolio and Interview Preparation

**Last Updated:** 2026-12-02
**Purpose:** Resume bullets, a project narrative and interview answers for the Petclinic EKS platform, written only from what the repository and its audit records show. Every figure below comes from a linked document. Where something is unverified or not done, this page says so.

## Contents

1. [How to describe this project](#1-how-to-describe-this-project)
2. [Resume bullets](#2-resume-bullets)
3. [Project narrative](#3-project-narrative)
4. [Interview answers](#4-interview-answers)
5. [AI-assisted engineering, honestly](#5-ai-assisted-engineering-honestly)
6. [Claims to avoid](#6-claims-to-avoid)

## 1. How to describe this project

This is a **hands-on learning project** built as an individual final project for a DevOps micro-internship. It is **not professional employment** and **not a production deployment**. It ran in one personal AWS account, in a dev environment, with no real users. Prod is prepared and reviewed but was never deployed. Put it under "Projects", not "Experience".

State status exactly: seven of eight services are deployed in dev (GenAI is pending credentials); eight ARM64 images were built, scanned and pushed.

## 2. Resume bullets

**Spring Petclinic — AWS EKS Platform Engineering Project** *(hands-on project, dev environment, not a production deployment)*

1. Provisioned a dev AWS platform with Terraform modules (VPC, EKS on ARM64 Graviton nodes, ECR, RDS MySQL, Route 53/ACM, Secrets Manager) using S3 remote state with DynamoDB locking, separate state keys per environment and saved plans applied only after review.
2. Built a GitHub Actions pipeline that authenticates to AWS with OIDC (no stored AWS keys), builds `linux/arm64` images with Buildx/QEMU, runs tests and a Trivy scan that fails on CRITICAL findings, and pushes commit-SHA-tagged images to ECR for eight services; a second workflow commits the new tag to Git so CI never deploys directly.
3. Packaged seven deployed services (of eight) with one generic Helm chart and adopted them into Argo CD (auto-sync with prune and self-heal in dev), then verified the GitOps loop: a Git change reached the cluster in about four minutes and a revert did the same.
4. Secured database access end to end: External Secrets Operator syncs RDS credentials from Secrets Manager into Kubernetes using an IRSA role, and the services connect to RDS with `sslMode=VERIFY_IDENTITY` against a pinned CA bundle imported by an init container.
5. Deployed Prometheus, Alertmanager, Grafana, Loki, Fluent Bit and Zipkin in the cluster, confirmed 14 healthy Prometheus targets and end-to-end traces across the gateway and a domain service, and diagnosed and fixed a self-inflicted crash loop caused by a mis-named Micrometer histogram environment variable.
6. Ran a documented security audit (baseline Critical 0, High 1, Medium 6, Low 16), remediated the High finding by restricting public write methods at the ALB by source IP and re-tested it live (re-audit Critical 0, High 0, Medium 6, Low 16), while recording that this is a network control rather than authentication; also reviewed prod configuration and listed ten deployment blockers.

Optional seventh line if space allows: *Demonstrated Karpenter node provisioning and consolidation and an HPA using isolated, bounded test workloads on Kubernetes 1.37, without enabling application autoscaling or Spot.*

Not included on purpose: cost savings, uptime or availability figures, performance gains, Jira automation, or completed prod/GenAI deployment. None were measured or built.

## 3. Project narrative

I come from an identity and access background, and this project let me apply that mindset to cloud delivery. Almost every design decision in it is an identity question: who or what is allowed to do what, with which credential, for how long. CI gets a short-lived role through OIDC instead of a stored key. Pods get AWS access through IRSA roles scoped to one service account. Secrets live in Secrets Manager and reach pods through a controller, not through Git. Database traffic is encrypted and the server identity is verified. Argo CD, not the CI pipeline, holds the right to change the cluster.

The security work taught the sharpest lesson. The audit's one High finding was that anyone on the internet could write data through the public API, because the application has no authentication. I closed it with an ALB rule restricting write methods by source IP, tested it live from allowed and non-allowed sources, and then wrote down plainly that this is a network restriction, not user authentication. An identity engineer should not call an IP allowlist "authentication", and the documents do not.

I also learned from my own mistake: a one-word error in an environment variable took four services down in dev for about 20 minutes. Debugging it, and changing how I review generated configuration, is as useful to me as anything that worked first time.

*(Add one or two sentences here about your specific IAM or identity experience, such as the systems or standards you worked with. They are not recorded in this repository, so none are stated.)*

## 4. Interview answers

Each answer is about 30 to 60 seconds spoken. Follow-up sources are in brackets.

### 1. How do you keep dev and prod state separate?

Each environment has its own root module and its own state object, `petclinic/dev/terraform.tfstate` and `petclinic/prod/terraform.tfstate`, in S3 with DynamoDB locking and encryption. A plan or apply in one cannot read, overwrite or lock the other. I am careful to call that separation, not isolation: both share one bucket, one lock table and one AWS account, so anyone who can write the bucket can write both, and prod reads dev's hosted zone by lookup. Real isolation would use separate accounts. [`docs/production-readiness-review.md`, Q1]

### 2. How is CI separated from CD?

GitHub Actions builds, tests, scans and pushes images, then triggers a workflow in the platform repository that commits the new image tag to Git. It never runs `kubectl` or `helm`. Argo CD watches Git and applies the change. That means the pipeline's AWS role only needs ECR push, the cluster credentials never leave the cluster, and every deployment is a reviewable commit that can be reverted. [`docs/ci-guide.md`]

### 3. OIDC or IRSA: what is the difference and where did you use each?

Both exchange a short-lived signed token for AWS credentials through `AssumeRoleWithWebIdentity`, but they trust different issuers. GitHub's OIDC provider authenticates the CI workflow, and the role's trust policy pins the repository and branch. In the cluster, the EKS OIDC provider issues service account tokens, and IRSA roles trust one specific namespace and service account. I used OIDC for the image pipeline and IRSA for External Secrets Operator, the EBS CSI driver and Karpenter. The shared lesson is to scope the trust condition tightly, with `StringEquals` on subject and audience. A real gotcha I hit: GitHub's subject for this fork includes numeric IDs, so the trust condition had to match that form. [`docs/ci-guide.md`, `docs/scaling-guide.md`]

### 4. Who owns what: Helm or Argo CD?

Helm is the packaging: one generic chart with per-service and per-environment values. Argo CD is the owner of the running objects. Once I handed the seven dev services over, I stopped running `helm upgrade`, `rollback` or `uninstall` on them, because they would fight Argo's reconciliation. The Helm release records are retained but unused. Rollback is a Git revert followed by a sync. [`docs/argocd-guide.md`]

### 5. How do you handle database TLS and secrets?

The RDS credentials are generated in Terraform into Secrets Manager. External Secrets Operator syncs them every hour into a Kubernetes Secret through an IRSA role, and the pods read them with `secretKeyRef`. Nothing secret is in Git. For transport, the services use `sslMode=VERIFY_IDENTITY` with the system trust store disabled, and an init container builds a truststore from the regional RDS CA bundle. So the connection fails if the server certificate is not one that AWS issued for that host. Known gap: three services use the RDS master account, which is an open Medium finding (MED-004). [`docs/kubernetes-deployment.md`, `docs/secret-rotation.md`]

### 6. What does your observability cover?

Metrics, logs, traces and alerts. Prometheus scrapes the four Micrometer-enabled services, the kubelet's cAdvisor and kube-state-metrics, and had 14 healthy targets at activation. Fluent Bit ships logs to Loki with namespace, pod, container and service labels. Zipkin received traces for the `/api/` requests that spanned the gateway and a domain service. Five Prometheus rules and two Loki rules feed Alertmanager. Limits: Zipkin is in-memory, and a test alert was sent and not reported as failed, but I did not confirm it arrived in a mailbox, so I do not claim email delivery works. [`docs/observability-guide.md`]

### 7. What did you do about scaling?

I installed Metrics Server and Karpenter and proved the mechanisms with isolated test workloads. Karpenter launched two nodes for pending pods, with nodes Ready about 31 to 33 seconds after the pods were created, then consolidated and terminated them after the load was removed. A separate HPA scaled a test deployment from one to three replicas. I did not enable autoscaling for the real services and did not enable Spot, and five managed nodes remain the baseline. I also found headroom was thin, with node memory at 66 to 104% of allocatable, which I recorded rather than hid. [`docs/scaling-guide.md`, section 9]

### 8. Tell me about a security finding you remediated.

The baseline audit's High was that public POST, PUT, PATCH and DELETE reached the API, so anyone could change data. I mapped every write route, then added ALB listener rules: allow the operator's /32, deny write methods on `/api*` with a 403, and forward the rest. I tested from an allowed source and from a pod outside the allowlist, plus encoded and normalised path variants to look for a bypass, and could not reproduce one. The re-audit went from High 1 to High 0. What I say next matters most: this is not authentication. Anyone behind the allowed address can still write, there is no per-user audit trail, and reads including metrics stay public. [`docs/security/HIGH-001-remediation.md`, `docs/security/audit-after.md`]

### 9. What would stop you from going to production tomorrow?

Ten documented blockers. The main ones: no prod images or CI role, no prod cluster registered in Argo CD (the prod Applications point at the same cluster as dev), a database schema that nothing creates in a fresh prod RDS, dev-only install scripts and ingress, and GenAI needing a real key. Beyond the blockers: real user authentication, single-AZ RDS, enforced NetworkPolicy, separate accounts for dev and prod, and the six open Medium findings. I reviewed this configuration without deploying it, so I know it renders, not that it runs. [`docs/production-readiness-review.md`]

### 10. Describe an incident and what you learned.

During observability activation I enabled HTTP latency histograms through an environment variable. I used `..._PERCENTILES_HISTOGRAM_...` when Spring Boot's relaxed binding needs `..._PERCENTILESHISTOGRAM_...`. Spring bound the wrong name to a `double[]` property, so api-gateway, customers, visits and vets crash-looped on startup for about 20 minutes in dev. The alerts I had just built fired for real. I found the cause, fixed the name (commit `c1689af`), and the services recovered with about 414 bucket series each. The pre-deployment checks recorded for that change were offline (manifest builds, config validators, a local Loki start), and none started a service with the new variable, which is the gap it exposed. My takeaways: rendering a manifest does not prove the app accepts the config, new configuration should be tried on one service before all four, and the incident was a good test of the alerting, not a substitute for a pre-deploy check. [`docs/observability-guide.md`, section 8]

## 5. AI-assisted engineering, honestly

I used Claude Code as a pair engineer for much of this repository: reading the backlog and specification, drafting Terraform, Helm values, scripts and documentation, and running audits. I made the decisions that changed infrastructure: what to apply, which findings to fix, which risks to accept, and what stayed out of scope. I approved saved plans before apply, entered secrets myself and kept them out of chat.

Generated changes were reviewed, tested where I could, and corrected. Examples recorded in the repository: a Karpenter discovery-tag design that Terraform would have removed again (caught at plan time, before apply); a budget filter that rendered as a literal string; install scripts that failed under `pipefail`; a first node-capacity estimate that forgot per-node DaemonSets; and an audit agent's unverified finding that I tested and did not count.

**It would be wrong to say every change was validated before deployment.** The histogram variable name reached the cluster unvalidated and caused the 20-minute dev outage described above. The honest claim is that review and testing caught many errors, some were caught only after deployment, and the habits that came out of that (small blast radius, saved plans, live verification, recording what was not tested) are the real skill. The audit reports list the tools I did not have available (Checkov, Trivy on IaC, gitleaks and others), so some checks were manual.

## 6. Claims to avoid

- Any cost savings, uptime or availability percentage, or performance improvement. None were measured.
- "Production" or "HA" for any environment. Dev is single-AZ with mostly one replica, and prod was never deployed.
- "Eight services running". Seven are deployed; GenAI is pending credentials.
- "Autoscaling enabled" or "Spot". Karpenter and the HPA were test-only, and Spot is prepared but not enabled.
- "Authenticated" or "secured API". The write restriction is a source-IP rule.
- "Alert emails work". Receipt was never confirmed.
- Any Jira integration or automation. The backlog in this repository is a Markdown file, and nothing here evidences a working Jira integration.
- "Zero vulnerabilities". The scan gate fails on CRITICAL only; HIGH findings are reported as warnings.
