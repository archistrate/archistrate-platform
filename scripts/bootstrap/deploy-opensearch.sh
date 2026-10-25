#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed OpenSearch's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/opensearch/manifests/prereq), rendered by the opensearch
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-opensearch.yaml is active, so run it by hand only to (re)seed.
#
# It WAITS for the prereq wave to create the `opensearch` namespace, then seeds
# the local mock vault (Secret opensearch-local-vault) that the kind
# ExternalSecrets read. Every value is generated ONCE and kept on re-run, so
# the Keycloak client and Dashboards always agree:
#   admin-password                 break-glass `admin` (operator API user too)
#   kibanaserver-password          Dashboards -> OpenSearch server user
#   dashboards-oidc-client-secret  KeycloakOIDCClient opensearch-dashboards
#   dashboards-cookie-password     Dashboards session cookie encryption (>=32)
#   llm-gateway-api-key            agentgateway LLM-egress API key: sent by the
#                                  ML connectors (opensearch-config Job), validated
#                                  by agentgateway (read cross-namespace by ESO)
#   data-prepper-oidc-client-secret  KeycloakOIDCClient data-prepper = Data
#                                  Prepper's Kafka SASL/PLAIN password
# Passwords satisfy the security plugin's default policy (upper, lower, digit,
# special, >= 8 chars). The OPERATOR bcrypt-hashes admin/kibanaserver into the
# generated securityconfig — no hashes are stored anywhere.
#
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/opensearch (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-opensearch.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="opensearch"
VAULT="opensearch-local-vault"

# dev/prod (EKS) read AWS Secrets Manager; deploy-applicationsets.sh calls every
# active product's seeder, so this must be a no-op there (no mock vault, no
# /etc/hosts entry on the operator's workstation).
if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> opensearch [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/opensearch (keys: environments/${ENVIRONMENT}/opensearch/manifests/external-secrets.yaml)."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }

case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

# --- /etc/hosts: Dashboards via the shared kgateway (127.0.0.1) -------------
HOST="opensearch.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the opensearch ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
    exit 1
  fi
  sleep 3
done

kubectl -n "$NAMESPACE" get secret "$VAULT" >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic "$VAULT" >/dev/null

seed_if_absent() {
  kubectl -n "$NAMESPACE" get secret "$VAULT" -o "jsonpath={.data.$1}" 2>/dev/null | grep -q . \
    || kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge -p "{\"stringData\":{\"$1\":\"$2\"}}" >/dev/null
}

echo "==> Ensuring OpenSearch vault keys (generated once)..."
seed_if_absent admin-password "Os-Adm1n-$(openssl rand -hex 12)!"
seed_if_absent kibanaserver-password "Os-Kbn1-$(openssl rand -hex 12)!"
seed_if_absent dashboards-oidc-client-secret "$(openssl rand -hex 32)"
seed_if_absent dashboards-cookie-password "$(openssl rand -hex 24)"
seed_if_absent llm-gateway-api-key "osgw-$(openssl rand -hex 32)"
seed_if_absent data-prepper-oidc-client-secret "$(openssl rand -hex 32)"

echo "Done. Argo CD manages OpenSearch; ExternalSecrets now materialise from $VAULT."
echo "Break-glass admin password:"
echo "  kubectl -n $NAMESPACE get secret $VAULT -o jsonpath='{.data.admin-password}' | base64 -d; echo"
