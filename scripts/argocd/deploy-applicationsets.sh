#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Apply / refresh the explicit static ApplicationSets for an environment.
#
# An ApplicationSet is a GENERATOR that lives on the cluster and renders the
# per-component Argo CD Applications. The generators are plain, reviewable YAML
# under infrastructure/environments/<env>/applicationsets/. There are two modes:
#   * self-managed (DEFAULT, bootstrap applicationSets.selfManaged=true): the
#     `<env>-applicationsets` app-of-applicationsets reconciles them from git, so
#     edits flow via git push + sync — this script runs SEED_ONLY (secrets only).
#   * imperative (applicationSets.selfManaged=false): this script applies the
#     generators with kubectl, so after editing one you re-run it here.
# `argocd-app-of-apps-sync.sh` only syncs the child Applications; it never re-applies the
# ApplicationSet resources.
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
#   BOOTSTRAP_VALUES_EXTRA  extra bootstrap values files (colon-separated) whose
#                    applicationSets.include/exclude narrow the active tiers.
#   OPENAI_API_KEY   inherited by the kagent seeder (scripts/bootstrap/deploy-kagent.sh)
#                    to seed kagent-local-vault when the kagent ApplicationSet is active.
#   CLOUDFLARE_API_TOKEN  inherited by the cert-manager seeder (kind): public gateway
#                    certificate (scripts/bootstrap/deploy-cert-manager.sh).
#   SEED_ONLY=1      skip applying the ApplicationSets (only seed local secrets).
#   CNPG_ONLY=1      kind: run ONLY the CNPG generation/restore step, then exit.
#                    scripts/bootstrap/deploy-argo-cd.sh starts this in the
#                    background BEFORE installing Argo CD, so each database's
#                    generation is set before Argo CD can create its Cluster.
#   SKIP_CNPG=1      skip that step (deploy-argo-cd.sh already ran it).
#                    Used when the app-of-applicationsets self-manages them from
#                    git (bootstrap values applicationSets.selfManaged=true), so
#                    Argo CD — not kubectl — owns the generator resources.
#   SEED_NAMESPACE_TIMEOUT  seconds each seeder waits for its namespace
#                    (default 3600: the ApplicationSet waves create the last
#                    tiers' namespaces 20-30 min into a bootstrap).
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
APPLICATIONSETS_DIR="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/applicationsets"
TARGET_REVISION="${ARGOCD_TARGET_REVISION:-}"
SEED_ONLY="${SEED_ONLY:-}"
CNPG_ONLY="${CNPG_ONLY:-}"
SKIP_CNPG="${SKIP_CNPG:-}"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

# --- kubeconfig selection (kind prefers ~/.kube/config_kind) -----------------
case "$ENVIRONMENT" in
  kind) PREFERRED_KUBECONFIG="$HOME/.kube/config_kind" ;;
  *)    PREFERRED_KUBECONFIG="$HOME/.kube/config" ;;
esac
FALLBACK_KUBECONFIG="$HOME/.kube/config"
if [[ -n "${KUBECONFIG:-}" ]]; then
  : # an exported KUBECONFIG wins (e.g. ~/.kube/config-remote)
elif [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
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

# --- Subset filter (applicationSets.include/exclude from the bootstrap overlay) -
# Mirror the app-of-applicationsets' directory.include/exclude here so imperative
# apply AND local secret seeding act on the SAME set of products. Without this,
# the seeders key off file presence and would seed products the subset excludes.
# BOOTSTRAP_VALUES_EXTRA (colon-separated, last wins) is layered on values.yaml
# exactly as scripts/bootstrap/deploy-argo-cd.sh layers it (e.g. quickstart opt-outs).
BOOTSTRAP_VALUES=("$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/bootstrap/values.yaml")
IFS=: read -r -a _extra <<<"${BOOTSTRAP_VALUES_EXTRA:-}"
for f in ${_extra[@]+"${_extra[@]}"}; do
  [[ -z "$f" ]] && continue
  [[ -f "$f" ]] || { echo "Error: BOOTSTRAP_VALUES_EXTRA file not found: $f"; exit 1; }
  BOOTSTRAP_VALUES+=("$f")
done
merged_value() { yq ea -r ". as \$i ireduce ({}; . * \$i) | $1" "${BOOTSTRAP_VALUES[@]}"; }
INCLUDE_GLOB="$(merged_value '.applicationSets.include // ""' 2>/dev/null)"
EXCLUDE_GLOB="$(merged_value '.applicationSets.exclude // ""' 2>/dev/null)"
[[ "$INCLUDE_GLOB" == "null" ]] && INCLUDE_GLOB=""
[[ "$EXCLUDE_GLOB" == "null" ]] && EXCLUDE_GLOB=""

# Match a filename against a glob spec that may be one pattern or a brace list
# "{a.yaml,b.yaml}" (the shape Argo CD's directory.include accepts).
_matches_glob() {
  local name="$1" spec="$2" inner pat
  [[ -z "$spec" ]] && return 1
  inner="$spec"
  [[ "$spec" == \{*\} ]] && { inner="${spec#\{}"; inner="${inner%\}}"; }
  local IFS=,
  for pat in $inner; do
    pat="${pat//[[:space:]]/}"
    [[ -n "$pat" && "$name" == $pat ]] && return 0
  done
  return 1
}

# True if an ApplicationSet file is in the active subset (empty include = all;
# exclude wins), mirroring the bootstrap's directory.include/exclude.
is_active() {
  local name="$1"
  [[ -n "$EXCLUDE_GLOB" ]] && _matches_glob "$name" "$EXCLUDE_GLOB" && return 1
  [[ -z "$INCLUDE_GLOB" ]] && return 0
  _matches_glob "$name" "$INCLUDE_GLOB"
}

# --- Apply the explicit static ApplicationSets ------------------------------
# Product definitions are plain YAML under environments/<env>/applicationsets/
# (NOT Helm-generated). Toggle a product by adding/removing its file.
# ARGOCD_TARGET_REVISION rewrites each element's targetRevision to a pushed branch.
if [[ -n "$CNPG_ONLY" ]]; then
  : # CNPG step only (below)
elif [[ -n "$SEED_ONLY" ]]; then
  echo "==> SEED_ONLY: skipping ApplicationSet apply (self-managed by Argo CD)."
elif [[ -d "$APPLICATIONSETS_DIR" ]]; then
  shopt -s nullglob
  found=""
  for f in "$APPLICATIONSETS_DIR"/*.yaml; do
    found=1
    if ! is_active "$(basename "$f")"; then
      echo "==> Skipping $(basename "$f") (excluded by applicationSets.include/exclude)."
      continue
    fi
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

# --- kind: CNPG backup generations / restore-on-bootstrap ---------------------
# Before ANY database cluster is created, give each active app-owned CNPG
# database its own Barman archive generation and — if this host's RustFS data
# holds a completed backup — switch it to `mode: recovery` (helm valuesObject on
# its Application). deploy-argo-cd.sh runs this step (CNPG_ONLY=1) in the
# background before installing Argo CD, so it wins the race against Cluster
# creation. CNPG_RESTORE=0 starts every database empty. See
# scripts/bootstrap/cnpg-backups.sh.
if [[ -z "$SKIP_CNPG" ]] && [[ "$ENVIRONMENT" == "kind" ]] && [[ -f "$APPLICATIONSETS_DIR/kind-rustfs.yaml" ]] && is_active "kind-rustfs.yaml"; then
  DB_APPS=()
  for pair in keycloak:kind-keycloak-db kagent:kind-kagent-db monitoring:kind-monitoring-grafana-db \
              polaris:kind-polaris-db substrate:kind-substrate-db \
              agentregistry:kind-agentregistry-db; do
    asfile="${ENVIRONMENT}-${pair%%:*}.yaml"
    if [[ -f "$APPLICATIONSETS_DIR/$asfile" ]] && is_active "$asfile"; then DB_APPS+=("${pair#*:}"); fi
  done
  if ((${#DB_APPS[@]})); then
    bash "$REPO_ROOT/scripts/bootstrap/cnpg-backups.sh" bootstrap "${DB_APPS[@]}" \
      || echo "==> WARNING: CNPG generation setup failed; re-run scripts/bootstrap/cnpg-backups.sh bootstrap."
  fi
fi

[[ -n "$CNPG_ONLY" ]] && exit 0

# --- Auto-seed per-product "true secrets" via each product's dedicated seeder -
# Delegate to scripts/bootstrap/deploy-<product>.sh so the seeding logic (vault
# keys, namespace-wait, kind local-vault restore) lives in ONE place
# and can't drift. Run only for products whose ApplicationSet is present AND in
# the active subset (applicationSets.include/exclude): excluded products are
# never seeded, and since their prereq namespace is never created, the seeders'
# namespace-wait can't block. Local env (OPENAI_API_KEY, KUBECONFIG) is
# inherited by the child.
#
# The ApplicationSet waves create each tier only after the earlier tiers are
# Healthy, and a tier is only Healthy once its vault is seeded. So every seeder
# runs in parallel, each waiting up to SEED_NAMESPACE_TIMEOUT for its namespace,
# then restoring that namespace's saved vaults (kind) and seeding. Seeders never
# edit /etc/hosts (kind/scripts/lib-hosts.sh manages one block for all names).
# A seeder failure warns but never aborts the handover — re-run that product's
# seeder once its namespace exists.
SEED_PRODUCTS=()
for product in cert-manager keycloak rustfs agentgateway kafka argo-workflows substrate kagent opensearch polaris spark monitoring jaeger agentregistry; do
  asfile="${ENVIRONMENT}-${product}.yaml"
  if [[ -f "$APPLICATIONSETS_DIR/$asfile" ]] && is_active "$asfile" && [[ -f "$REPO_ROOT/scripts/bootstrap/deploy-${product}.sh" ]]; then
    SEED_PRODUCTS+=("$product")
  fi
done
SEED_PIDS=()
for product in ${SEED_PRODUCTS[@]+"${SEED_PRODUCTS[@]}"}; do
  echo "==> Seeding '$product' via scripts/bootstrap/deploy-${product}.sh (background)..."
  ( NAMESPACE_WAIT_TIMEOUT="${SEED_NAMESPACE_TIMEOUT:-3600}" \
      bash "$REPO_ROOT/scripts/bootstrap/deploy-${product}.sh" "$ENVIRONMENT" 2>&1 | sed "s/^/    [$product] /"
    exit "${PIPESTATUS[0]}" ) &
  SEED_PIDS+=($!)
done
for i in ${SEED_PIDS[@]+"${!SEED_PIDS[@]}"}; do
  wait "${SEED_PIDS[$i]}" \
    || echo "==> WARNING: seeding '${SEED_PRODUCTS[$i]}' failed; re-run scripts/bootstrap/deploy-${SEED_PRODUCTS[$i]}.sh once its namespace exists."
done

if [[ "$ENVIRONMENT" == "kind" ]]; then
  bash "$REPO_ROOT/scripts/bootstrap/local-vaults.sh" snapshot "$ENVIRONMENT" \
    || echo "==> WARNING: local vault snapshot failed; re-run scripts/bootstrap/local-vaults.sh snapshot."
fi

# --- Keycloak realm sync (existing realms) -----------------------------------
# KeycloakRealmImport only creates a realm; it never updates an existing one.
# Reconcile the products' realm roles/groups/scope mappings (and kind test
# users) from realm-import.yaml into a LIVE realm. --if-ready makes this a quick
# no-op on a fresh cluster (Keycloak not up yet => the import creates the realm
# complete); re-run scripts/bootstrap/sync-keycloak-realm.sh <env> any time.
if [[ -f "$APPLICATIONSETS_DIR/${ENVIRONMENT}-keycloak.yaml" ]] && is_active "${ENVIRONMENT}-keycloak.yaml"; then
  echo "==> Syncing Keycloak realm content (scripts/bootstrap/sync-keycloak-realm.sh --if-ready)..."
  bash "$REPO_ROOT/scripts/bootstrap/sync-keycloak-realm.sh" "$ENVIRONMENT" --if-ready \
    || echo "==> WARNING: realm sync failed; re-run scripts/bootstrap/sync-keycloak-realm.sh $ENVIRONMENT."
fi

echo "Done. ApplicationSets applied for '$ENVIRONMENT'."
echo "Watch:   kubectl -n argocd get applicationsets,applications"
echo "Toggle products: add/remove files in $APPLICATIONSETS_DIR"
echo "Point at a branch: ARGOCD_TARGET_REVISION=<branch> scripts/argocd/deploy-applicationsets.sh $ENVIRONMENT"
