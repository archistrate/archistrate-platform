#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed the kafka tier's OUT-OF-BAND secrets (standalone; normally automatic:
# scripts/argocd/deploy-applicationsets.sh runs it when kind-kafka.yaml is
# active).
#
# Generates each value ONCE into Secret kafka/kafka-local-vault,
# which the kind ExternalSecrets of this tier read:
#   kafka-app-oidc-client-secret  Keycloak client `kafka-app`
#
# dev/prod: no-op, the values live in AWS Secrets Manager.
#
# Usage:
#   scripts/bootstrap/deploy-kafka.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="kafka"
VAULT="kafka-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> kafka [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  exit 0
fi

# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
use_seed_cluster
wait_for_seed_namespace "$NAMESPACE" kafka "$ENVIRONMENT"

echo "==> Ensuring kafka vault keys (generated once)..."
ensure_vault "$NAMESPACE" "$VAULT"
seed_vault_key "$NAMESPACE" "$VAULT" kafka-app-oidc-client-secret "$(openssl rand -hex 32)"
echo "Done. ExternalSecrets now materialise from $VAULT."
