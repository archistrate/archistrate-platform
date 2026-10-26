#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed Spark's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/spark/manifests/prereq), rendered by the spark
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-spark.yaml is active, so run it by hand only to (re)seed.
#
# It WAITS for the prereq wave to create the `spark` namespace, then seeds the
# local mock vault (Secret spark-local-vault) that the kind ExternalSecrets
# read. Every value is generated ONCE and kept on re-run, so each Keycloak
# client and its in-cluster consumer always agree:
#   spark-oidc-client-secret          KeycloakOIDCClient `spark` = the Polaris
#                                     catalog credential AND the Kafka SASL/PLAIN
#                                     password of every Spark job/Spark Connect
#   spark-history-oidc-client-secret  KeycloakOIDCClient `spark-history`
#                                     (History Server oauth2-proxy)
#   spark-history-cookie-secret       oauth2-proxy cookie secret (32 bytes)
#
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/spark (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-spark.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="spark"
VAULT="spark-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> spark [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/spark (keys: environments/${ENVIRONMENT}/spark/manifests/external-secrets.yaml)."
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

# --- /etc/hosts: History Server + Spark Connect via the shared kgateway -------
for HOST in spark.local spark-connect.local; do
  if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
    echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
    echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
  fi
done

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the spark ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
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

echo "==> Ensuring Spark vault keys (generated once)..."
seed_if_absent spark-oidc-client-secret "$(openssl rand -hex 32)"
seed_if_absent spark-history-oidc-client-secret "$(openssl rand -hex 32)"
# oauth2-proxy needs exactly 16, 24 or 32 bytes.
seed_if_absent spark-history-cookie-secret "$(openssl rand -hex 16)"

echo "Done. Argo CD manages Spark; ExternalSecrets now materialise from $VAULT."
echo "Next: scripts/bootstrap/sync-keycloak-realm.sh $ENVIRONMENT (grants the 'spark' service"
echo "account its Polaris realm role once the KeycloakOIDCClient exists)."
