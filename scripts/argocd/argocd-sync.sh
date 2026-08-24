#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Apply / sync the ArgoCD Application manifests for an environment.
#
# Applies infrastructure/releases/<env>-*.yaml to the cluster (registering the
# Applications with ArgoCD) and, if the argocd CLI is available and you are
# logged in, triggers a sync and waits for health.
#
# GitOps note: with automated sync enabled on the Applications, applying the
# release manifests is enough — ArgoCD reconciles the rest. The `argocd app
# sync` calls just make the first convergence synchronous/observable.
#
# Usage:
#   scripts/argocd/argocd-sync.sh [env]     # env defaults to kind
#
# Env:
#   ARGOCD_TARGET_REVISION=<branch>   (local/dev) point the env's COMPONENT
#     Applications at a pushed git branch instead of the revision baked into the
#     manifests (main), bypassing the app-of-apps root so its self-heal won't
#     revert the override. Reset by re-running WITHOUT the variable.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# LEGACY app-of-apps launcher. The app-of-apps manifests were preserved under
# releases/app_of_apps/ when the primary path moved to the ApplicationSet
# bootstrap chart (infrastructure/bootstrap). This script still lets you drive
# the app-of-apps tree if you switch back.
RELEASES="$REPO_ROOT/infrastructure/releases/app_of_apps"
ENV="${1:-kind}"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }

# --- kubeconfig selection (kind prefers ~/.kube/config_kind) -----------------
case "$ENV" in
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

shopt -s nullglob

# Prefer the highest-level entrypoint so ArgoCD enforces ordering top-down:
#   1. ROOT app-of-apps        <env>.yaml            (aggregates product parents)
#   2. product app-of-apps     <env>-<product>.yaml  (aggregates component apps)
#   3. individual component     <env>-<product>-<comp>.yaml
# Applying the root alone reconciles the entire tree; the lower tiers are
# fallbacks when a higher tier is absent.
ROOT="$RELEASES/${ENV}.yaml"
TARGET_REVISION="${ARGOCD_TARGET_REVISION:-}"

# Grouped roots (kind-platform / kind-data / kind-agents) REPLACE the old single
# <env>.yaml root for kind. Prefer them when present. dev/prod still use a single
# <env>.yaml root.
grouped=()
for g in "$RELEASES/${ENV}-platform.yaml" "$RELEASES/${ENV}-data.yaml" "$RELEASES/${ENV}-agents.yaml"; do
  [[ -f "$g" ]] && grouped+=("$g")
done

parents=()
components=()
for f in "$RELEASES/${ENV}-"*.yaml; do
  base="$(basename "$f" .yaml)"      # e.g. kind-postgres OR kind-postgres-operator
  rest="${base#${ENV}-}"             # e.g. postgres   OR postgres-operator
  # Skip grouped roots so they aren't mistaken for product parents.
  skip=""
  for g in "${grouped[@]}"; do [[ "$f" == "$g" ]] && skip=1; done
  [[ -n "$skip" ]] && continue
  if [[ "$rest" != *-* ]]; then parents+=("$f"); else components+=("$f"); fi
done

if [[ -n "$TARGET_REVISION" ]]; then
  # LOCAL/DEV override: apply the leaf component Applications directly with
  # targetRevision rewritten to a pushed branch. Bypass the app-of-apps root so
  # its self-heal doesn't revert the change back to git's baked-in revision.
  command -v yq >/dev/null 2>&1 || { echo "Error: yq is required for ARGOCD_TARGET_REVISION."; exit 1; }
  apps=("${components[@]}")
  echo "==> LOCAL OVERRIDE: '$ENV' component Applications -> revision '$TARGET_REVISION'"
  echo "    (bypassing the app-of-apps root; reset with: scripts/argocd/argocd-sync.sh $ENV)"
  if kubectl -n argocd get application "$ENV" >/dev/null 2>&1; then
    echo "    WARNING: app-of-apps '$ENV' exists and its self-heal will revert this override."
    echo "    Stop it first: kubectl -n argocd delete app $ENV --cascade=orphan  (and any ${ENV}-<product> parents)"
  fi
elif [[ -f "$ROOT" ]]; then
  apps=("$ROOT")
  echo "==> Registering ArgoCD ROOT app-of-apps for '$ENV':"
elif [[ ${#grouped[@]} -gt 0 ]]; then
  apps=("${grouped[@]}")
  echo "==> No single root; registering grouped roots for '$ENV':"
elif [[ ${#parents[@]} -gt 0 ]]; then
  apps=("${parents[@]}")
  echo "==> No root app; registering product app-of-apps parent(s) for '$ENV':"
else
  apps=("$RELEASES/${ENV}-"*.yaml)
  echo "==> No app-of-apps; registering individual Applications for '$ENV':"
fi

if [[ ${#apps[@]} -eq 0 ]]; then
  echo "Error: no release manifests found for env '$ENV' in $RELEASES."
  exit 1
fi

# Ensure the environment's AppProject exists before its Applications reference it.
PROJECT="$REPO_ROOT/infrastructure/projects/${ENV}.yaml"
if [[ -f "$PROJECT" ]]; then
  echo "==> Ensuring AppProject '${ENV}'"
  kubectl apply -f "$PROJECT"
fi

for a in "${apps[@]}"; do echo "    - ${a#$REPO_ROOT/}"; done

if [[ -n "$TARGET_REVISION" ]]; then
  for a in "${apps[@]}"; do
    TR="$TARGET_REVISION" yq '(.. | select(has("targetRevision")).targetRevision) = strenv(TR)' "$a" \
      | kubectl apply -f -
  done
else
  kubectl apply $(printf ' -f %q' "${apps[@]}")
fi

# Optional: drive a synchronous sync if the argocd CLI is configured.
if command -v argocd >/dev/null 2>&1 && argocd account get-user-info >/dev/null 2>&1; then
  # For an app-of-apps entrypoint this syncs the top app; descendants follow
  # their sync-waves (wave 0 operator+migrations, then wave 1 cluster).
  for a in "${apps[@]}"; do
    name="$(yq -r '.metadata.name' "$a" 2>/dev/null || basename "$a" .yaml)"
    echo "==> argocd sync $name"
    argocd app sync "$name" --prune || true
    argocd app wait "$name" --health --timeout 300 || true
  done
else
  echo "==> argocd CLI not logged in; Applications will reconcile via automated sync."
  echo "    Watch: kubectl -n argocd get applications | grep '^${ENV}'"
fi

