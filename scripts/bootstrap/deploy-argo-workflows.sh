#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the argo-workflows tier's OUT-OF-BAND secrets (standalone; normally automatic:
# scripts/argocd/deploy-applicationsets.sh runs it when kind-argo-workflows.yaml is
# active).
#
# Generates each value ONCE into Secret argo-workflows-system/argo-workflows-local-vault,
# which the kind ExternalSecrets of this tier read:
#   argo-workflows-oidc-client-secret  Keycloak client `argo-workflows` (argo-server)
#   argo-events-webhook-token          bearer token of the EventSource `webhook`
#
# dev/prod: no-op, the values live in AWS Secrets Manager.
#
# Usage:
#   scripts/bootstrap/deploy-argo-workflows.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="argo-workflows-system"
VAULT="argo-workflows-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> argo-workflows [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  exit 0
fi

# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
use_seed_cluster
wait_for_seed_namespace "$NAMESPACE" argo-workflows "$ENVIRONMENT"

echo "==> Ensuring argo-workflows vault keys (generated once)..."
ensure_vault "$NAMESPACE" "$VAULT"
seed_vault_key "$NAMESPACE" "$VAULT" argo-workflows-oidc-client-secret "$(openssl rand -hex 32)"
seed_vault_key "$NAMESPACE" "$VAULT" argo-events-webhook-token "$(openssl rand -hex 32)"
echo "Done. ExternalSecrets now materialise from $VAULT."
