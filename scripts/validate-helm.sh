#!/usr/bin/env bash
set -euo pipefail

#
# validate-helm.sh — Lint, render and validate helm/petclinic-service (PETPLAT-110).
#
# Installs, upgrades and deploys nothing. No terraform, no AWS calls, no secrets read.
# "kubectl apply --dry-run=client" contacts the current cluster to read API schemas and existing
# objects; it changes nothing. Use --skip-client-dry-run to stay fully offline.
#
# Dev is rendered with the registry and database host taken from the preserved Kustomize baseline
# (gitignored) and compared with it. Without a baseline, local fixtures are used and the comparison is
# reported as SKIPPED. Prod is always rendered with local fixtures.
#
# Usage:
#   ./scripts/validate-helm.sh [--env dev|prod] [--service NAME] [--baseline FILE]
#                              [--require-baseline] [--skip-client-dry-run]
#

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

for cmd in helm kubectl python3; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd not found on PATH" >&2; exit 1; }
done
python3 -I -c 'import yaml' 2>/dev/null || { echo "ERROR: python3 module yaml (PyYAML) is required" >&2; exit 1; }

exec python3 -I "$ROOT/scripts/helm-validate/validate.py" --root "$ROOT" "$@"
