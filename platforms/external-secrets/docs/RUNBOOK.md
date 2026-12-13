# RUNBOOK — External Secrets Operator (ESO)

Operational procedures for mirroring, validating, deploying, and rolling back the
External Secrets Operator. Same shape as the postgres runbook; **kind** only for
now.

ESO is delivered as a single vendored Helm chart:
[`infrastructure/charts/external-secrets`](../../../infrastructure/charts/external-secrets).
Config lives in [`infrastructure/environments/kind/external-secrets`](../../../infrastructure/environments/kind/external-secrets);
the ArgoCD apps are in [`infrastructure/releases`](../../../infrastructure/releases).

---

## 1. Refresh chart / image (publish artifacts)

**Chart** — edit the pin in
[`infrastructure/registry.yaml`](../../../infrastructure/registry.yaml)
(`external-secrets.version`), then:
```bash
scripts/staging/mirror-charts.sh external-secrets    # re-vendors the chart
```
**Image** — edit the `tag` in
[`infrastructure/images/external-secrets/images.yaml`](../../../infrastructure/images/external-secrets/images.yaml),
then:
```bash
scripts/staging/mirror-images.sh external-secrets    # copies to GHCR + records digest
```
Keep the image `tag` aligned with the chart `appVersion` (chart 2.8.0 → v2.8.0).

---

## 2. Pre-deploy validation (the gate)

```bash
scripts/staging/validate-helm.sh kind
```
Runs `helm lint` + `helm template` for the ESO chart against the kind values and
checks all `*-values.yaml` are valid YAML.

---

## 3. Deploy / upgrade

### 3a. Local (kind) — imperative
```bash
scripts/manual/deploy-external-secrets.sh kind
```
Creates the `external-secrets` namespace, (optionally) a GHCR pull secret, then
`helm upgrade --install` from the vendored chart and waits for the webhook.

### 3b. GitOps (kind) — ArgoCD
```bash
deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind
```
The root `kind.yaml` includes the `kind-external-secrets` parent, which syncs the
`kind-external-secrets-operator` component (sync-wave 0).

**Verification**
```bash
kubectl -n external-secrets get pods
kubectl -n external-secrets wait --for=condition=available --timeout=300s \
  deployment/external-secrets-webhook
kubectl get crd | grep external-secrets.io
```

---

## 4. Rollback

**Local install (Helm revision)**
```bash
helm history external-secrets -n external-secrets
helm rollback external-secrets <previous-revision> -n external-secrets
```

**GitOps** — revert the values/release commit; ArgoCD reconciles back. Or:
```bash
argocd app rollback kind-external-secrets-operator <history-id>
```

**Config (pinned version)** — revert the chart pin in `registry.yaml` or the
image `tag` in `images.yaml`, re-run the mirror script, redeploy.

---

## 5. Consumers

ESO only installs the operator + CRDs. Each consumer owns its
`SecretStore`/`ExternalSecret` resources in its own namespace — e.g. keycloak's
database credentials:
[`infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml`](../../../infrastructure/environments/kind/keycloak/manifests/db-secrets.yaml).

---

## Troubleshooting

```bash
kubectl -n external-secrets get pods
kubectl -n external-secrets logs deploy/external-secrets            # controller
kubectl -n external-secrets logs deploy/external-secrets-webhook    # webhook
```

| Symptom | Likely cause | Action |
| --- | --- | --- |
| Pods `ImagePullBackOff` | Missing/incorrect pull secret | Set `GHCR_USER`+`GHCR_TOKEN`, redeploy |
| Consumer `ExternalSecret` not synced | ESO not ready / bad `SecretStore` | Check webhook Ready; `kubectl describe externalsecret` |
| `helm template` fails | Bad values overlay | Fix `kind/external-secrets/operator-values.yaml`; re-run `validate-helm.sh` |
