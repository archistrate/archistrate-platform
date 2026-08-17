#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap Argo CD itself, then hand the environment over to GitOps.
#
# Argo CD cannot install itself, so this is the ONE manual step. It installs the
# vendored argo-cd chart with the environment values, wires the kgateway
# HTTPRoute, then applies the AppProject + ROOT app-of-apps so Argo CD manages
# everything else (postgres, external-secrets, ... and Argo CD itself).
#
#   chart   : infrastructure/charts/argo-cd
#   values  : infrastructure/environments/<env>/argo-cd/server-values.yaml
#   route   : infrastructure/environments/<env>/argo-cd/manifests/httproute.yaml
#   project : infrastructure/projects/<env>.yaml
#   root    : infrastructure/releases/<env>.yaml
#
# Topology: multi-tenant + HA + namespace-scoped, single-instance hub-and-spoke
# (see the values file). This is the CANONICAL installer — not to be confused
# with the legacy scripts/argocd/deploy-argo-cd.sh.
#
# Usage:
#   scripts/bootstrap/deploy-argo-cd.sh [environment]   # default: kind
#
# Prereqs: a running cluster + helm/kubectl/yq. For private-mirror image pulls
# export GHCR_USER + GHCR_TOKEN. For a PRIVATE GitOps repo, also export
# ARGOCD_REPO_TOKEN (+ ARGOCD_REPO_USER), or reuse the GHCR/GITHUB values above.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"

CHART="$REPO_ROOT/infrastructure/charts/argo-cd"
ENV_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/argo-cd"
VALUES_FILE="$ENV_DIR/server-values.yaml"
MANIFESTS="$ENV_DIR/manifests"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"
PROJECT="$REPO_ROOT/infrastructure/projects/${ENVIRONMENT}.yaml"
ROOT_APP="$REPO_ROOT/infrastructure/releases/${ENVIRONMENT}.yaml"

for f in "$CHART/Chart.yaml" "$VALUES_FILE" "$REGISTRY_FILE" "$PROJECT" "$ROOT_APP"; do
  [[ -f "$f" ]] || { echo "Error: required file missing: $f"; exit 1; }
done
command -v helm >/dev/null 2>&1 || { echo "Error: helm is required."; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

# --- kubeconfig selection ---------------------------------------------------
case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
REGISTRY_HOST="${TARGET%%/*}"

echo "Environment : $ENVIRONMENT"
echo "Chart       : $CHART (-f $(basename "$VALUES_FILE"))"

# --- Namespace + optional GHCR pull secret ----------------------------------
echo "==> Ensuring argocd namespace..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]]; then
  echo "==> Creating image pull secret '$PULL_SECRET_NAME' in argocd..."
  kubectl -n argocd create secret docker-registry "$PULL_SECRET_NAME" \
    --docker-server="$REGISTRY_HOST" --docker-username="$LOGIN_USER" \
    --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
    --dry-run=client -o yaml | kubectl apply -f -
else
  echo "==> No GHCR creds; assuming the mirror is public or the image is already pullable."
fi

# --- 1) Install Argo CD (vendored chart) ------------------------------------
echo "==> Installing Argo CD (chart)..."
helm upgrade --install argocd "$CHART" \
  --namespace argocd --create-namespace \
  -f "$VALUES_FILE" --wait --timeout 10m

echo "==> Waiting for argocd-server..."
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

# --- 1b) Controller RBAC (namespace-scoped install + narrow cluster grant) ---
# Applied out-of-band: Argo CD cannot create its own cluster grant (chicken-egg).
# See platforms/argo-cd/README.md ("Namespace-scoped RBAC").
if [[ -f "$MANIFESTS/rbac.yaml" ]]; then
  echo "==> Applying Argo CD controller RBAC (cluster grant + argocd-namespace Role)..."
  kubectl apply -f "$MANIFESTS/rbac.yaml"
fi

# --- 2) kgateway HTTPRoute --------------------------------------------------
if [[ -f "$MANIFESTS/httproute.yaml" ]]; then
  echo "==> Applying kgateway HTTPRoute..."
  kubectl apply -f "$MANIFESTS/httproute.yaml" || \
    echo "    warning: HTTPRoute not applied (kgateway / Gateway API CRDs may be absent)."
fi
if ! grep -q "argocd.local" /etc/hosts 2>/dev/null; then
  #echo "    NOTE: add '127.0.0.1 argocd.local' to /etc/hosts to reach the UI through the gateway."
  HOST_ENTRY="127.0.0.1   argocd.local"
  echo "Adding '$HOST_ENTRY' to /etc/hosts..."
  echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
  echo "Entry added successfully!"
fi

# --- 2b) Git repository credential (private GitOps repo) --------------------
# Argo CD must read the repo BEFORE it can sync anything — including any
# ExternalSecret that might later manage this very credential (chicken-and-egg).
# So it's a bootstrap-tier secret, created out-of-band here from an env var, the
# same way as the GHCR pull secret above. Token via ARGOCD_REPO_TOKEN (falls
# back to GHCR_TOKEN/GITHUB_TOKEN); username via ARGOCD_REPO_USER (falls back to
# GHCR_USER/GITHUB_ACTOR); repo URL from the root app unless ARGOCD_REPO_URL set.
REPO_URL="${ARGOCD_REPO_URL:-$(yq -r '.spec.source.repoURL // ""' "$ROOT_APP" 2>/dev/null)}"
REPO_USER="${ARGOCD_REPO_USER:-$LOGIN_USER}"
REPO_TOKEN="${ARGOCD_REPO_TOKEN:-$LOGIN_TOKEN}"
if [[ -n "$REPO_URL" && -n "$REPO_TOKEN" ]]; then
  REPO_SECRET_NAME="${ARGOCD_REPO_SECRET_NAME:-repo-$(basename "${REPO_URL%.git}")}"
  echo "==> Creating Argo CD repository credential '$REPO_SECRET_NAME' for $REPO_URL..."
  kubectl -n argocd create secret generic "$REPO_SECRET_NAME" \
    --from-literal=type=git \
    --from-literal=url="$REPO_URL" \
    --from-literal=username="${REPO_USER:-git}" \
    --from-literal=password="$REPO_TOKEN" \
    --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
    | kubectl apply -f -
else
  echo "==> No Argo CD repo credential (ARGOCD_REPO_TOKEN/GHCR_TOKEN unset or repoURL unresolved);"
  echo "    assuming the GitOps repo is public or a credential already exists."
fi

# --- 3) Hand over to GitOps: AppProject + ROOT app-of-apps -------------------
echo "==> Registering AppProject + ROOT app-of-apps ('$ENVIRONMENT')..."
kubectl apply -f "$PROJECT"
kubectl apply -f "$ROOT_APP"

echo "Done. Argo CD is installed and now manages the environment (including itself)."
echo "Admin password:"
echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo "UI (after /etc/hosts + kgateway): https://argocd.local"
echo "CLI: argocd login --insecure --grpc-web argocd.local --username admin"
