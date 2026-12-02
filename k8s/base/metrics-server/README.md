# Metrics Server (PETPLAT-72)

- Version: v0.9.1 (upstream release asset `components.yaml`, vendored unchanged).
- Upstream sha256: `3c7f57cdbee0f57fb0259a150e8f6d6cb4f29d72d1aa5dce8803151dd6d4c2a1`
  (`sha256sum components.yaml` must match).
- One replica (dev capacity is tight; the HA variant is two replicas plus a PDB).
- Resource patch: 50m/100Mi request, 200Mi memory limit (upstream: 100m/200Mi).
- Install: `scripts/install-metrics-server.sh`. Details and verification: `docs/scaling-guide.md`.
