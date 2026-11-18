#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the monitoring tier's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/monitoring/manifests/prereq), rendered by the monitoring
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-monitoring.yaml is active, so run it by hand only to (re)seed.
#
# It WAITS for the prereq wave to create the `monitoring` namespace, then seeds
# the local mock vault (Secret monitoring-local-vault) that the kind
# ExternalSecrets read (manifests/external-secrets.yaml + keycloak-client.yaml).
# Every value is generated ONCE and kept on re-run:
#   grafana-oidc-client-secret  Keycloak client `grafana` secret (shared by the
#                               KeycloakOIDCClient in `keycloak` and Grafana)
#   grafana-admin-password      break-glass local Grafana `admin`
#
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/monitoring (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-monitoring.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="monitoring"
VAULT="monitoring-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> monitoring [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/monitoring (keys: environments/${ENVIRONMENT}/monitoring/manifests/external-secrets.yaml)."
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

# --- /etc/hosts: Grafana via the shared kgateway (127.0.0.1) ----------------
HOST="grafana.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the monitoring ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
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

echo "==> Ensuring monitoring vault keys (generated once)..."
seed_if_absent grafana-oidc-client-secret "$(openssl rand -hex 32)"
seed_if_absent grafana-admin-password "$(openssl rand -base64 24 | tr -d '\n')"

echo "Done. Argo CD manages monitoring; ExternalSecrets now materialise from $VAULT."
echo "Grafana: https://grafana.local (Keycloak SSO; realm roles grafana-admin/-editor/-viewer)."
echo "Break-glass local admin (https://grafana.local/login?disableAutoLogin=true, user 'admin'):"
echo "  kubectl -n $NAMESPACE get secret $VAULT -o jsonpath='{.data.grafana-admin-password}' | base64 -d; echo"
