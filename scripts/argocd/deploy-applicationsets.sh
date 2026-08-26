#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Apply / refresh the explicit static ApplicationSets for an environment.
#
# An ApplicationSet is a GENERATOR that lives on the cluster and renders the
# per-component Argo CD Applications. The generators are plain, reviewable YAML
# under infrastructure/environments/<env>/applicationsets/ and are applied
# IMPERATIVELY — they are NOT themselves reconciled from git. So after editing a
# generator (e.g. adding a list element, toggling a product) you must re-apply it
# here for Argo CD to pick up the change. `argocd-sync.sh` only syncs the child
# Applications; it never re-applies the ApplicationSet resources.
#
# scripts/bootstrap/deploy-argo-cd.sh calls this as its final handover step. Run
# it standalone whenever you add/remove a product or refresh a generator, WITHOUT
# re-bootstrapping Argo CD itself.
#
# Usage:
#   scripts/argocd/deploy-applicationsets.sh [env]        # default: kind
#   ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh kind
#       -> rewrite every element's targetRevision to a pushed branch at apply.
#
# Env (optional, for local secret seeding):
#   OPENAI_API_KEY   seeds kagent-local-vault (ESO reads it) when the kagent
#                    ApplicationSet is present.
#   SEED_ONLY=1      skip applying the ApplicationSets (only seed local secrets).
#                    Used when the app-of-applicationsets self-manages them from
#                    git (bootstrap values applicationSets.selfManaged=true), so
#                    Argo CD — not kubectl — owns the generator resources.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
APPLICATIONSETS_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/applicationsets"
TARGET_REVISION="${ARGOCD_TARGET_REVISION:-}"
SEED_ONLY="${SEED_ONLY:-}"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

# --- kubeconfig selection (kind prefers ~/.kube/config_kind) -----------------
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

echo "Environment : $ENVIRONMENT"
[[ -n "$TARGET_REVISION" ]] && echo "Branch      : $TARGET_REVISION (ARGOCD_TARGET_REVISION override)"

# --- Apply the explicit static ApplicationSets ------------------------------
# Product definitions are plain YAML under environments/<env>/applicationsets/
# (NOT Helm-generated). Toggle a product by adding/removing its file.
# ARGOCD_TARGET_REVISION rewrites each element's targetRevision to a pushed branch.
if [[ -n "$SEED_ONLY" ]]; then
  echo "==> SEED_ONLY: skipping ApplicationSet apply (self-managed by Argo CD)."
elif [[ -d "$APPLICATIONSETS_DIR" ]]; then
  shopt -s nullglob
  found=""
  for f in "$APPLICATIONSETS_DIR"/*.yaml; do
    found=1
    echo "==> Applying ApplicationSet $(basename "$f")${TARGET_REVISION:+ (branch $TARGET_REVISION)}..."
    if [[ -n "$TARGET_REVISION" ]]; then
      TR="$TARGET_REVISION" yq '(.spec.generators[].list.elements[].targetRevision) = strenv(TR)' "$f" | kubectl apply -f -
    else
      kubectl apply -f "$f"
    fi
  done
  [[ -z "$found" ]] && echo "==> No ApplicationSet files in $APPLICATIONSETS_DIR."
else
  echo "==> No ApplicationSets dir ($APPLICATIONSETS_DIR); nothing to apply."
fi

# --- Auto-seed per-product "true secrets" from your LOCAL env ----------------
# ESO reads these (emulating a cloud vault) and materialises the workload Secret.
# Seeded for products whose ApplicationSet is present, so there is NO manual step.
# Values come from local env vars — never committed.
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

echo "Done. ApplicationSets applied for '$ENVIRONMENT'."
echo "Watch:   kubectl -n argocd get applicationsets,applications"
echo "Toggle products: add/remove files in $APPLICATIONSETS_DIR"
echo "Point at a branch: ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh $ENVIRONMENT"
