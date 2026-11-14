# S3 remote state with DynamoDB locking.
# The bucket is account-specific (petclinic-terraform-state-{account-id}) and is
# supplied at init time so this file stays reusable across accounts:
#
#   terraform init -backend-config="bucket=petclinic-terraform-state-<account-id>"

terraform {
  backend "s3" {
    key            = "petclinic/prod/terraform.tfstate"
    region         = "eu-central-1"
    dynamodb_table = "petclinic-terraform-locks"
    encrypt        = true
  }
}
