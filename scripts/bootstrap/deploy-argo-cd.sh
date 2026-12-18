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
#          Forces applicationSets.selfManaged=false: a self-managed generator app
#          would reconcile the elements back to their git value (main). After
#          the merge, return to self-managed GitOps with this script's helm
#          step (no override), then run `scripts/bootstrap/cnpg-backups.sh
#          reapply`: the revision change drops each database's backup
#          generation (Argo CD replaces the whole sources list).
#
# Kubeconfig: an exported KUBECONFIG wins (e.g. ~/.kube/config-remote); else
# ~/.kube/config_kind (kind) or ~/.kube/config.
# Prereqs: a running cluster + helm/kubectl/yq. For private-mirror image pulls
# export GHCR_USER + GHCR_TOKEN. The GitOps repo is private, so ARGOCD_REPO_TOKEN
# (fine-grained, read-only; + optional ARGOCD_REPO_USER) is REQUIRED; the script
# fails without it. Set ARGOCD_REPO_PUBLIC=1 only for a public repo.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"

CHART="$REPO_ROOT/infrastructure/bootstrap"
VALUES_FILE="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/bootstrap/values.yaml"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

for f in "$CHART/Chart.yaml" "$VALUES_FILE" "$REGISTRY_FILE"; do
  [[ -f "$f" ]] || { echo "Error: required file missing: $f"; exit 1; }
done
command -v helm >/dev/null 2>&1 || { echo "Error: helm is required."; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

# --- kubeconfig selection ---------------------------------------------------
# An exported KUBECONFIG wins (e.g. ~/.kube/config-remote for a kind cluster on
# another machine); otherwise the per-environment default, then ~/.kube/config.
case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -n "${KUBECONFIG:-}" ]]; then
  echo "Using KUBECONFIG=$KUBECONFIG (from the environment)"
elif [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
  export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
  echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
  export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
  echo "Error: no valid kubeconfig with a current context was found."; exit 1
fi
kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

TARGET_REVISION="${ARGOCD_TARGET_REVISION:-}"

echo "Environment : $ENVIRONMENT"
echo "Chart       : $CHART (-f $(basename "$VALUES_FILE"))"
[[ -n "$TARGET_REVISION" ]] && echo "Branch      : $TARGET_REVISION (ARGOCD_TARGET_REVISION override)"

# --- Namespace -------------------------------------------------------------
# Image pull auth is NODE-LEVEL (kubelet config.json set by deploy-kind.sh), so
# no argocd pull secret is created here.
echo "==> Ensuring argocd namespace..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

# --- Git repository credential (private GitOps repo) ------------------------
# Argo CD must read the repo BEFORE it can sync anything. Bootstrap-tier secret,
# created out-of-band here from an env var (same as the GHCR pull secret).
# Created BEFORE the Helm install: Argo CD picks repository Secrets up live, so
# it syncs as soon as its controller is up. Created after `helm --wait` (which
# waits for the serial redis-ha StatefulSet), every repo read failed for ~4 min
# and the first sync waited for the next retry — ~6 min with nothing deploying.
REPO_URL="${ARGOCD_REPO_URL:-$(yq -r '.global.repoURL // ""' "$VALUES_FILE" 2>/dev/null)}"
[[ -z "$REPO_URL" || "$REPO_URL" == "null" ]] && REPO_URL="$(yq -r '.global.repoURL // ""' "$CHART/values.yaml" 2>/dev/null)"
REPO_USER="${ARGOCD_REPO_USER:-git}"
REPO_TOKEN="${ARGOCD_REPO_TOKEN:-}"
# No GHCR/GITHUB token fallback: the archistrate org rejects classic PATs that
# live over 366 days, so a reused GHCR PAT fails Git reads only after Argo CD is up.
if [[ "${ARGOCD_REPO_PUBLIC:-0}" == "1" ]]; then
  echo "==> ARGOCD_REPO_PUBLIC=1: no Argo CD repo credential created (public GitOps repo)."
elif [[ -z "$REPO_URL" || "$REPO_URL" == "null" ]]; then
  echo "Error: could not resolve global.repoURL from $VALUES_FILE or $CHART/values.yaml." >&2
  exit 1
elif [[ -z "$REPO_TOKEN" ]]; then
  echo "Error: ARGOCD_REPO_TOKEN is not set." >&2
  echo "  Export a fine-grained, read-only token (owner archistrate, Contents: read, <= 366 days)" >&2
  echo "  for $REPO_URL, or set ARGOCD_REPO_PUBLIC=1 if the repo is public." >&2
  exit 1
else
  REPO_SECRET_NAME="${ARGOCD_REPO_SECRET_NAME:-repo-$(basename "${REPO_URL%.git}")}"
  echo "==> Creating Argo CD repository credential '$REPO_SECRET_NAME' for $REPO_URL..."
  kubectl -n argocd create secret generic "$REPO_SECRET_NAME" \
    --from-literal=type=git \
    --from-literal=url="$REPO_URL" \
    --from-literal=username="$REPO_USER" \
    --from-literal=password="$REPO_TOKEN" \
    --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
    | kubectl apply -f -
fi

# --- kind: CNPG archive generations / restore, BEFORE Argo CD can sync -------
# Each kind database's archive generation (and restore-from-backup choice) is
# set on its Argo CD Application, and must be set before Argo CD creates the
# Cluster: a Cluster created first starts EMPTY instead of restored. Argo CD
# syncs within a minute of starting, while `helm --wait` below takes minutes,
# so start the step now, in the background; it waits for each database
# Application to appear and patches it within seconds. Timeout 60 min: with
# the ApplicationSet waves, the last databases (wave 6) appear ~25+ min in.
CNPG_PID=""
if [[ "$ENVIRONMENT" == "kind" ]]; then
  echo "==> Starting the CNPG generation/restore step in the background..."
  ( CNPG_BOOTSTRAP_TIMEOUT="${CNPG_BOOTSTRAP_TIMEOUT:-3600}" CNPG_ONLY=1 \
      "$REPO_ROOT/scripts/argocd/deploy-applicationsets.sh" "$ENVIRONMENT" 2>&1 | sed 's/^/    [cnpg] /' ) &
  CNPG_PID=$!
fi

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
  HELM_ARGS+=(--set "global.targetRevision=$TARGET_REVISION" --set applicationSets.selfManaged=false)
fi
echo "==> helm ${HELM_ARGS[*]}"
helm "${HELM_ARGS[@]}"

echo "==> Waiting for argocd-server..."
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

# --- /etc/hosts entries so the kgateway HTTPRoutes resolve locally -----------
# Argo CD (cd.argo.kind.archistrate.dev) plus the Argo Workflows/Events subdomains, all served
# by the shared gateway on 127.0.0.1. Also iam.kind.archistrate.dev, agentgateway.kind.archistrate.dev,
# opensearch.kind.archistrate.dev, polaris.kind.archistrate.dev (Iceberg REST catalog), spark.kind.archistrate.dev (Spark
# History Server), spark-connect.kind.archistrate.dev (Spark Connect gRPC), grafana.kind.archistrate.dev
# (Grafana, monitoring tier), jaeger.kind.archistrate.dev (Jaeger UI, jaeger tier) and
# agentregistry.kind.archistrate.dev (Agent Registry UI/API, agentregistry tier).
for host in cd.argo.kind.archistrate.dev workflows.argo.kind.archistrate.dev events.argo.kind.archistrate.dev iam.kind.archistrate.dev agentgateway.kind.archistrate.dev opensearch.kind.archistrate.dev polaris.kind.archistrate.dev spark.kind.archistrate.dev spark-connect.kind.archistrate.dev grafana.kind.archistrate.dev jaeger.kind.archistrate.dev agentregistry.kind.archistrate.dev; do
  if ! grep -qE "[[:space:]]${host}([[:space:]]|$)" /etc/hosts 2>/dev/null; then
    HOST_ENTRY="127.0.0.1   ${host}"
    echo "Adding '$HOST_ENTRY' to /etc/hosts..."
    echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
  fi
done

# --- Hand over to GitOps: ApplicationSets -----------------------------------
# The ApplicationSet generators are either self-managed by an Argo CD
# app-of-applicationsets (bootstrap values applicationSets.selfManaged=true, the
# default — Argo reconciles them from git) or applied imperatively. Either way,
# the dedicated script also seeds the per-product LOCAL secrets that Argo cannot
# (kagent vault, kafka /etc/hosts). ARGOCD_TARGET_REVISION / OPENAI_API_KEY are
# inherited via the env. When self-managed, run it seed-only so kubectl does not
# fight Argo for ownership of the generator resources. The seeders run in
# parallel, each waiting for its tier's namespace, so this step lasts until the
# last ApplicationSet wave has started (~30 min on a fresh kind build).
SELF_MANAGED="$(yq -r '.applicationSets.selfManaged // true' "$VALUES_FILE" 2>/dev/null)"
[[ -n "$TARGET_REVISION" ]] && SELF_MANAGED=false
SKIP_CNPG_STEP=""; [[ -n "$CNPG_PID" ]] && SKIP_CNPG_STEP=1
if [[ "$SELF_MANAGED" == "true" ]]; then
  echo "==> ApplicationSets self-managed by Argo CD; seeding local secrets only..."
  SKIP_CNPG="$SKIP_CNPG_STEP" SEED_ONLY=1 "$REPO_ROOT/scripts/argocd/deploy-applicationsets.sh" "$ENVIRONMENT"
else
  echo "==> Applying ApplicationSets imperatively (scripts/argocd/deploy-applicationsets.sh)..."
  SKIP_CNPG="$SKIP_CNPG_STEP" "$REPO_ROOT/scripts/argocd/deploy-applicationsets.sh" "$ENVIRONMENT"
fi
if [[ -n "$CNPG_PID" ]]; then
  echo "==> Waiting for the background CNPG generation/restore step..."
  wait "$CNPG_PID" || echo "==> WARNING: CNPG generation step failed; re-run scripts/bootstrap/cnpg-backups.sh bootstrap."
fi

echo "Done. Argo CD is installed and now manages the environment via ApplicationSets."
if [[ "$SELF_MANAGED" == "true" ]]; then
  echo "ApplicationSets are self-managed: edit a generator + git push, then sync"
  echo "  the '${ENVIRONMENT}-applicationsets' Application (or wait for auto-sync)."
else
  echo "Re-apply/toggle ApplicationSets without re-bootstrapping:"
  echo "  scripts/argocd/deploy-applicationsets.sh $ENVIRONMENT"
fi
echo "Admin password:"
echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo "UI (after /etc/hosts + kgateway): https://cd.argo.kind.archistrate.dev"
echo "CLI: argocd login --insecure --grpc-web cd.argo.kind.archistrate.dev --username admin"
