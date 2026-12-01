# Vendored Argo CD manifest

| Field | Value |
|-------|-------|
| Version | `v3.6.3` (released 2026-11-24; tag commit `b4accc482028fd529b3e4508ef9f28977b552b50`) |
| Source | `https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.3/manifests/install.yaml` |
| SHA-256 | `22b404352546b3bd000cd8354de793e8ca748fc8f3b2798cefe397dc4cafef27` (`install.yaml.sha256`) |
| Variant | Non-HA, cluster-wide |
| Fetched | 2026-12-01 |
| Kubernetes | The 3.6 line lists 1.37 as tested; 3.5 and 3.4 do not |
| ARM64 | `quay.io/argoproj/argocd:v3.6.3`, `ghcr.io/dexidp/dex:v2.46.0` and `redis:8.10.1-alpine` publish `linux/arm64` (checked 2026-12-01) |

**Do not edit `install.yaml`.** Project changes are patches in `k8s/argocd/kustomization.yaml`.
Check with `sha256sum -c install.yaml.sha256`. To upgrade, download the new version's explicit
tag URL (never `stable`), replace the file, checksum and this table, and review the upgrade notes.
