#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the keycloak tier's OUT-OF-BAND secrets (standalone; normally automatic:
# scripts/argocd/deploy-applicationsets.sh runs it when kind-keycloak.yaml is
# active).
#
# Generates each value ONCE into Secret keycloak/keycloak-local-vault, which the
# ExternalSecrets in environments/kind/keycloak/manifests/db-secrets.yaml read:
#   db-*                       CNPG owner and superuser of keycloak-db
#   admin-*                    master-realm break-glass admin
#   operator-client-*          master-realm service account of the operator
#   platform-admin-password    kind test user (admin in every product)
#   limited-user-password      kind test user (least privilege)
#   argocd-oidc-client-secret  client `argocd`; also written to Secret
#                              argocd/argocd-oidc-client, which Argo CD's
#                              oidc.config reads
#
# Keycloak reads these values only when it creates the realm, the user or the
# master admin. To change one later, change it in Keycloak too
# (platforms/keycloak/README.md "Rotating the kind credentials").
#
# dev/prod: no-op, the values live in AWS Secrets Manager.
#
# Usage:
#   scripts/bootstrap/deploy-keycloak.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="keycloak"
VAULT="keycloak-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> keycloak [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  exit 0
fi

# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
use_seed_cluster
wait_for_seed_namespace "$NAMESPACE" keycloak "$ENVIRONMENT"

echo "==> Ensuring keycloak vault keys (generated once)..."
ensure_vault "$NAMESPACE" "$VAULT"
seed_vault_key "$NAMESPACE" "$VAULT" db-username keycloak
seed_vault_key "$NAMESPACE" "$VAULT" db-superuser-username postgres
seed_vault_key "$NAMESPACE" "$VAULT" admin-username admin
seed_vault_key "$NAMESPACE" "$VAULT" operator-client-id keycloak-operator
for key in db-password db-superuser-password admin-password operator-client-secret argocd-oidc-client-secret; do
  seed_vault_key "$NAMESPACE" "$VAULT" "$key" "$(openssl rand -hex 32)"
done
# People type these two.
for key in platform-admin-password limited-user-password; do
  seed_vault_key "$NAMESPACE" "$VAULT" "$key" "$(openssl rand -hex 12)"
done

# Argo CD resolves `$argocd-oidc-client:client-secret` only from a Secret with this label.
kubectl -n "$NAMESPACE" get secret "$VAULT" -o go-template='apiVersion: v1
kind: Secret
metadata:
  name: argocd-oidc-client
  namespace: argocd
  labels: {app.kubernetes.io/part-of: argocd}
type: Opaque
data:
  client-secret: {{ index .data "argocd-oidc-client-secret" }}
' | kubectl apply --server-side --force-conflicts -f - >/dev/null

echo "Done. Password of the kind test user platform-admin:"
echo "  kubectl -n $NAMESPACE get secret $VAULT -o jsonpath='{.data.platform-admin-password}' | base64 -d; echo"
