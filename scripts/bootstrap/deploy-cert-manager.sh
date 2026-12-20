#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the cert-manager tier's OUT-OF-BAND input on kind (standalone; normally
# run automatically by scripts/argocd/deploy-applicationsets.sh).
#
# With CLOUDFLARE_API_TOKEN, kind's gateway certificate is public (Let's Encrypt,
# DNS-01 via Cloudflare): once the cert-manager namespace exists this runs
# kind/scripts/deploy-cloudflare-dns-tls.sh, which waits for cert-manager, stores
# the Cloudflare token, applies the issuer and Certificate, and saves the result
# for the next rebuild. Without it (anyone but the archistrate.dev owner), the
# gateway keeps the per-machine local-CA certificate, which every OIDC client
# also trusts (trust-manager Bundle kind-gateway-ca).
#
# Env:
#   CLOUDFLARE_API_TOKEN   optional (Zone / DNS / Edit + Zone / Zone / Read on archistrate.dev)
#   KIND_PUBLIC_TLS=1      require it (the owner profile sets this)
# dev/prod: no-op (ACM or cert-manager with Route 53).
#
# Usage:
#   scripts/bootstrap/deploy-cert-manager.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="cert-manager"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> cert-manager: nothing to seed for '$ENVIRONMENT'."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }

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

# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
wait_for_seed_namespace "$NAMESPACE" cert-manager "$ENVIRONMENT"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  if [[ "${KIND_PUBLIC_TLS:-0}" == "1" ]]; then
    echo "Error: KIND_PUBLIC_TLS=1 but CLOUDFLARE_API_TOKEN is not set: the gateway keeps its local-CA"
    echo "       certificate. Export the token and re-run this script."
    exit 1
  fi
  echo "==> No CLOUDFLARE_API_TOKEN: the gateway keeps its local-CA certificate (trust it with"
  echo "    kind/scripts/use-cluster.sh trust-ca)."
  exit 0
fi

exec "$REPO_ROOT/kind/scripts/deploy-cloudflare-dns-tls.sh"
