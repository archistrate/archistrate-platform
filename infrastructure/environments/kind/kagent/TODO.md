# kagent — follow-ups (TODO)

## Wire kagent storage into a deploy path (DEFERRED)

`storage.yaml` here is ready but **not applied by anything yet**.

- Present: `StorageClass kagent-local-path` + `PV kagent-pv-1` @ `/opt/kagent-data`
  (Retain, pinned to `distributed-cluster-worker`).
- Host persistence already wired: host `<LOCAL_MOUNT>/kagent` → node
  `/opt/kagent-data` via `kind/kind-config.yaml` extraMounts (survives
  `kind delete` + recreate).

### To do when ready
- [ ] Apply this `storage.yaml` from a kagent deploy path (mirror how
      `scripts/manual/deploy-postgres.sh` applies the postgres manifests), **or**
- [ ] Add ArgoCD apps: `infrastructure/releases/kind-kagent-*.yaml` + product
      parent `infrastructure/releases/kind-kagent.yaml`. The root `kind.yaml`
      already auto-includes `<env>-kagent.yaml`.
- [ ] A kagent workload needs a PVC with `storageClassName: kagent-local-path`.
- [ ] Vendor a real kagent chart first (`infrastructure/charts/kagent/` is a
      placeholder; env `values.yaml` are `{}`). An empty chart dir would
      ArgoCD sync-fail.

### Permissions note
If kagent pods hit permission errors on `/opt/kagent-data`, uncomment the
`chmod -R 777` block in `scripts/kind/deploy-kind.sh` (local dev only).
