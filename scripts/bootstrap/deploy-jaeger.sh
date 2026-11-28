#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the jaeger tier's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/jaeger/manifests/prereq), rendered by the jaeger
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-jaeger.yaml is active, so run it by hand only to (re)seed.
#
# It adds jaeger.local to /etc/hosts, WAITS for the prereq wave to create the
# `jaeger` namespace, then seeds the local mock vault (Secret jaeger-local-vault)
# that the kind ExternalSecrets read (manifests/external-secrets.yaml +
# keycloak-client.yaml). Every value is generated ONCE and kept on re-run:
#   jaeger-oidc-client-secret  Keycloak client `jaeger` secret (shared by the
#                              KeycloakOIDCClient in `keycloak` and oauth2-proxy)
#   jaeger-cookie-secret       oauth2-proxy cookie secret (32 bytes)
#
# The OpenSearch client identities are NOT seeded: cert-manager issues them.
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/jaeger (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-jaeger.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="jaeger"
VAULT="jaeger-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> jaeger [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/jaeger (keys: environments/${ENVIRONMENT}/jaeger/manifests/external-secrets.yaml)."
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

# --- /etc/hosts: Jaeger UI via the shared kgateway (127.0.0.1) ----------------
HOST="jaeger.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the jaeger ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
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

echo "==> Ensuring jaeger vault keys (generated once)..."
seed_if_absent jaeger-oidc-client-secret "$(openssl rand -hex 32)"
# oauth2-proxy requires a 16/24/32-byte cookie secret: 16 random bytes as hex = 32 chars.
seed_if_absent jaeger-cookie-secret "$(openssl rand -hex 16)"

echo "Done. Argo CD manages jaeger; ExternalSecrets now materialise from $VAULT."
echo "Jaeger UI: https://jaeger.local (Keycloak SSO; realm role jaeger-viewer via group jaeger-users)."
echo "OTLP ingest (in-cluster only): jaeger-collector.jaeger.svc.cluster.local:4317 (gRPC) / :4318 (HTTP)."
