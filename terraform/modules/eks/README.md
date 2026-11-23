# EKS module

Provisions the `petclinic-{env}` EKS cluster: control plane, OIDC provider (IRSA), ARM64 managed node group, deployer access entry, pinned managed add-ons, and the EBS CSI IRSA role.

Spec: `docs/technical-spec.md#eks-cluster`, `docs/technical-spec.md#irsa-roles`. Tickets: PETPLAT-12, 13, 14, 15, 17, 84.

## Inputs that change per environment

Set in `terraform/environments/{env}/main.tf`:

| Input | Notes |
|-------|-------|
| `cluster_version` | Kubernetes minor version, e.g. `"1.37"`. Must be in standard or extended support (`aws eks describe-cluster-versions`). |
| `addon_versions` | Pinned add-on builds for all four add-ons. Never `latest`. |
| `node_ami_type` | `AL2023_ARM_64_STANDARD` only. |
| `public_access_cidrs` | Passed from `var.eks_public_access_cidrs` in `terraform.tfvars` (git-ignored). `0.0.0.0/0` is rejected. |

## Upgrading add-on pins through Terraform (PETPLAT-84)

Add-on versions are exact strings in `addon_versions` in each environment's `main.tf`. Dev and prod are pinned independently, so upgrade dev first and promote to prod after verification.

1. Find the versions compatible with the cluster's Kubernetes version:

   ```bash
   aws eks describe-addon-versions --region eu-central-1 --kubernetes-version 1.37 \
     --addon-name coredns --query 'addons[0].addonVersions[].addonVersion' --output text
   ```

   Repeat for `kube-proxy`, `vpc-cni`, and `aws-ebs-csi-driver`. The entry with `defaultVersion: true` is AWS's recommended build.

2. Edit `terraform/environments/dev/main.tf`, changing only the `addon_versions` values you are upgrading.

3. Check and plan. Never apply without a saved plan:

   ```bash
   cd terraform/environments/dev
   terraform fmt -recursive ../../
   terraform validate
   terraform plan -out plan.out
   ```

   Review that the plan contains only `aws_eks_addon` updates.

4. Apply the saved plan after approval, then verify:

   ```bash
   terraform apply plan.out
   kubectl get pods -n kube-system
   ```

5. Repeat steps 2 to 4 in `terraform/environments/prod`.

Conflict resolution is controlled by `addon_conflict_resolution` (default `OVERWRITE`, per the ticket for initial setup). After the first successful apply, set it to `PRESERVE` in each environment's `main.tf` so later manual changes to add-on config are not overwritten on upgrade.

## Access: adding users or roles (PETPLAT-14)

The deployer (the principal running Terraform) gets cluster-admin through `aws_eks_access_entry` and `AmazonEKSClusterAdminPolicy`. To grant another principal access, add an access entry in the environment that owns the cluster:

```hcl
resource "aws_eks_access_entry" "ci_readonly" {
  cluster_name  = module.eks.cluster_name
  principal_arn = "arn:aws:iam::<account-id>:role/<role-name>"
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "ci_readonly" {
  cluster_name  = module.eks.cluster_name
  principal_arn = aws_eks_access_entry.ci_readonly.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"

  access_scope {
    type = "cluster"
  }
}
```

Use the narrowest policy that works (`AmazonEKSViewPolicy`, `AmazonEKSEditPolicy`, or `AmazonEKSAdminPolicy` before `AmazonEKSClusterAdminPolicy`).

## Kubeconfig

```bash
terraform output -raw eks_kubeconfig_command | bash
kubectl get nodes
```

The command runs `aws eks update-kubeconfig --name petclinic-{env} --region eu-central-1` for the caller's credentials.
