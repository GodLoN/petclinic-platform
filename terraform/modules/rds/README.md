# RDS module

**Last Updated:** 2026-11-26

**Purpose:** Provision the MySQL 8.4 instance that hosts the shared `petclinic` database for the customers, vets and visits services, plus the Secrets Manager secret that holds its master credentials. Tickets: PETPLAT-22, 23, 24, 25, 27. PETPLAT-26 (deploy and verify) is partly complete: manual dev verification passed (see [Verification](#verification-dev-manual-petplat-26)). ESO synchronizes the credentials to a Kubernetes Secret in dev. The dev database services consume that Secret and read over verified TLS (2026-11-26). Application writes and prod are still pending.

## Table of Contents

1. [What the module creates](#what-the-module-creates)
2. [Inputs and outputs](#inputs-and-outputs)
3. [Dev and prod settings](#dev-and-prod-settings)
4. [Spec conflicts and chosen settings](#spec-conflicts-and-chosen-settings)
5. [Credentials and Terraform state (PETPLAT-23 limitation)](#credentials-and-terraform-state-petplat-23-limitation)
6. [Engine version, lifecycle and cost](#engine-version-lifecycle-and-cost)
7. [Storage](#storage)
8. [Schema initialization (PETPLAT-24)](#schema-initialization-petplat-24)
9. [JDBC connection](#jdbc-connection)
10. [Verification (dev, manual, PETPLAT-26)](#verification-dev-manual-petplat-26)
11. [Secret delivery to pods](#secret-delivery-to-pods)

## What the module creates

| Resource | Purpose |
|----------|---------|
| `random_password.master` | 24-character master password (see character set below) |
| `aws_db_subnet_group.this` | `petclinic-{env}-db-subnets`, over the VPC public subnets (two AZs) |
| `aws_db_parameter_group.this` | `petclinic-{env}-mysql-params`, family `mysql8.4`, `character_set_server=utf8mb4`, `collation_server=utf8mb4_unicode_ci` |
| `aws_db_instance.this` | `petclinic-{env}-mysql`, MySQL 8.4, Single-AZ, encrypted, `publicly_accessible=false` |
| `aws_secretsmanager_secret.rds` | `petclinic/{env}/rds-credentials` |
| `aws_secretsmanager_secret_version.rds` | JSON `{"username": "petclinic", "password": "<same generated value>"}` |

**Security group:** the module does not create one. It attaches the existing `security_group_id` input, which the environments set from the vpc module's `rds_sg_id` output. That group allows TCP 3306 from the EKS node SG only, and it has no other ingress.

**Password character set:** `A-Z a-z 0-9` plus `!#$%&*()-_=+[]<>:?`. The character set excludes `/`, `@`, `"`, space (all rejected by RDS MySQL) and braces (awkward in JSON and property files).

**Charset:** the parameter group sets the server default. Clients still need `characterEncoding`/`connectionCollation` settings if they negotiate something else. Spring Boot with Connector/J (9.5.0 here) uses utf8mb4 by default.

## Inputs and outputs

Inputs are declared in `variables.tf` with descriptions and validation. Key inputs:

| Input | Dev | Prod | Notes |
|-------|-----|------|-------|
| `instance_class` | `db.t4g.micro` | `db.t4g.micro` | Spec. Free Tier not assumed |
| `engine_version` | `8.4.11` | `8.4.11` | Must be 8.4.x. See the engine decision section |
| `parameter_group_family` | `mysql8.4` | `mysql8.4` | Must match the major version |
| `engine_lifecycle_support` | `open-source-rds-extended-support-disabled` | same | Prevents Extended Support enrolment |
| `allocated_storage` | 20 | 20 | GiB |
| `max_allocated_storage` | 30 | 30 | Autoscaling ceiling in GiB (see storage section) |
| `multi_az` | `false` | `false` | Validation rejects `true` |
| `backup_retention_period` | 7 | 30 | Days (1 to 35) |
| `skip_final_snapshot` | `true` | `false` | |
| `deletion_protection` | `false` | `true` | |
| `secret_recovery_window_days` | 7 (default) | 7 (default) | 0 or 7 to 30 |

| Output | Description |
|--------|-------------|
| `endpoint` | RDS hostname (no port) |
| `port` | 3306 |
| `db_instance_id` | `petclinic-{env}-mysql` |
| `secret_arn` | ARN of `petclinic/{env}/rds-credentials` |

The environment roots re-export these as `rds_endpoint`, `rds_port`, `rds_instance_id` and `rds_secret_arn`. No output contains the password or the secret value.

## Dev and prod settings

| Setting | Dev | Prod | Source |
|---------|-----|------|--------|
| Backup retention | 7 days | 30 days | Backlog PETPLAT-22/27 (spec table says 7 for prod, see below) |
| Skip final snapshot | `true` | `false` | Backlog PETPLAT-22/27 |
| Final snapshot identifier | none | `petclinic-prod-mysql-final` | Set by the module when `skip_final_snapshot=false` |
| Deletion protection | disabled | enabled | Backlog review tutorial (spec table says disabled for prod) |
| Multi-AZ | no | no | Spec, both environments |

Dev has been applied and manually verified. Prod is wired but has not been deployed.

## Spec conflicts and chosen settings

The technical spec and the backlog disagree in three places. This module follows the backlog and the review tutorial for prod.

| Topic | Technical spec | Backlog / tutorial | Chosen |
|-------|----------------|--------------------|--------|
| Prod backup retention | 7 days | 30 days | **30 days** |
| Prod final snapshot | `skip_final_snapshot=true` | `false` (required) | **`false`**, with identifier `petclinic-prod-mysql-final` |
| Prod deletion protection | `false` | `true` | **`true`** |
| Storage autoscaling | `allocated_storage=20`, `max_allocated_storage=20` (autoscaling effectively off) | autoscaling enabled | **20 GiB initial, 30 GiB ceiling** |
| Engine version | MySQL 8.0 | MySQL 8.0 | **MySQL 8.4.11** (8.0 is in Extended Support from 2026-08-01; 8.4 is on standard support until 2029-07-31). Departure from the course spec |

Storage: setting the ceiling above the initial size lets RDS grow the volume. Growth is permanent and billed. Shrinking is not possible. For a learning environment, cap growth at 30 GiB. To stop autoscaling, set `max_allocated_storage = allocated_storage`.

## Credentials and Terraform state (PETPLAT-23 limitation)

- `sensitive = true` on secret or password values only hides them from CLI and plan output. It does **not** keep them out of Terraform state. `random_password.master.result`, the RDS master password, and the secret version's `secret_string` are all stored in plaintext inside the state file.
- The state lives in the protected S3 backend (`petclinic/{env}/terraform.tfstate`, versioned, encrypted, DynamoDB-locked). Treat anyone who can read that bucket as able to read the database password. Restrict bucket access to the deployer role.
- Rotating the password means changing the random resource (for example, `terraform apply -replace=module.rds.random_password.master`). That rewrites the state and the secret.
  - `apply_immediately` is `false`, so the RDS master password change may wait for the next maintenance window. The secret can update before the database changes. Until the instance shows the new password, services fail to connect.
  - Rotate in a maintenance window. After apply, confirm the instance has applied the change (`aws rds describe-db-instances --db-instance-identifier petclinic-{env}-mysql --query 'DBInstances[0].PendingModifiedValues'` should be empty). Only then let ESO sync the new value, or restart the services.
- Re-creating a deleted secret: `petclinic/{env}/rds-credentials` keeps the same name. If a previous secret was deleted and is still inside its recovery window, `terraform apply` fails with a name conflict. Restore it or wait out the window (`secret_recovery_window_days`). Do not force-delete it without approval.
- Do not print secrets in CI logs. Do not put the password in `terraform output`.

The module never retrieves existing secret values. Terraform does not read the secret back after writing it.

## Engine version, lifecycle and cost

Read-only checks in `eu-central-1` (run 2026-11-23):

| Check | Result |
|-------|--------|
| MySQL 8.0 versions | `8.0.46`, `8.0.46-rds.20260624`, `8.0.46-rds.20260908` (family `mysql8.0`) |
| Orderable `db.t4g.micro`, engine 8.0.46 | Yes. Multi-AZ capable. Storage types gp2, gp3, io1, io2 |
| MySQL 8.0 lifecycle | Standard support ended **2026-07-31**. **Extended support runs 2026-08-01 to 2029-07-31** |
| MySQL 8.4 (alternative) | `8.4.11`, family `mysql8.4` |

**Official source (AWS documentation, "MySQL on Amazon RDS versions", `docs.aws.amazon.com/AmazonRDS/latest/UserGuide/MySQL.Concepts.VersionMgmt.html`):**

| MySQL major | RDS end of standard support | Extended Support year 1 pricing starts | Extended Support ends |
|-------------|------------------------------|----------------------------------------|-----------------------|
| 8.0 | 31 July 2026 | 1 August 2026 | 31 July 2029 |
| 8.4 | 31 July 2029 | 1 August 2029 | 31 July 2032 |

The CLI result (`describe-db-major-engine-versions`) gives the same 8.0 dates.

**Create-time behaviour (AWS SDK reference, `CreateDBInstance` `EngineLifecycleSupport`):** the default is `open-source-rds-extended-support`, which enrols the instance in Extended Support and bills it. Setting `open-source-rds-extended-support-disabled` makes creation fail when the major version is past standard support. The module exposes this as `engine_lifecycle_support` (module default: enrolled, the AWS default; both environments override it to `open-source-rds-extended-support-disabled`). With 8.0.x the instance would be billed for Extended Support from creation.

**Cost concern:** MySQL 8.0 is in RDS Extended Support now. Extended Support adds a per-vCPU-hour charge on top of the instance price. This module does not calculate that charge. Check the RDS pricing page for `eu-central-1` before you deploy. This configuration is no longer used: the module now uses MySQL 8.4.11 (see the decision below).

### Why 8.4 instead of 8.0

Verified read-only in `eu-central-1` (2026-11-23): **MySQL 8.4.11 is orderable on `db.t4g.micro`** with **gp2** storage, Multi-AZ capable, family `mysql8.4`, status `available`. Source for the table above: AWS docs (link above).

Rationale for moving to 8.4 before the first deployment: This database is new, so there is no upgrade cost. 8.4 stays on standard support until 31 July 2029 and avoids Extended Support charges that would begin 1 August 2026 on 8.0. Retaining 8.0 means paying per vCPU for a version already out of standard support, on a new database.

**Decision (applied):** the module and both environments now use `engine_version = "8.4.11"`, `parameter_group_family = "mysql8.4"`, and `engine_lifecycle_support = "open-source-rds-extended-support-disabled"`. The validations accept only 8.4.x and `mysql8.4`. This departs from the course MySQL 8.0 specification and is recorded in `docs/technical-spec.md`.

### Compatibility considerations (not tested)

The supplied SQL ran manually against 8.4.11 and produced the expected tables and data. Compatibility of the MySQL Connector/J driver and the services with 8.4 has **not been tested**. Points to check before relying on it:

- `schema.sql` uses `INT(4) UNSIGNED` display widths. MySQL 8.0.17+ deprecates display widths (warning, not an error). Check for warnings in the Spring init logs.
- `schema.sql` uses `CREATE DATABASE IF NOT EXISTS` and `engine=InnoDB`, which are standard.
- `data.sql` uses `INSERT IGNORE`, which is still supported.
- MySQL 8.4 disables `mysql_native_password` by default. Use caching_sha2_password (the default) with a recent Connector/J 8.x. The RDS master user is created with the engine default, so this matters only for any extra user created later.
- Resolved Connector/J version: **9.5.0**. The service poms declare `com.mysql:mysql-connector-j` without a version, so Spring Boot 4.0.1's BOM sets it (`mysql.version` = 9.5.0 in `spring-boot-dependencies-4.0.1.pom`, checked in the local Maven repository).
- Official Connector/J 9.5.0 release notes ([MySQL Connector/J 9.5.0 release notes](https://dev.mysql.com/doc/relnotes/connector-j/en/news-9-5-0.html)) state the driver can be used with MySQL Server 8.0 and later. They do not name 8.4 explicitly, so 8.4 support is implied by "8.0 and later" but not confirmed by a specific statement.
- Runtime compatibility of the application services with MySQL 8.4.11 has **not been tested**.

### Platform overrides required for the sibling `mysql` profile

The sibling's `mysql` profile hard-codes these settings. Later platform configuration (Helm values / ExternalSecret) must override all of them:

| Sibling value | Problem | Platform requirement |
|---------------|---------|----------------------|
| `spring.datasource.url: jdbc:mysql://localhost:3306/petclinic?...` | localhost, not the RDS endpoint | `SPRING_DATASOURCE_URL=jdbc:mysql://{rds endpoint}:3306/petclinic` |
| `spring.datasource.username: root` | root is not the RDS master user | `SPRING_DATASOURCE_USERNAME` from the `username` key of the secret (`petclinic`) |
| `spring.datasource.password: petclinic` | a known default password in source | `SPRING_DATASOURCE_PASSWORD` from the `password` key of the secret. Never the literal |
| `allowPublicKeyRetrieval=true&useSSL=false` | disables TLS to the database | Use `useSSL=true` with certificate verification against the RDS CA bundle. Planned in PETPLAT-26 verification |

Application source is not modified. These are deployment-time overrides only.

**Free Tier:** this module does not assume Free Tier eligibility. The spec's "free tier" wording describes intent. Check billing for the account before you deploy.

## Storage

- Engine: gp2, encrypted with the AWS-managed `aws/rds` KMS key (`storage_encrypted = true`).
- 20 GiB initial, autoscaling ceiling 30 GiB.
- Changing `storage_type` later forces a volume modification. Review the plan first.

## Schema initialization (PETPLAT-24)

Strategy (proposed, not yet exercised by the services): **Spring Boot SQL initialization per service, mode ALWAYS, on the `mysql` profile.** No init container.

**Status:** the supplied Customers, Vets and Visits SQL was initialized **manually** in dev from a debug pod, and the results were checked (see [Verification](#verification-dev-manual-petplat-26)). Spring auto-init by the application services has **not** been tested. PETPLAT-24 acceptance criteria are **not all met**, because application-service connectivity has not been tested.

Effective settings from the sibling config repo (`application.yml`, profile `mysql`, plus the service's `db/mysql/*.sql`):

| Setting | Value | Effect |
|---------|-------|--------|
| `spring.sql.init.mode` | `ALWAYS` | Runs `schema.sql` and `data.sql` on every start |
| `spring.sql.init.schema-locations` | `classpath*:db/mysql/schema.sql` | Creates the database and tables (`CREATE ... IF NOT EXISTS`) |
| `spring.sql.init.data-locations` | `classpath*:db/mysql/data.sql` | `INSERT IGNORE`, safe to re-run |
| `spring.jpa.hibernate.ddl-auto` | `none` | Hibernate does not create tables. `schema.sql` is the only source |
| Profile | `mysql` | Enables the block above. The profile's datasource is overridden in the platform (below) |

**Sibling defaults that the platform must override:** the `mysql` profile sets `jdbc:mysql://localhost:3306/petclinic?allowPublicKeyRetrieval=true&useSSL=false`, username `root`, password `petclinic`. The platform must not use these. Set `SPRING_DATASOURCE_URL`, `SPRING_DATASOURCE_USERNAME` and `SPRING_DATASOURCE_PASSWORD` from the secret (see the delivery section). Also activate the `mysql` profile.

**Ordering constraint:** the visits schema references `pets(id)`, which is created by the customers schema. The init order is therefore:

1. **customers-service**: `types`, `owners`, `pets` (plus `CREATE DATABASE IF NOT EXISTS petclinic`)
2. **vets-service**: `vets`, `specialties`, `vet_specialties` (independent of the others)
3. **visits-service**: `visits` (needs `pets`)

Deploy customers-service and wait for it to be Ready before visits-service starts. If visits-service starts first, its schema step fails on the FK and the pod restarts. Restarts are safe because the statements are idempotent, but the ordering should still be enforced in Helm or ArgoCD sync waves.

Every service runs the `CREATE DATABASE` statement. The master user has the privilege, so this works. A least-privilege application user is not created yet (planned, not in scope for PETPLAT-22 to 27).

### Tables (7 total)

| Service | Table | Columns | Foreign keys |
|---------|-------|---------|--------------|
| customers | `types` | `id` (PK, AUTO_INCREMENT), `name` | none |
| customers | `owners` | `id` (PK), `first_name`, `last_name`, `address`, `city`, `telephone` | none |
| customers | `pets` | `id` (PK), `name`, `birth_date`, `type_id`, `owner_id` | `owner_id` to `owners(id)`, `type_id` to `types(id)` |
| vets | `vets` | `id` (PK, AUTO_INCREMENT), `first_name`, `last_name` | none |
| vets | `specialties` | `id` (PK), `name` | none |
| vets | `vet_specialties` | `vet_id`, `specialty_id` (unique pair) | `vet_id` to `vets(id)`, `specialty_id` to `specialties(id)` |
| visits | `visits` | `id` (PK, AUTO_INCREMENT), `pet_id`, `visit_date`, `description` | `pet_id` to `pets(id)` |

### Seed data (from `data.sql`)

| Service | Rows |
|---------|------|
| customers | 6 pet types, 10 owners, 13 pets |
| vets | 6 vets, 3 specialties, 5 vet-specialty links |
| visits | 4 visits (pet IDs 7 and 8) |

Decision for PETPLAT-24: use Spring auto-init, because `ddl-auto` is `none` and the SQL files are the schema source. The SQL itself has been run manually and produced the expected tables and row counts. The dev manifests do not use it: `SPRING_SQL_INIT_MODE=never` preserves the existing data (see [Still pending](#verification-dev-manual-petplat-26)).

## JDBC connection

```
jdbc:mysql://{rds-endpoint}:3306/petclinic
```

Get the endpoint with `terraform -chdir=terraform/environments/dev output -raw rds_endpoint`. Password in a JDBC URL: the generated password contains `% & + # = ?`. Any password placed inside a URL must be URL-encoded, or prefer the separate `user`/`password` properties (as Spring does with `SPRING_DATASOURCE_*`). Never paste the raw value into a URL.

Connector/J options: the sibling uses `allowPublicKeyRetrieval=true&useSSL=false`. RDS supports TLS. The dev manifests use `sslMode=VERIFY_IDENTITY` with the RDS CA bundle in a PKCS12 truststore and `fallbackToSystemTrustStore=false` (`docs/kubernetes-deployment.md`).

## Verification (dev, manual, PETPLAT-26)

Manual verification in dev. These checks were done by hand and are recorded here as reported. The README does not hold command output.

**Completed:**

| Check | Result |
|-------|--------|
| `terraform apply` (dev, saved plan) | Succeeded: 6 added, 0 changed, 0 destroyed |
| Engine | MySQL 8.4.11 available. Parameter group in sync |
| Secret | `petclinic/dev/rds-credentials` exists with an `AWSCURRENT` version (value not retrieved for this README) |
| Connectivity | An EKS `mysql-debug` pod connected over TLS with `VERIFY_IDENTITY` |
| Character set | `utf8mb4` and `utf8mb4_unicode_ci` confirmed. An active TLS cipher confirmed |
| Schema and seed data | Supplied Customers, Vets and Visits SQL initialized **manually** |
| Tables | All 7 tables present. Seed-data row counts matched the expected values in the table above |

**Still pending:**

- Application writes: none have been run. Reads through customers, vets and visits work with Connector/J 9.5.0 against MySQL 8.4.11 over `VERIFY_IDENTITY` TLS (2026-11-26).
- Spring SQL auto-init: disabled in the dev manifests (`SPRING_SQL_INIT_MODE=never`) to preserve the existing data. This departs from the PETPLAT-24 auto-init decision.
- Prod has not been deployed or verified.

No `mysql-debug` pod exists in the dev cluster (checked 2026-11-26).

Do not treat PETPLAT-24 or PETPLAT-26 as complete until the pending items have run.

## Secret delivery to pods

Dev status (2026-11-25): ESO is installed, the store is `Valid`, the ExternalSecret is `SecretSynced`, and `scripts/verify-db-secret.sh --env dev` reports MATCH for `username` and `password`. The customers, visits and vets pods consume the Secret (2026-11-26). Prod is not deployed.

- External Secrets Operator (ESO) with IRSA reads `petclinic/{env}/rds-credentials` and creates the Kubernetes Secret `petclinic-db-credentials` (keys `username`, `password`) in the `petclinic-{env}` namespace. The assignment name replaces the spec's `rds-credentials`. Manifest: `k8s/base/external-secrets/rds-credentials.yaml`. Design and scoping: `terraform/modules/secrets/README.md`.
- Services take `SPRING_DATASOURCE_USERNAME` and `SPRING_DATASOURCE_PASSWORD` from that Kubernetes Secret. Nothing secret goes in Helm values or ConfigMaps.
- The ESO IRSA role (`modules/eso`) reads only this environment's exact secret ARNs (this secret and the OpenAI container). Pods read the Kubernetes Secret with `secretKeyRef`. Env vars refresh only on pod restart (`docs/secret-rotation.md`).

In dev, delivery is verified through to application database reads.

## Open concerns

- Departure from the course MySQL 8.0 specification: MySQL 8.4.11 is used. Connector/J compatibility with 8.4 is not tested.
- Plaintext credentials in Terraform state (PETPLAT-23 limitation).
- `useSSL=false` in the sibling JDBC settings, which must be revisited before any production use.
- Visits-service ordering dependency on customers-service.
- Free Tier eligibility is unknown and not assumed.
