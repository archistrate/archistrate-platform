#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Bootstrap Kafka prerequisites, then let Argo CD own it.
#
# Creates the two Kafka namespaces and grants Argo CD's application-controller
# access to both. The operator chart itself is GitOps-managed by
# releases/<env>-kafka-operator.yaml.
#
#   kafka-operator  Strimzi Cluster Operator (watches the kafka namespace)
#   kafka           Kafka custom resources (brokers, topics, users)
#
# Only objects are created here (namespaces, RBAC, pull secret, /etc/hosts,
# data dir) — NOT the Kafka CR — so no Kafka pods start.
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
MANIFESTS="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/kafka/manifests"
RBAC="$MANIFESTS/argocd-rbac.yaml"
REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
[[ -f "$RBAC" ]] || { echo "Error: required file missing: $RBAC"; exit 1; }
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
    echo "==> Adding 127.0.0.1 $host to /etc/hosts..."
    echo "127.0.0.1 $host" | sudo tee -a /etc/hosts >/dev/null
  fi
done
TARGET="$(yq -r '.registry.target' "$REGISTRY_FILE")"
LOGIN_USER="${GHCR_USER:-${GITHUB_ACTOR:-}}"
LOGIN_TOKEN="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
PULL_SECRET_NAME="${GHCR_PULL_SECRET_NAME:-ghcr-pull-secret}"
if [[ -n "$LOGIN_TOKEN" && -n "$LOGIN_USER" ]]; then
  for ns in "$OPERATOR_NAMESPACE" "$NAMESPACE"; do
    echo "==> Creating image pull secret '$PULL_SECRET_NAME' in '$ns'..."
    kubectl -n "$ns" create secret docker-registry "$PULL_SECRET_NAME" \
      --docker-server="${TARGET%%/*}" --docker-username="$LOGIN_USER" \
      --docker-password="$LOGIN_TOKEN" --docker-email="${GHCR_EMAIL:-unused@example.com}" \
      --dry-run=client -o yaml | kubectl apply -f -
  done
else
  echo "==> No GHCR credentials; assuming the mirror is public or the pull secret already exists."
fi
echo "==> Applying Argo CD controller RBAC in '$OPERATOR_NAMESPACE' and '$NAMESPACE'..."
kubectl apply -f "$RBAC"
echo "Done. Argo CD can now reconcile Kafka."
echo "Register/sync: scripts/argocd/argocd-sync.sh $ENVIRONMENT"
