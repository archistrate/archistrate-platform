#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# --- Kubeconfig ---
PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
FALLBACK_KUBECONFIG="$HOME/.kube/config"

if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
    export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
    echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
    export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
    echo "Error: no valid kubeconfig with a current context was found."
    echo "Checked: $PREFERRED_KUBECONFIG and $FALLBACK_KUBECONFIG"
    exit 1
fi

# prometheus-community/prometheus is the lean, Operator-less chart: Prometheus
# server + node-exporter + kube-state-metrics + alertmanager + pushgateway, with
# NO Grafana. Lighter than kube-prometheus-stack — a better fit for a small
# single-node Kind cluster. Use deploy-prometheus.sh for the full stack instead
# (both are fallbacks WITHOUT Argo CD; the GitOps path is the monitoring tier,
# infrastructure/environments/kind/applicationsets/kind-monitoring.yaml).
PROMETHEUS_RELEASE="${PROMETHEUS_RELEASE:-prometheus}"
PROMETHEUS_CHART_VERSION="${PROMETHEUS_CHART_VERSION:-}"
PROMETHEUS_NAMESPACE="${PROMETHEUS_NAMESPACE:-monitoring}"
PROMETHEUS_REPO_NAME="prometheus-community"
PROMETHEUS_REPO_URL="https://prometheus-community.github.io/helm-charts"

# --- Helm repo ---
echo "Adding/updating Helm repo ${PROMETHEUS_REPO_NAME}..."
helm repo add "$PROMETHEUS_REPO_NAME" "$PROMETHEUS_REPO_URL" >/dev/null 2>&1 || true
helm repo update "$PROMETHEUS_REPO_NAME"

# --- Install / upgrade prometheus (community chart) ---
echo "Installing/upgrading ${PROMETHEUS_RELEASE} into namespace ${PROMETHEUS_NAMESPACE}..."
VERSION_ARGS=()
if [[ -n "$PROMETHEUS_CHART_VERSION" ]]; then
    VERSION_ARGS=(--version "$PROMETHEUS_CHART_VERSION")
fi
helm upgrade --install "$PROMETHEUS_RELEASE" \
    "$PROMETHEUS_REPO_NAME/prometheus" \
    --namespace "$PROMETHEUS_NAMESPACE" \
    --create-namespace \
    ${VERSION_ARGS[@]+"${VERSION_ARGS[@]}"} \
    --wait \
    --timeout 10m

# --- Wait for pods ---
echo "Waiting for Prometheus pods to be Ready..."
kubectl wait --for=condition=Ready pods --all \
    -n "$PROMETHEUS_NAMESPACE" \
    --timeout=300s || true

echo ""
echo "=== Prometheus (community chart) deployed successfully ==="
echo "Namespace: $PROMETHEUS_NAMESPACE"
echo "Release:   $PROMETHEUS_RELEASE"
echo ""
echo "=== Pods ==="
kubectl get pods -n "$PROMETHEUS_NAMESPACE"
echo ""
echo "=== Services ==="
kubectl get svc -n "$PROMETHEUS_NAMESPACE"
echo ""
echo "Access Prometheus UI (http://localhost:9090):"
echo "  kubectl -n $PROMETHEUS_NAMESPACE port-forward svc/${PROMETHEUS_RELEASE}-server 9090:80"
