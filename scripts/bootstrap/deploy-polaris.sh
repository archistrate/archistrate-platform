#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed Polaris's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespace + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/polaris/manifests/prereq), rendered by the polaris
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-polaris.yaml is active, so run it by hand only to (re)seed.
#
# It WAITS for the prereq wave to create the `polaris` namespace, then seeds the
# local mock vault (Secret polaris-local-vault) that the kind ExternalSecrets
# read (manifests/external-secrets.yaml). Every value is generated ONCE and kept
# on re-run (rotating the root secret would orphan the bootstrapped principal):
#   root-client-secret        ROOT principal secret (realm POLARIS) — used by
#                             the bootstrap + config Jobs and as break-glass
#   token-broker-private.pem  RSA key pair signing Polaris-issued tokens,
#   token-broker-public.pem   shared by every replica
#
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry devenv-<env>/polaris (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-polaris.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="polaris"
VAULT="polaris-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> polaris [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry devenv-${ENVIRONMENT}/polaris (keys: environments/${ENVIRONMENT}/polaris/manifests/external-secrets.yaml)."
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

# --- /etc/hosts: Polaris REST API via the shared kgateway (127.0.0.1) --------
HOST="polaris.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the polaris ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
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

echo "==> Ensuring Polaris vault keys (generated once)..."
seed_if_absent root-client-secret "$(openssl rand -hex 32)"

if ! has_key token-broker-private.pem || ! has_key token-broker-public.pem; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/private.pem" 2>/dev/null
  openssl pkey -in "$tmp/private.pem" -pubout -out "$tmp/public.pem"
  kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge -p "{\"data\":{\
\"token-broker-private.pem\":\"$(base64 < "$tmp/private.pem" | tr -d '\n')\",\
\"token-broker-public.pem\":\"$(base64 < "$tmp/public.pem" | tr -d '\n')\"}}" >/dev/null
fi

echo "Done. Argo CD manages Polaris; ExternalSecrets now materialise from $VAULT."
echo "Break-glass root credential (realm POLARIS, client id 'root'):"
echo "  kubectl -n $NAMESPACE get secret $VAULT -o jsonpath='{.data.root-client-secret}' | base64 -d; echo"
