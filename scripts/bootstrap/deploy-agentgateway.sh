#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the agentgateway tier's OUT-OF-BAND secrets (standalone; normally automatic:
# scripts/argocd/deploy-applicationsets.sh runs it when kind-agentgateway.yaml is
# active).
#
# Generates each value ONCE into Secret agentgateway/agentgateway-local-vault,
# which the kind ExternalSecrets of this tier read:
#   agentgateway-oidc-client-secret     Keycloak client `agentgateway`
#   agentgateway-ui-oidc-client-secret  Keycloak client `agentgateway-ui` (oauth2-proxy)
#   agentgateway-ui-cookie-secret       oauth2-proxy cookie secret (32 bytes)
#
# dev/prod: no-op, the values live in AWS Secrets Manager.
#
# Usage:
#   scripts/bootstrap/deploy-agentgateway.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="agentgateway"
VAULT="agentgateway-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> agentgateway [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  exit 0
fi

# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
use_seed_cluster
wait_for_seed_namespace "$NAMESPACE" agentgateway "$ENVIRONMENT"

echo "==> Ensuring agentgateway vault keys (generated once)..."
ensure_vault "$NAMESPACE" "$VAULT"
seed_vault_key "$NAMESPACE" "$VAULT" agentgateway-oidc-client-secret "$(openssl rand -hex 32)"
seed_vault_key "$NAMESPACE" "$VAULT" agentgateway-ui-oidc-client-secret "$(openssl rand -hex 32)"
# oauth2-proxy requires a 16/24/32-byte cookie secret: 16 random bytes as hex = 32 chars.
seed_vault_key "$NAMESPACE" "$VAULT" agentgateway-ui-cookie-secret "$(openssl rand -hex 16)"
echo "Done. ExternalSecrets now materialise from $VAULT."
