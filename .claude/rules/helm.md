---
paths:
  - "helm/**"
  - "helm-values/**/*.yaml"
  - "helm-values/**/*.yml"
---

# Helm Rules

## Chart Structure

Single generic chart shared by all 8 services. Full conventions: `docs/helm-guide.md`.

```
helm/petclinic-service/
├── Chart.yaml              # Chart metadata (name, version, appVersion)
├── values.yaml             # Default values (overridden by per-service/env files)
└── templates/
    ├── _helpers.tpl         # Template helpers (labels, names, selectors, guards)
    ├── validate.yaml        # Fails a render without a service file
    ├── deployment.yaml      # Deployment with probes, resources, init containers
    ├── service.yaml         # ClusterIP service
    ├── serviceaccount.yaml  # ServiceAccount
    ├── configmap.yaml       # ConfigMap {service}-config
    ├── hpa.yaml             # HPA (conditionally enabled)
    ├── pdb.yaml             # PDB (conditionally enabled)
    └── NOTES.txt            # Post-install notes
```

One release per service, release name = service name. Namespace, RDS CA ConfigMap, ESO resources and ingress are never part of a service release.

## Values Hierarchy

One order (last wins):

1. `helm/petclinic-service/values.yaml` — chart defaults
2. `helm-values/{service}.yaml` — per-service config (ports, env vars, dependencies, probes, resources)
3. `helm-values/{env}.yaml` — per-environment settings; per-service exceptions under `perService.{service}`
4. `--set-string image.registry=...` and `database.host=...` — supplied at run time

## Per-Service Values (`helm-values/{service}.yaml`)

Environment-neutral. Each service file specifies:
- `serviceName`, `component`
- `service.port` — the service port (8888, 8761, 8080, 8081, 8082, 8083, 8084, 9090)
- `image.name` — ECR image name only (e.g., `config-server`)
- `springProfiles` — Spring profiles (e.g., `docker`, `docker,mysql`)
- `config` — non-secret environment variables (ConfigMap); `env` for extra literal entries
- `secrets` — secret references (list of `{name, secretName, key, optional?}`)
- `waitFor` — startup dependencies; `database.enabled` for the database services

Never put a registry, image digest or tag, replica count or database host in a service file.

## Per-Environment Values (`helm-values/{env}.yaml`)

- `dev.yaml` — 1 replica, no HPA/PDB, no-surge rollout, dev image digests under `perService`
- `prod.yaml` — 2 replicas and PDB by default; HPA and exceptions under `perService`. Render only
- No `resources` or `env` in environment files (lists are replaced, resources must flow from service files)

## Registry and Database Host

**Never commit an AWS account ID, registry host or database host**, in values files, rules or docs. The chart builds the repository as `{registry}/petclinic-{env}/{image.name}`; pass the host at run time:

```bash
--set-string image.registry="{account}.dkr.ecr.eu-central-1.amazonaws.com"
```

Take the real value from the live cluster or Terraform output, never from documentation. No credentials belong in values: reference Kubernetes Secrets created by ESO.

## Template Conventions

- Use Go template syntax: `{{ .Values.x }}`, `{{ include "helper" . }}`, `{{ tpl .Values.x . }}`
- Use `_helpers.tpl` for reusable labels, names, and selectors — do not duplicate label blocks
- Use `{{- if .Values.x.enabled }}` for conditional resources (HPA, PDB, ConfigMap)
- Use `{{- with }}` to scope into nested values
- Use `{{- toYaml . | nindent N }}` for rendering YAML blocks with correct indentation
- NEVER hardcode environment-specific values in templates — use values files
- NEVER put secrets in values files — use ExternalSecret CRs in `k8s/base/external-secrets/`

## Validation

Before committing any Helm changes, run:

```bash
./scripts/validate-helm.sh                      # all 16 combinations; --env and --service filter
```

It lints, renders, runs a client dry run and checks the guards. `helm lint` alone does not enforce the chart's guards. Prod is checked with local fixtures only.

## Image Tags

- Digest or commit SHA tag, never `latest`
- Set under `perService.{service}.image` in the environment file, so one environment cannot inherit another's image
- A digest wins over a tag

## Startup Order

Init containers enforce the dependency chain (`waitFor` in the service files):
- **config-server**: none
- **discovery-server**: config-server (`/application/default`)
- **all other services**: config-server and discovery-server

## Adoption Safety

No `--atomic` or `--force` on an adopting install, never `helm uninstall` to undo one, and `helm --wait` does not prove readiness with `maxUnavailable: 1` and one replica. See `docs/helm-guide.md`.
