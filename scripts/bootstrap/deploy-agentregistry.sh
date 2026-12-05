#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the agentregistry tier's OUT-OF-BAND secrets (standalone; normally
# automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/agentregistry/manifests/prereq), rendered by the
# agentregistry ApplicationSet. scripts/argocd/deploy-applicationsets.sh
# auto-runs this seeder when kind-agentregistry.yaml is active, so run it by
# hand only to (re)seed.
#
# It adds agentregistry.local to /etc/hosts, WAITS for the prereq wave to create
# the `agentregistry` namespace, then seeds the local mock vault (Secret
# agentregistry-local-vault) that the kind ExternalSecrets read
# (manifests/external-secrets.yaml + keycloak-client.yaml). Every value is
# generated ONCE and kept on re-run:
#   agentregistry-oidc-client-secret  Keycloak client `agentregistry` secret
#                                     (shared by the KeycloakOIDCClient in
#                                     `keycloak` and oauth2-proxy)
#   agentregistry-cookie-secret       oauth2-proxy cookie secret (32 bytes)
#
# The database credentials are NOT seeded: CNPG generates agentregistry-db-app.
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/agentregistry (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-agentregistry.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="agentregistry"
VAULT="agentregistry-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> agentregistry [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/agentregistry (keys: environments/${ENVIRONMENT}/agentregistry/manifests/external-secrets.yaml)."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }

if [[ -z "${KUBECONFIG:-}" ]]; then
  PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
  FALLBACK_KUBECONFIG="$HOME/.kube/config"
  if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
    export KUBECONFIG="$PREFERRED_KUBECONFIG"
  elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
    export KUBECONFIG="$FALLBACK_KUBECONFIG"
  else
    echo "Error: no valid kubeconfig with a current context was found."; exit 1
  fi
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

# --- /etc/hosts: Agent Registry UI via the shared kgateway (127.0.0.1) ----------------
HOST="agentregistry.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the agentregistry ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
    exit 1
  fi
  sleep 3
done

kubectl -n "$NAMESPACE" get secret "$VAULT" >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic "$VAULT" >/dev/null

has_key() {
  kubectl -n "$NAMESPACE" get secret "$VAULT" -o "jsonpath={.data.${1//./\\.}}" 2>/dev/null | grep -q .
}

seed_if_absent() {  # <key> <value>
  has_key "$1" || kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge \
    -p "{\"data\":{\"$1\":\"$(printf '%s' "$2" | base64 | tr -d '\n')\"}}" >/dev/null
}

echo "==> Ensuring agentregistry vault keys (generated once)..."
seed_if_absent agentregistry-oidc-client-secret "$(openssl rand -hex 32)"
# oauth2-proxy requires a 16/24/32-byte cookie secret: 16 random bytes as hex = 32 chars.
seed_if_absent agentregistry-cookie-secret "$(openssl rand -hex 16)"

echo "Done. Argo CD manages agentregistry; ExternalSecrets now materialise from $VAULT."
echo "Agent Registry UI: https://agentregistry.local (Keycloak SSO; realm role agentregistry-user via"
echo "group agentregistry-users, publishing needs agentregistry-publisher via agentregistry-admins)."
echo "arctl: export ARCTL_API_TOKEN=\$(scripts/agentregistry/agentregistry-token.sh)"
echo "       arctl --registry-url https://agentregistry.local ..."
