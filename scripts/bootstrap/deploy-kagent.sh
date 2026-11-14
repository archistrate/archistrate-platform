#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed kagent's OUT-OF-BAND secret (standalone; normally automatic).
#
# Namespace + Argo CD controller RBAC are now GitOps sync-wave "-2"
# prerequisites (environments/<env>/kagent/manifests/prereq), rendered by the
# kagent ApplicationSet. deploy-argo-cd.sh already auto-seeds this secret, so run
# this only to (re)seed it standalone: it WAITS for the Argo CD prereq wave to
# create the namespace, then seeds the TRUE secret Argo CD can't put in git — the
# OPENAI_API_KEY + OIDC secrets + kagent DB login passwords (kagent-local-vault,
# read by ExternalSecrets).
#
# Usage:
#   scripts/bootstrap/deploy-kagent.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
NAMESPACE="kagent"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }
[[ -f "$REGISTRY_FILE" ]] || { echo "Error: required file missing: $REGISTRY_FILE"; exit 1; }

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

# --- /etc/hosts entries so the kgateway HTTPRoutes resolve locally -----------
# kagent.local served by the shared gateway on 127.0.0.1. Also iam.local.
HOST="kagent.local"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  HOST_ENTRY="127.0.0.1   ${HOST}"
  echo "Adding '$HOST_ENTRY' to /etc/hosts..."
  echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
fi

# The namespace is a GitOps prereq (kagent ApplicationSet, sync-wave "-3"), NOT
# created here. Wait for Argo CD to create it before seeding the vault Secret.
echo "==> Waiting for namespace '$NAMESPACE' (created by the Argo CD prereq wave)..."
deadline=$((SECONDS + 180))
until kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; do
  if (( SECONDS >= deadline )); then
    echo "Error: namespace '$NAMESPACE' did not appear within 180s."
    echo "Bootstrap Argo CD + the kagent ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
    exit 1
  fi
  sleep 3
done

# kagent-local-vault is the local mock "vault" ESO reads; it holds the true
# out-of-band secrets Argo CD can't put in Git. Ensure it exists, then seed keys
# idempotently (merge, never clobber).
kubectl -n "$NAMESPACE" get secret kagent-local-vault >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic kagent-local-vault >/dev/null

# Generate the OIDC client/cookie secrets ONCE and keep them on re-run, so the
# kagent KeycloakOIDCClient and oauth2-proxy always resolve to matching values.
seed_if_absent() {
  kubectl -n "$NAMESPACE" get secret kagent-local-vault -o "jsonpath={.data.$1}" 2>/dev/null | grep -q . \
    || kubectl -n "$NAMESPACE" patch secret kagent-local-vault --type merge -p "{\"stringData\":{\"$1\":\"$2\"}}" >/dev/null
}

if [[ -n "${OPENAI_API_KEY:-}" ]]; then
  echo "==> Seeding OPENAI_API_KEY in kagent-local-vault..."
  kubectl -n "$NAMESPACE" patch secret kagent-local-vault --type merge \
    -p "{\"stringData\":{\"OPENAI_API_KEY\":\"$OPENAI_API_KEY\"}}" >/dev/null
else
  echo "==> OPENAI_API_KEY is not set; kagent-openai will remain unavailable until kagent-local-vault is seeded."
fi

echo "==> Ensuring kagent OIDC client/cookie secrets (generated once)..."
seed_if_absent kagent-oidc-client-secret "$(openssl rand -hex 32)"
# oauth2-proxy reads the cookie secret as raw bytes and requires exactly 16, 24,
# or 32 bytes. hex(16) = 32 ASCII chars = 32 bytes (a base64(32) value is 44
# chars/bytes and is rejected).
seed_if_absent kagent-oidc-cookie-secret "$(openssl rand -hex 16)"

# kagent 1.0 database logins (owner + readwrite), generated ONCE: the
# kagent-db-setup Sync-hook Job applies them to the logins and ESO renders the
# controller's connection strings from the same entries. Hex keeps them URL-safe.
echo "==> Ensuring kagent database login passwords (generated once)..."
seed_if_absent kagent-db-owner-password "$(openssl rand -hex 32)"
seed_if_absent kagent-db-readwrite-password "$(openssl rand -hex 32)"

echo "Done. OPENAI vault seeded; Argo CD manages kagent (namespace/RBAC are GitOps prereqs; image pull auth is node-level)."
echo "Install/observe: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
