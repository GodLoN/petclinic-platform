# GitHub OIDC module

Creates the GitHub Actions OIDC provider (optional) and the IAM role `petclinic-github-actions-role`, which one repository branch can assume to push images to an explicit list of ECR repositories.

Spec: `docs/technical-spec.md#oidc-federation-no-long-lived-credentials`. Ticket: PETPLAT-52. Setup and verification: `docs/ci-guide.md`.

## Trust

- Action `sts:AssumeRoleWithWebIdentity` only.
- `aud` equals `sts.amazonaws.com`.
- `sub` equals `{github_subject_prefix}:ref:refs/heads/{github_branch}`. No wildcard is accepted.

GitHub uses two repository formats in `sub`. Use the one GitHub reports for the repository, or the role refuses the token:

```bash
curl -s https://api.github.com/repos/{owner}/{repository}/actions/oidc/customization/sub
```

## Permissions

| Action | Resource |
|--------|----------|
| `ecr:GetAuthorizationToken` | `*` (no resource-level support) |
| `ecr:BatchCheckLayerAvailability`, `ecr:BatchGetImage`, `ecr:InitiateLayerUpload`, `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`, `ecr:PutImage` | `ecr_repository_arns` |

## Existing provider

An account holds one provider per URL. Check before planning:

```bash
aws iam list-open-id-connect-providers
```

If `token.actions.githubusercontent.com` is listed, set `create_oidc_provider = false`.
