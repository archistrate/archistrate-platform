#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the rustfs tier's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespace, Argo CD controller RBAC and storage are GitOps sync-wave "-2"
# prerequisites (environments/kind/rustfs/manifests/prereq), rendered by the
# kind-rustfs ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs
# this seeder when kind-rustfs.yaml is active, so run it by hand only to (re)seed.
#
# It adds rustfs.kind.archistrate.dev to /etc/hosts, WAITS for the prereq wave to create the
# `rustfs` namespace, then seeds the local mock vault Secrets the
# ExternalSecrets read (manifests/external-secrets.yaml). Every value is
# generated ONCE and kept on re-run:
#   rustfs-local-vault             root-access-key / root-secret-key (server +
#                                  the rustfs-iam Job only)
#   rustfs-oidc-local-vault        oidc-client-secret (Keycloak client rustfs)
#   rustfs-iam-<user>-local-vault  secret-key of each least-privilege IAM user
#                                  in manifests/iam.yaml grants.txt (one Secret
#                                  per user so consumers get only their own)
# plus Secret rustfs-oidc-ca, RustFS's outbound trust for https://iam.kind.archistrate.dev:
# the local kind CA that signs the fallback kgateway cert (ca.crt) + the Let's Encrypt
# roots (Step 0.7's public gateway cert) + this cluster's CA (the Kubernetes
# API server = the ServiceAccount issuer for workload STS). Re-run after a
# recreate: the cluster CA is new each time.
#
# The vault Secrets are persisted across kind recreates by
# scripts/bootstrap/local-vaults.sh (like AWS Secrets Manager outliving an EKS
# cluster). Without that, a recreate generates NEW keys while the object data
# (local_mount/rustfs-data) persists — also fine: RustFS reads its root keys
# from the environment, and the rustfs-iam Job re-sets every IAM user's secret
# key from the vault on its next sync.
#
# rustfs is kind-only: dev/prod use AWS S3 (this script exits as a no-op).
#
# Usage:
#   scripts/bootstrap/deploy-rustfs.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="rustfs"
VAULT="rustfs-local-vault"
# IAM users declared in environments/kind/rustfs/manifests/iam.yaml (grants.txt).
# Only clients that cannot use web identity (STS) have static users.
IAM_USERS=(polaris)

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> rustfs [$ENVIRONMENT]: nothing to seed — rustfs is kind-only (dev/prod use AWS S3)."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }

# Written by kind/scripts/deploy-kgateway.sh (same TLS_DIR default).
TLS_DIR="${TLS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls}"
GATEWAY_CA="${GATEWAY_CA:-$TLS_DIR/ca.crt}"
PUBLIC_ROOTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/kind/certs/letsencrypt-roots.pem"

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

# --- /etc/hosts: RustFS console via the shared kgateway (127.0.0.1) ----------
HOST="rustfs.kind.archistrate.dev"
if ! grep -qE "[[:space:]]${HOST}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
  echo "Adding '127.0.0.1   ${HOST}' to /etc/hosts..."
  echo "127.0.0.1   ${HOST}" | sudo tee -a /etc/hosts > /dev/null
fi

# Wait for the namespace, then restore its saved local vaults (seed-namespace.sh).
# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
wait_for_seed_namespace "$NAMESPACE" rustfs "$ENVIRONMENT"

has_key() {  # <vault> <key>
  kubectl -n "$NAMESPACE" get secret "$1" -o "jsonpath={.data.${2//./\\.}}" 2>/dev/null | grep -q .
}

seed_if_absent() {  # <vault> <key> <value>
  kubectl -n "$NAMESPACE" get secret "$1" >/dev/null 2>&1 \
    || kubectl -n "$NAMESPACE" create secret generic "$1" >/dev/null
  has_key "$1" "$2" || kubectl -n "$NAMESPACE" patch secret "$1" --type merge \
    -p "{\"data\":{\"$2\":\"$(printf '%s' "$3" | base64 | tr -d '\n')\"}}" >/dev/null
}

secret_key() { openssl rand -base64 30 | tr -d '/+=\n' | cut -c1-40; }

echo "==> Ensuring rustfs vault keys (generated once)..."
# AWS-shaped: 20-char access key, 40-char secret key.
seed_if_absent "$VAULT" root-access-key "$(openssl rand -hex 10 | tr '[:lower:]' '[:upper:]')"
seed_if_absent "$VAULT" root-secret-key "$(secret_key)"
seed_if_absent rustfs-oidc-local-vault oidc-client-secret "$(openssl rand -hex 32)"
for user in "${IAM_USERS[@]}"; do
  seed_if_absent "rustfs-iam-${user}-local-vault" secret-key "$(secret_key)"
done

echo "==> Publishing RustFS outbound trust (Secret rustfs-oidc-ca: local kind CA + Let's Encrypt roots + cluster CA)..."
TRUST="$(grep -v '^#' "$PUBLIC_ROOTS")"$'\n'"$(kubectl -n "$NAMESPACE" get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}')"
if [[ -s "$GATEWAY_CA" ]]; then
  TRUST="$(cat "$GATEWAY_CA")"$'\n'"$TRUST"
else
  echo "    $GATEWAY_CA not found (run kind/scripts/deploy-kgateway.sh): console SSO cannot reach https://iam.kind.archistrate.dev until re-seeded."
fi
OLD_TRUST="$(kubectl -n "$NAMESPACE" get secret rustfs-oidc-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d 2>/dev/null || true)"
if [[ "$OLD_TRUST" != "$TRUST" ]]; then
  kubectl -n "$NAMESPACE" create secret generic rustfs-oidc-ca --from-literal=ca.crt="$TRUST" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # RustFS reads its trust bundle at startup (no-op before it is deployed).
  kubectl -n "$NAMESPACE" rollout restart deployment/rustfs >/dev/null 2>&1 || true
fi

echo "Done. Argo CD manages rustfs; ExternalSecrets now materialise from the rustfs vault Secrets."
echo "Workload STS: projected ServiceAccount token (audience rustfs-sts) -> AssumeRoleWithWebIdentity on the S3 endpoint."
echo "S3 endpoint (in-cluster only): https://rustfs-svc.rustfs.svc.cluster.local:9000 (path-style, us-east-1, platform CA)."
echo "Console: https://rustfs.kind.archistrate.dev (Keycloak SSO; realm role rustfs-admin via group rustfs-admins)."
