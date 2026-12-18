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

# kube-prometheus-stack is the canonical prometheus-community chart: it bundles
# Prometheus (via the Prometheus Operator), node-exporter, kube-state-metrics,
# Alertmanager and Grafana — the recommended way to run Prometheus on Kubernetes.
# For a lean, Operator-less, Grafana-less install use deploy-prometheus-community.sh.
#
# FALLBACK WITHOUT ARGO CD. The GitOps path is the monitoring tier
# (infrastructure/environments/kind/applicationsets/kind-monitoring.yaml): same
# chart, pinned + mirrored, Grafana behind Keycloak SSO at https://grafana.kind.archistrate.dev
# with a CloudNativePG database. This script installs upstream defaults (local
# admin login, port-forward only); do not run both on one cluster — they use the
# same release name and `monitoring` namespace.
PROMETHEUS_RELEASE="${PROMETHEUS_RELEASE:-kube-prometheus-stack}"
PROMETHEUS_CHART_VERSION="${PROMETHEUS_CHART_VERSION:-}"
PROMETHEUS_NAMESPACE="${PROMETHEUS_NAMESPACE:-monitoring}"
PROMETHEUS_REPO_NAME="prometheus-community"
PROMETHEUS_REPO_URL="https://prometheus-community.github.io/helm-charts"

# --- Helm repo ---
echo "Adding/updating Helm repo ${PROMETHEUS_REPO_NAME}..."
helm repo add "$PROMETHEUS_REPO_NAME" "$PROMETHEUS_REPO_URL" >/dev/null 2>&1 || true
helm repo update "$PROMETHEUS_REPO_NAME"

# --- Install / upgrade kube-prometheus-stack ---
echo "Installing/upgrading ${PROMETHEUS_RELEASE} into namespace ${PROMETHEUS_NAMESPACE}..."
VERSION_ARGS=()
if [[ -n "$PROMETHEUS_CHART_VERSION" ]]; then
    VERSION_ARGS=(--version "$PROMETHEUS_CHART_VERSION")
fi
helm upgrade --install "$PROMETHEUS_RELEASE" \
    "$PROMETHEUS_REPO_NAME/kube-prometheus-stack" \
    --namespace "$PROMETHEUS_NAMESPACE" \
    --create-namespace \
    ${VERSION_ARGS[@]+"${VERSION_ARGS[@]}"} \
    --wait \
    --timeout 10m

# --- Wait for pods ---
echo "Waiting for Prometheus stack pods to be Ready..."
kubectl wait --for=condition=Ready pods --all \
    -n "$PROMETHEUS_NAMESPACE" \
    --timeout=300s || true

echo ""
echo "=== Prometheus stack deployed successfully ==="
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
echo "  kubectl -n $PROMETHEUS_NAMESPACE port-forward svc/${PROMETHEUS_RELEASE}-prometheus 9090:9090"
echo ""
echo "Access Grafana UI (http://localhost:3000):"
echo "  kubectl -n $PROMETHEUS_NAMESPACE port-forward svc/${PROMETHEUS_RELEASE}-grafana 3000:80"
echo "  Grafana admin password:"
echo "  kubectl -n $PROMETHEUS_NAMESPACE get secret ${PROMETHEUS_RELEASE}-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo"
