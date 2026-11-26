# Secret handling: manual entry, refresh and rotation

**Last Updated:** 2026-11-26

**Purpose:** How secret values reach pods from AWS Secrets Manager through External Secrets Operator (ESO), how to enter the OpenAI key without exposing it, and what happens on refresh, recreation and rotation. Tickets: PETPLAT-33 to 37.

## Table of Contents

1. [Secret inventory and names](#secret-inventory-and-names)
2. [Refresh behavior](#refresh-behavior)
3. [Procedure: enter the OpenAI API key](#procedure-enter-the-openai-api-key)
4. [Procedure: refresh pods after a secret changes](#procedure-refresh-pods-after-a-secret-changes)
5. [Procedure: recreate a synced Kubernetes Secret](#procedure-recreate-a-synced-kubernetes-secret)
6. [Procedure: recreate an AWS secret](#procedure-recreate-an-aws-secret)
7. [Verification](#verification)

## Secret inventory and names

| AWS secret | Owner | Kubernetes Secret (namespace `petclinic-{env}`) | Keys | Status |
|------------|-------|--------------------------------------------------|------|--------|
| `petclinic/{env}/rds-credentials` | `terraform/modules/rds/` (exists, never edited by this work) | `petclinic-db-credentials` | `username`, `password` | Dev: `SecretSynced`, both keys MATCH (2026-11-25). Consumed by the database services (2026-11-26). Prod pending |
| `petclinic/{env}/openai-api-key` | `terraform/modules/secrets/` (empty container, no value) | `openai-api-key` | `OPENAI_API_KEY` | Dev: empty AWS container created. ExternalSecret optional and not applied. Synchronization **pending** until a value exists |

The spec and tutorial name the Kubernetes Secret `rds-credentials`. The assignment name `petclinic-db-credentials` is used. The AWS secret name is unchanged. Services will read it with `secretKeyRef` (`SPRING_DATASOURCE_USERNAME`, `SPRING_DATASOURCE_PASSWORD`).

## Refresh behavior

Configured on each ExternalSecret (ESO v2.15.0 semantics, from the pinned release's API docs and CRD):

| Field | Value | Effect |
|-------|-------|--------|
| `refreshPolicy` | `Periodic` (set explicitly, also the default) | Create the Kubernetes Secret if it is missing and re-read Secrets Manager every `refreshInterval`. Other values: `CreatedOnce` (never update after creation) and `OnChange` (update only when the ExternalSecret changes) |
| `refreshInterval` | `1h` | A changed AWS value reaches the Kubernetes Secret within about an hour. `0s` would sync once only |
| `target.creationPolicy` | `Owner` (also the default) | ESO creates the Secret and owns it. Deleting the ExternalSecret garbage-collects the Secret. `Orphan` would keep it |
| `target.deletionPolicy` | `Retain` (also the default) | If the AWS secret disappears, the existing Kubernetes Secret is kept (`Delete` would remove it) |

A manual refresh with the `force-sync` annotation works under `Periodic` and `OnChange`, not `CreatedOnce`.
- **Environment variables do not refresh in running pods.** `secretKeyRef` env vars are read once at container start, so a new value reaches an application only after the pod restarts. Mounted secret volumes update, but this platform uses env vars.
- A rotated RDS password therefore needs three things in order: the database accepts the new password, ESO syncs it (wait up to 1h or force a sync), then the pods restart. See the ordering warning in `terraform/modules/rds/README.md`.

## Procedure: enter the OpenAI API key

**When:** genai-service is about to be deployed and needs a real key. Terraform creates only the empty secret container, so nothing needs the key before then.
**Who:** an engineer with `secretsmanager:PutSecretValue` on the secret. Run this in your own terminal. Do not paste the key into an AI assistant, a chat, a ticket or a command line.
**Time:** 2 minutes.

**Steps:**
1. Type the key at a hidden prompt, so it is not echoed or stored in shell history:
   ```bash
   read -rs -p "OpenAI API key: " OPENAI_KEY; echo
   ```
2. Send it to Secrets Manager through pipes. `printf` is a shell builtin, so the key never appears in a process argument list:
   ```bash
   printf '%s' "$OPENAI_KEY" | jq -Rs '{SecretString: .}' | aws secretsmanager put-secret-value --region eu-central-1 --secret-id petclinic/dev/openai-api-key --cli-input-json file:///dev/stdin
   ```
3. Clear it from the shell:
   ```bash
   unset OPENAI_KEY
   ```
4. Do not use `set -x`, `echo "$OPENAI_KEY"`, or `aws ... get-secret-value` in front of other people or in logs. The `put-secret-value` response contains version metadata, not the key.

**Verify:** confirm a current version exists without reading it:
```bash
aws secretsmanager describe-secret --region eu-central-1 --secret-id petclinic/dev/openai-api-key --query VersionIdsToStages --output json
```
A stage list containing `AWSCURRENT` means a value is stored. Reading `/dev/stdin` through a `file://` URI works on Linux, but this exact command has not been run yet. Test it first on a throwaway secret with a dummy value.

**Rollback:** run the same procedure with the previous key. Secrets Manager keeps the replaced value as `AWSPREVIOUS`.

After a value exists, apply the optional ExternalSecret and restart genai-service:
```bash
./scripts/apply-secrets-config.sh --env dev --with-openai --execute
```

## Procedure: refresh pods after a secret changes

**When:** the AWS secret value changed and ESO has synced it.
**Who:** platform engineer with cluster access.
**Time:** 5 to 10 minutes.

**Steps:**
1. Force an immediate sync instead of waiting for the hour: `kubectl -n petclinic-{env} annotate externalsecret petclinic-db-credentials force-sync=$(date +%s) --overwrite`
2. Confirm it is `Ready`: `kubectl -n petclinic-{env} get externalsecret`
3. Restart each consuming Deployment: `kubectl -n petclinic-{env} rollout restart deployment/customers-service` (repeat for visits-service and vets-service, and genai-service for the OpenAI key).

**Verify:** `./scripts/verify-db-secret.sh --env {env}` prints only key names and MATCH or FAIL.

**Rollback:** restore the previous AWS value (Secrets Manager keeps `AWSPREVIOUS`), then repeat the steps.

## Procedure: recreate a synced Kubernetes Secret

- **Kubernetes Secret deleted by mistake:** under `refreshPolicy: Periodic` ESO creates a missing Secret on its next reconcile, at the latest within `refreshInterval` (1h). Force it with the `force-sync` annotation above. Pods already running keep their env vars, but a pod restarted while the Secret is missing fails to start (`CreateContainerConfigError`) until it is back.
- **ExternalSecret deleted:** `creationPolicy: Owner` means the Kubernetes Secret is garbage collected with it, so pods that restart afterwards cannot start. Re-apply `kubectl apply -k k8s/base/external-secrets` (not `-f` on the directory, which would also apply the optional OpenAI manifest).
- **AWS secret deleted:** `deletionPolicy: Retain` keeps the existing Kubernetes Secret, so running and restarting pods keep working, but the ExternalSecret reports a sync error. Fix the AWS secret first.

## Procedure: recreate an AWS secret

A recreated secret gets a new ARN suffix. The ESO IAM policy lists exact ARNs from Terraform outputs, so after recreation run `terraform plan -out` and apply to update `module.eso`. A deleted secret stays inside its recovery window (7 days by default) and blocks creating a secret with the same name. Do not force-delete without approval. The RDS secret is owned by the RDS module and must not be recreated from this work.

## Verification

```bash
./scripts/verify-db-secret.sh --env dev
```
Output is limited to the ExternalSecret status, key names and MATCH or FAIL per key. It never prints a value, a base64 string or a hash. Dev result on 2026-11-25: `username` MATCH, `password` MATCH. Application-pod consumption was confirmed in dev on 2026-11-26. The OpenAI ExternalSecret verification (PETPLAT-36) is **pending** until a value exists.
