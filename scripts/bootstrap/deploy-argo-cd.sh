#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap Argo CD via the `infrastructure/bootstrap` Helm chart, then hand the
# environment over to GitOps ApplicationSets.
#
# This is the ONE manual step. Instead of the old imperative helm+kubectl flow,
# a single umbrella chart:
#   * installs Argo CD itself (vendored argo-cd subchart),
#   * renders the AppProject + controller cluster RBAC + kgateway HTTPRoute
#     (the handover objects Argo CD can't create for itself);
# then this script applies the explicit, static ApplicationSets from:
#         infrastructure/environments/<env>/applicationsets/
#   (one file per tier; toggle a product by adding/removing its file or
#    commenting elements, branch-pin via each element's targetRevision).
#
# From that point Argo CD reconciles everything (namespaces + per-namespace RBAC
# are now GitOps sync-wave "-2" prerequisites, NOT script steps).
#
#   chart  : infrastructure/bootstrap
#   values : infrastructure/environments/<env>/bootstrap/values.yaml
#
# Usage:
#   scripts/bootstrap/deploy-argo-cd.sh [environment]        # default: kind
#   ARGOCD_TARGET_REVISION=<branch> scripts/bootstrap/deploy-argo-cd.sh kind
#       -> point ALL generated Applications at a pushed branch (rewrites every
#          static ApplicationSet element's targetRevision at apply, no edit).
#
# Prereqs: a running cluster + helm/kubectl/yq. For private-mirror image pulls
# export GHCR_USER + GHCR_TOKEN. For a PRIVATE GitOps repo, also export
# ARGOCD_REPO_TOKEN (+ ARGOCD_REPO_USER), or reuse the GHCR/GITHUB values above.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"

CHART="$REPO_ROOT/infrastructure/bootstrap"
VALUES_FILE="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/bootstrap/values.yaml"
APPLICATIONSETS_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/applicationsets"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

for f in "$CHART/Chart.yaml" "$VALUES_FILE" "$REGISTRY_FILE"; do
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

LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
TARGET_REVISION="${ARGOCD_TARGET_REVISION:-}"

echo "Environment : $ENVIRONMENT"
echo "Chart       : $CHART (-f $(basename "$VALUES_FILE"))"
[[ -n "$TARGET_REVISION" ]] && echo "Branch      : $TARGET_REVISION (ARGOCD_TARGET_REVISION override)"

# --- Namespace -------------------------------------------------------------
# Image pull auth is NODE-LEVEL (kubelet config.json set by deploy-kind.sh), so
# no argocd pull secret is created here.
echo "==> Ensuring argocd namespace..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

# --- Vendor the argo-cd subchart into the bootstrap chart --------------------
echo "==> helm dependency build (vendor argo-cd subchart)..."
helm dependency build "$CHART" >/dev/null

# --- Install the bootstrap chart (Argo CD + AppProject + RBAC + HTTPRoute +
#     ApplicationSets). Helm installs the argo-cd CRDs before the AppProject/
#     ApplicationSet custom resources in the same release. --------------------
HELM_ARGS=(upgrade --install argocd "$CHART"
  --namespace argocd --create-namespace
  -f "$VALUES_FILE" --wait --timeout 10m)
if [[ -n "$TARGET_REVISION" ]]; then
  HELM_ARGS+=(--set "global.targetRevision=$TARGET_REVISION")
fi
echo "==> helm ${HELM_ARGS[*]}"
helm "${HELM_ARGS[@]}"

echo "==> Waiting for argocd-server..."
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

# --- /etc/hosts entry so the kgateway HTTPRoute resolves locally -------------
if ! grep -q "argocd.local" /etc/hosts 2>/dev/null; then
  HOST_ENTRY="127.0.0.1   argocd.local"
  echo "Adding '$HOST_ENTRY' to /etc/hosts..."
  echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
  echo "Entry added successfully!"
fi

# --- Git repository credential (private GitOps repo) ------------------------
# Argo CD must read the repo BEFORE it can sync anything. Bootstrap-tier secret,
# created out-of-band here from an env var (same as the GHCR pull secret).
REPO_URL="${ARGOCD_REPO_URL:-$(yq -r '.global.repoURL // ""' "$VALUES_FILE" 2>/dev/null)}"
[[ -z "$REPO_URL" || "$REPO_URL" == "null" ]] && REPO_URL="$(yq -r '.global.repoURL // ""' "$CHART/values.yaml" 2>/dev/null)"
REPO_USER="${ARGOCD_REPO_USER:-$LOGIN_USER}"
REPO_TOKEN="${ARGOCD_REPO_TOKEN:-$LOGIN_TOKEN}"
if [[ -n "$REPO_URL" && "$REPO_URL" != "null" && -n "$REPO_TOKEN" ]]; then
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

# --- Apply the explicit static ApplicationSets ------------------------------
# Product definitions are plain, reviewable YAML under
# environments/<env>/applicationsets/ (NOT Helm-generated). Toggle a product by
# adding/removing its file. ARGOCD_TARGET_REVISION rewrites each element's
# targetRevision to a pushed branch.
if [[ -d "$APPLICATIONSETS_DIR" ]]; then
  shopt -s nullglob
  for f in "$APPLICATIONSETS_DIR"/*.yaml; do
    echo "==> Applying ApplicationSet $(basename "$f")${TARGET_REVISION:+ (branch $TARGET_REVISION)}..."
    if [[ -n "$TARGET_REVISION" ]]; then
      TR="$TARGET_REVISION" yq '(.spec.generators[].list.elements[].targetRevision) = strenv(TR)' "$f" | kubectl apply -f -
    else
      kubectl apply -f "$f"
    fi
  done
else
  echo "==> No ApplicationSets dir ($APPLICATIONSETS_DIR); nothing to apply."
fi

# --- Auto-seed per-product "true secrets" from your LOCAL env ----------------
# ESO reads these (emulating a cloud vault) and materialises the workload Secret.
# Seeded for products whose ApplicationSet is present, so there is NO manual
# step. Values come from local env vars — never committed.
if [[ -f "$APPLICATIONSETS_DIR/${ENVIRONMENT}-kagent.yaml" ]]; then
  if [[ -n "${OPENAI_API_KEY:-}" ]]; then
    echo "==> Seeding kagent-local-vault (OPENAI_API_KEY) for ESO..."
    kubectl create namespace kagent --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl -n kagent create secret generic kagent-local-vault \
      --from-literal=OPENAI_API_KEY="$OPENAI_API_KEY" \
      --dry-run=client -o yaml | kubectl apply -f -
  else
    echo "==> WARNING: kagent ApplicationSet present but OPENAI_API_KEY not set."
    echo "    kagent-openai will NOT materialise. Export OPENAI_API_KEY and re-run."
  fi
fi

# kafka: broker /etc/hosts entries for host->broker connectivity (host config,
# not a cluster object). Added automatically when the kafka ApplicationSet is present.
if [[ -f "$APPLICATIONSETS_DIR/${ENVIRONMENT}-kafka.yaml" ]]; then
  for host in kafka.local kafka-broker-0.local kafka-broker-1.local kafka-broker-2.local \
              kafka-oauth.local kafka-oauth-broker-0.local kafka-oauth-broker-1.local kafka-oauth-broker-2.local; do
    if ! grep -qE "[[:space:]]${host}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
      echo "==> Adding 127.0.0.1 $host to /etc/hosts (kafka)..."
      echo "127.0.0.1 $host" | sudo tee -a /etc/hosts >/dev/null
    fi
  done
fi

echo "Done. Argo CD is installed and now manages the environment via ApplicationSets."
echo "Watch:   kubectl -n argocd get applicationsets,applications"
echo "Toggle products: add/remove files in $APPLICATIONSETS_DIR"
echo "Point at a branch: ARGOCD_TARGET_REVISION=<branch> scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
echo "Admin password:"
echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo "UI (after /etc/hosts + kgateway): https://argocd.local"
echo "CLI: argocd login --insecure --grpc-web argocd.local --username admin"
