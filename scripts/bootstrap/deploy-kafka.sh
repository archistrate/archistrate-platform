#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Seed Kafka's OUT-OF-BAND host config (standalone; normally automatic).
#
# Namespaces + Argo CD controller RBAC are now GitOps sync-wave "-2"
# prerequisites (environments/<env>/kafka/manifests/prereq), rendered by the
# kafka ApplicationSet. deploy-argo-cd.sh already adds these /etc/hosts entries,
# so run this only standalone: it ensures the namespaces exist and adds the
# broker /etc/hosts entries (host config for host->broker access, not a cluster
# object).
#
# Usage:
#   scripts/bootstrap/deploy-kafka.sh [environment]  # kind default
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
OPERATOR_NAMESPACE="kafka-operator"
NAMESPACE="kafka"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
[[ -f "$REGISTRY_FILE" ]] || { echo "Error: required file missing: $REGISTRY_FILE"; exit 1; }

case "$ENVIRONMENT" in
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
for ns in "$OPERATOR_NAMESPACE" "$NAMESPACE"; do
  echo "==> Ensuring namespace '$ns'..."
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done
for host in kafka.local kafka-broker-0.local kafka-broker-1.local kafka-broker-2.local \
            kafka-oauth.local kafka-oauth-broker-0.local kafka-oauth-broker-1.local kafka-oauth-broker-2.local; do
  if ! grep -qE "[[:space:]]${host}([[:space:]]|$)" /etc/hosts; then
    HOST_ENTRY="127.0.0.1   ${host}"
    #echo "==> Adding 127.0.0.1 $host to /etc/hosts..."
    echo "Adding '$HOST_ENTRY' to /etc/hosts..."
    echo "$HOST_ENTRY" | sudo tee -a /etc/hosts >/dev/null
  fi
done

echo "Done. /etc/hosts ready; Argo CD manages Kafka (namespace/RBAC are GitOps prereqs; image pull auth is node-level)."
echo "Install/observe: scripts/bootstrap/deploy-argo-cd.sh $ENVIRONMENT"
