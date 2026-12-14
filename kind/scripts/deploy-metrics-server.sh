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

METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.7.2}"
METRICS_SERVER_NAMESPACE="kube-system"
METRICS_SERVER_TIMEOUT="${METRICS_SERVER_TIMEOUT:-300s}"
METRICS_SERVER_MANIFEST="https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"

show_diagnostics() {
    echo "Error: metrics-server did not become available within ${METRICS_SERVER_TIMEOUT}." >&2
    kubectl --request-timeout=15s describe deployment metrics-server -n "$METRICS_SERVER_NAMESPACE" || true
    kubectl --request-timeout=15s describe pods -l k8s-app=metrics-server -n "$METRICS_SERVER_NAMESPACE" || true
    kubectl --request-timeout=15s logs -l k8s-app=metrics-server -n "$METRICS_SERVER_NAMESPACE" \
        --all-containers=true --tail=60 --prefix=true --ignore-errors=true || true
    kubectl --request-timeout=15s describe apiservice v1beta1.metrics.k8s.io || true
}

# --- Install metrics-server ---
# Installs into kube-system (the manifest hard-codes that namespace).
echo "Installing metrics-server (${METRICS_SERVER_VERSION})..."
kubectl apply -f "$METRICS_SERVER_MANIFEST"

# --- Disable kubelet CA certificate verification ---
# Kind's kubelets serve metrics with self-signed certs whose CA the metrics-server
# does not trust, so scrapes fail TLS verification and the API stays NotReady.
# There is no clean work-around on Kind (the serving certs are not signed by the
# cluster CA), so add --kubelet-insecure-tls. LOCAL/dev clusters only — do NOT
# use this on real clusters.
echo "Patching metrics-server: --kubelet-insecure-tls (Kind self-signed kubelet certs)..."
kubectl patch deployment metrics-server \
    -n "$METRICS_SERVER_NAMESPACE" \
    --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

# --- Wait for pods + rollout ---
echo "Waiting for metrics-server rollout to complete..."
if ! kubectl rollout status deployment/metrics-server -n "$METRICS_SERVER_NAMESPACE" --timeout="$METRICS_SERVER_TIMEOUT"; then
    show_diagnostics
    exit 1
fi

echo "Waiting for the metrics API to be Available..."
if ! kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io \
    --timeout="$METRICS_SERVER_TIMEOUT"; then
    show_diagnostics
    exit 1
fi

echo ""
echo "=== metrics-server deployed successfully ==="
echo "Namespace: $METRICS_SERVER_NAMESPACE"
echo "Version:   $METRICS_SERVER_VERSION"
echo ""
echo "=== Deployment ==="
kubectl get deployment metrics-server -n "$METRICS_SERVER_NAMESPACE"
echo ""
echo "=== APIService ==="
kubectl get apiservice v1beta1.metrics.k8s.io
echo ""
echo "Verify with:  kubectl top nodes    (metrics may take ~60s to populate)"
