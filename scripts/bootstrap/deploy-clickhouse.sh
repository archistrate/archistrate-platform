#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed ClickHouse's OUT-OF-BAND secrets (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/<env>/clickhouse/manifests/prereq), rendered by the clickhouse
# ApplicationSet. scripts/argocd/deploy-applicationsets.sh auto-runs this seeder
# when kind-clickhouse.yaml is active, so run it by hand only to (re)seed.
#
# It WAITS for the prereq wave to create the `clickhouse` namespace, then seeds
# the local mock vault (Secret clickhouse-local-vault) that the kind
# ExternalSecrets read (manifests/external-secrets.yaml). Every value is
# generated ONCE and kept on re-run:
#   default-password           built-in user `default` (inside the pods only)
#   platform-admin-password    access Job and break-glass user platform_admin
#   platform-smoke-password    SQL user platform_smoke (scripts/clickhouse/check.sh)
#   platform-backup-password   SQL user platform_backup (CronJob clickhouse-backup)
#   grafana-password           SQL user grafana (Grafana's data source)
#   ex11-markets-password, ex11-markets-ch-sink-password, ex11-markets-connect-password,
#   ex11-markets-console-password
#                              SQL users of the Kafka lab (workloads 11-kafka-markets)
#   user-steve-password        personal SQL user (DBeaver, clickhouse-client)
#   oidc-client-secret         Keycloak client `clickhouse` (Kafka, Polaris)
#   interserver-password       replication between the servers
#   management-password        the operator's own SQL user
#   cluster-secret             distributed queries between the servers
#   keeper-identity-password   NEVER change it: Keeper's data is readable only
#                              with the identity that wrote it
#   collection-name-salt       NEVER change it while Kafka tables exist: part of
#                              the name of every Kafka collection, and of the
#                              backup and lake collections
#   named-collections-key      NEVER change it: AES key of the named collections
#                              in Keeper (32 hex characters)
#
# dev/prod do NOT use this script (it exits as a no-op there): the same keys
# live in the AWS Secrets Manager entry archistrate-<env>/clickhouse (shared
# ClusterSecretStore).
#
# Usage:
#   scripts/bootstrap/deploy-clickhouse.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

ENVIRONMENT="${1:-kind}"
NAMESPACE="clickhouse"
VAULT="clickhouse-local-vault"

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> clickhouse [$ENVIRONMENT]: nothing to seed — secrets come from AWS Secrets Manager"
  echo "    entry archistrate-${ENVIRONMENT}/clickhouse (keys: environments/${ENVIRONMENT}/clickhouse/manifests/external-secrets.yaml)."
  exit 0
fi

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "Error: openssl is required."; exit 1; }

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

# Wait for the namespace, then restore its saved local vaults (seed-namespace.sh).
# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$(dirname "${BASH_SOURCE[0]}")/seed-namespace.sh"
wait_for_seed_namespace "$NAMESPACE" clickhouse "$ENVIRONMENT"

kubectl -n "$NAMESPACE" get secret "$VAULT" >/dev/null 2>&1 \
  || kubectl -n "$NAMESPACE" create secret generic "$VAULT" >/dev/null

seed_if_absent() {  # <key> <value>
  kubectl -n "$NAMESPACE" get secret "$VAULT" -o "jsonpath={.data.$1}" 2>/dev/null | grep -q . \
    || kubectl -n "$NAMESPACE" patch secret "$VAULT" --type merge -p "{\"stringData\":{\"$1\":\"$2\"}}" >/dev/null
}

echo "==> Ensuring ClickHouse vault keys (generated once)..."
for key in default-password platform-admin-password platform-smoke-password platform-backup-password grafana-password \
           user-steve-password oidc-client-secret collection-name-salt \
           ex11-markets-password ex11-markets-ch-sink-password ex11-markets-connect-password ex11-markets-console-password \
           interserver-password management-password cluster-secret keeper-identity-password; do
  seed_if_absent "$key" "$(openssl rand -hex 24)"
done
seed_if_absent named-collections-key "$(openssl rand -hex 16)"

echo "Done. Argo CD manages ClickHouse; ExternalSecrets now materialise from $VAULT."
echo "Break-glass password of platform_admin:"
echo "  kubectl -n $NAMESPACE get secret clickhouse-platform-admin -o jsonpath='{.data.password}' | base64 -d; echo"
