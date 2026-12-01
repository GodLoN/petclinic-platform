# CI guide

**Last Updated:** 2026-12-01

**Purpose:** Set up, verify and roll back the GitHub Actions image pipeline for the **dev** environment. Stories PETPLAT-49, 50, 52, 53, 54, 87 and 105.

## Table of Contents

1. [Status](#status)
2. [How it works](#how-it-works)
3. [Procedure: activate CI](#procedure-activate-ci)
4. [Procedure: verify a run](#procedure-verify-a-run)
5. [Procedure: handle a scan failure](#procedure-handle-a-scan-failure)
6. [Failures and re-runs](#failures-and-re-runs)
7. [Procedure: roll back an image](#procedure-roll-back-an-image)

## Status

**Verified end to end for dev on 2026-12-01**, on the second attempt of run 46645429355. Nothing was deployed. **ArgoCD is not installed**, so a tag committed by CI changes Git only. Rollback, the scan-exception procedure and a partial (single-service) build are **not tested**.

| Item | Result on 2026-12-01 |
|------|----------------------|
| OIDC provider and role | Applied from the saved plan: 3 added, 0 changed, 0 destroyed. Trust and ECR push policy read back from AWS |
| Platform workflow | Published to `main` at `62661a0` |
| [Run 46629449488](https://github.com/GodLoN/spring-petclinic-microservices/actions/runs/46629449488), `fe15590` | **Failed.** Six services stopped at the CRITICAL gate. `admin-server` and `genai-service`: Maven Central returned HTTP 429 for the Maven 3.9.8 download |
| Dependency fix, `347f2d7` | Spring Boot 4.0.1 to 4.0.10, Spring Cloud 2025.1.0 to 2025.1.5. The gate is unchanged and no exception was added |
| [Run 46645429355](https://github.com/GodLoN/spring-petclinic-microservices/actions/runs/46645429355), `347f2d7` | **Failed.** Seven services built, tested, scanned (0 CRITICAL), logged in with OIDC and pushed `linux/arm64` images tagged `347f2d7` |
| `admin-server` | Same HTTP 429, before the build started. No image |
| Attempt 2, failed jobs only | `admin-server` passed: 0 CRITICAL, OIDC login, `linux/arm64` image `347f2d7`. The seven successful jobs were not rebuilt |
| Dispatch | Sent automatically for all eight services |
| [Update image tags run 46648380293](https://github.com/GodLoN/petclinic-platform/actions/runs/46648380293) | Passed. Commit `7479428` changed only `helm-values/dev.yaml`: eight digests replaced by tag `347f2d7` |
| Known risk | The Maven wrapper download is not cached, so an HTTP 429 can fail a job again. **Re-run failed jobs** recovered it here |

## How it works

| Step | Where | What happens |
|------|-------|--------------|
| 1 | Application fork, `.github/workflows/build-push.yml` | A push to `main` selects changed services. `pom.xml`, `mvnw`, `.mvn/`, `docker/Dockerfile`, `.trivyignore` or the workflow itself selects all eight. No match: nothing is built and the run succeeds |
| 2 | Same, one job per service | `./mvnw -pl spring-petclinic-{service} verify` on JDK 17, then a `linux/arm64` image with Buildx and QEMU |
| 3 | Same | Trivy scans the image and uploads `trivy-{service}` (HIGH and CRITICAL, JSON). A CRITICAL finding fails the job. HIGH only warns |
| 4 | Same | OIDC login, then push `petclinic-dev/{service}:{7-character commit SHA}` |
| 5 | Same, after **all** selected jobs succeed | `repository_dispatch` `app-image-built`, payload `{"sha": "...", "services": [...]}` |
| 6 | This repository, `.github/workflows/update-image-tags.yml` | `scripts/update-image-tags.sh` validates the payload, sets `perService.{service}.image.tag` in `helm-values/dev.yaml`, removes that service's `digest`, and commits `ci: update image tags to {sha} ({services})` |

| Decision | Reason |
|----------|--------|
| Tag written to `dev.yaml` with `yq`, not to `helm-values/{service}.yaml` (differs from the spec and backlog) | The chart refuses an image tag in a service file, and a digest overrides a tag. Prod is not touched |
| Trust subject includes numeric IDs | GitHub sends `repo:{owner}@{id}/{repo}@{id}:ref:refs/heads/main` for this fork. See `terraform/modules/github-oidc/README.md` |
| No reusable workflow (PETPLAT-53 not implemented) | Each step has one caller, and GitHub does not allow reusable workflows in a `reusable/` subdirectory |
| Actions pinned to commit SHAs, Trivy to a release | Tags can be moved. `aquasecurity/trivy-action` tags were overwritten with malicious code in March 2026 (GHSA-69fq-xp46-6x23) |

## Procedure: activate CI

**When:** Once, before the first pipeline run.
**Who:** Repository owner of both forks, with AWS permission to create IAM resources.
**Time:** About 20 minutes plus the first build.

**Steps:**
1. Apply the saved plan after reviewing it. A saved plan is refused if the state changed since it was made.
   ```bash
   cd terraform/environments/dev
   terraform show github-oidc-dev.tfplan
   terraform apply github-oidc-dev.tfplan
   ```
2. In **both** forks, open the **Actions** tab and enable workflows. GitHub disables them in a new fork.
3. Publish this repository's work to `main`. `repository_dispatch` runs only workflows on the default branch.
4. Create a fine-grained personal access token: repository access **only** `petclinic-platform`, permission **Contents: Read and write**, short expiry.
5. In the application fork, under **Settings > Secrets and variables > Actions**, add:

   | Secret | Value |
   |--------|-------|
   | `AWS_ROLE_ARN` | `terraform output -raw github_actions_role_arn` |
   | `AWS_REGION` | `eu-central-1` |
   | `AWS_ACCOUNT_ID` | `aws sts get-caller-identity --query Account --output text` |
   | `PLATFORM_REPO_TOKEN` | The token from step 4 |

6. Push the workflow to the application fork's `main`. The workflow file is a shared path, so this first run builds all eight services.

**Verify:** [Verify a run](#procedure-verify-a-run).

**Rollback:** Disable the workflow in the Actions tab and revoke the token. To remove the AWS access, delete the `github_oidc` module block and its outputs, then plan and apply (needs approval).

## Procedure: verify a run

**When:** After activation and after any pipeline change.
**Who:** Read access to both repositories and to dev ECR.
**Time:** 5 minutes after the run ends.

**Steps:**
1. Application fork, **Actions > Build and push images**: check the service list in the run summary and that every job passed. Download the `trivy-{service}` artifacts.
2. Confirm the image exists and is ARM64:
   ```bash
   aws ecr describe-images --region eu-central-1 --repository-name petclinic-dev/{service} \
     --image-ids imageTag={sha} --query 'imageDetails[0].[imageTags,imagePushedAt]'
   docker buildx imagetools inspect --format '{{json .Image}}' \
     "{account}.dkr.ecr.eu-central-1.amazonaws.com/petclinic-dev/{service}:{sha}" | grep architecture
   ```
   The second command needs `./scripts/ecr-login.sh` first.
3. This repository, **Actions > Update image tags**: the run passed.
4. Check the commit changes only the listed services:
   ```bash
   git pull origin main
   git log -1 --stat -- helm-values/dev.yaml
   git show -- helm-values/dev.yaml
   ```

**Verify:** Each listed service has `tag` and no `digest`; the others are unchanged; `helm-values/prod.yaml` is unchanged.

**Rollback:** [Roll back an image](#procedure-roll-back-an-image).

## Procedure: handle a scan failure

**When:** The step "Fail on CRITICAL findings" fails. Nothing is pushed for that service and no tag update is requested for the run.
**Who:** Application fork maintainer. Accepting a CVE needs approval.
**Time:** Depends on the finding.

**Steps:**
1. Read the CVE, package, installed version and fixed version in the job log, or in the artifact:
   ```bash
   jq -r '.Results[] | .Target as $t | .Vulnerabilities[]? | select(.Severity=="CRITICAL")
     | [.VulnerabilityID, .PkgName, .InstalledVersion, .FixedVersion, $t] | @tsv' trivy-{service}.json
   ```
2. Fix it by updating the dependency or base image and pushing.
3. Only if the risk is reviewed and accepted: add `.trivyignore` at the application fork root, one CVE per line, each with a comment giving the reason and an expiry:
   ```text
   # Reason, approver and ticket.
   CVE-YYYY-NNNNN exp:YYYY-MM-DD
   ```

**Verify:** The next run passes and the diff to `.trivyignore` was reviewed.

**Rollback:** Remove the `.trivyignore` line.

Do not set `exit-code: 0`, `ignore-unfixed` or a narrower severity on the gate.

## Failures and re-runs

| Situation | Effect and action |
|-----------|-------------------|
| One service job fails | Other services may already be pushed, but no dispatch is sent. Fix, then **Re-run failed jobs**; the dispatch follows when all pass |
| A later commit fixes the failure | Only the services it touches are built. Touch the others, or re-run the failed run first |
| Re-running an **older** run after a newer one succeeded | It requests the older tag again. Do not do this unless rolling back on purpose |
| Tag push rejected because `main` moved | Re-run the failed job; it starts from the new head |
| Dispatch fails with 401, 403 or 404 | Check `PLATFORM_REPO_TOKEN` expiry, repository access and Contents permission |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The run is not on `main`, or the subject differs. Compare with `terraform output github_actions_trusted_subject` |

## Procedure: roll back an image

**When:** A deployed image is bad. This is the **future GitOps rollback**: it takes effect in the cluster only once ArgoCD (E-17) syncs this repository. **Not tested.**
**Who:** Write access to this repository's `main`.
**Time:** Not measured.

**Steps:**
1. Find the tag update commit:
   ```bash
   git pull origin main
   git log --oneline --grep '^ci: update image tags' -- helm-values/dev.yaml
   ```
2. Revert it and push. This restores the previous `digest` or `tag` of every service in that commit.
   ```bash
   git revert {commit}
   git push origin main
   ```
   To roll back only some of those services, or if the revert conflicts with a later update, edit their `perService.{service}.image` entries in `helm-values/dev.yaml` to the previous values and commit.
3. Dev (auto-sync) applies the commit. Prod requires a manual sync and is not changed by this pipeline.

**Verify:** The Deployment selects the previous image and is ready:
```bash
kubectl -n petclinic-dev get deployment {service} -o jsonpath='{.spec.template.spec.containers[0].image}'
kubectl -n petclinic-dev rollout status deployment/{service} --timeout=8m
```

**Rollback:** Revert the revert commit.

**Until ArgoCD is installed:** the running releases do not follow Git. Apply the restored values with `helm upgrade`, or use `helm rollback` (see `docs/helm-guide.md#configuration-changes-and-rollback`).

**With ArgoCD, alternative:** `argocd app history {service}-dev`, then `argocd app rollback {service}-dev {id}`. ArgoCD refuses a rollback while auto-sync is on, so disable it first, and revert Git before enabling it again.

**Emergency fallback:** `kubectl -n petclinic-dev rollout undo deployment/{service}`. It restores the pod template only, not the ConfigMap, leaves Git and Helm out of step, and ArgoCD self-heal reverses it. Follow it with the Git revert.

**Image retention:** each ECR repository keeps its 10 newest tagged images. An older rollback target is deleted, **including the `v1.0.0` images running today** after ten newer pushes.
