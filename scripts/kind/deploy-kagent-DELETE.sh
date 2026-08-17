#!/bin/bash

set -euo pipefail

PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
FALLBACK_KUBECONFIG="$HOME/.kube/config"

# Prefer the dedicated kind kubeconfig, but fall back to the default if it has no context.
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

# Host entry to add
HOST_ENTRY="127.0.0.1   kagent.local"

# Check if the entry already exists in /etc/hosts
if grep -q "kagent.local" /etc/hosts; then
    echo "Entry 'kagent.local' already exists in /etc/hosts"
else
    echo "Adding '$HOST_ENTRY' to /etc/hosts..."
    echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
    echo "Entry added successfully!"
fi

# Add entry to Windows hosts file (WSL)
WIN_HOSTS="/mnt/c/Windows/System32/drivers/etc/hosts"
if [[ -f "$WIN_HOSTS" ]]; then
    if grep -q "kagent.local" "$WIN_HOSTS"; then
        echo "Entry 'kagent.local' already exists in Windows hosts file"
    else
        echo "Adding '$HOST_ENTRY' to Windows hosts file..."
        if powershell.exe -Command "Add-Content -Path 'C:\Windows\System32\drivers\etc\hosts' -Value '$HOST_ENTRY'" 2>/dev/null; then
            echo "Windows hosts entry added successfully!"
        else
            echo "Warning: could not write to Windows hosts file (requires admin)."
            echo "Run this in an elevated PowerShell to add it manually:"
            echo "  Add-Content -Path 'C:\\Windows\\System32\\drivers\\etc\\hosts' -Value '$HOST_ENTRY'"
        fi
    fi
else
    echo "Windows hosts file not found at $WIN_HOSTS (skipping)"
fi

if ! kubectl cluster-info >/dev/null 2>&1; then
    echo "Error: kubernetes cluster is unreachable using KUBECONFIG=$KUBECONFIG"
    exit 1
fi

# --- Install kagent (CRDs and controller) ---
if ! kubectl get crd agents.kagent.dev >/dev/null 2>&1; then
    echo "kagent CRDs not found. Installing kagent CRDs via local Helm chart..."
    # helm upgrade --install kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
    helm upgrade --install kagent-crds ../../helm/charts/kagent-crds \
        --namespace kagent \
        --create-namespace \
        --values ../../helm/charts/kagent-crds/values.yaml \
        --wait
else
    echo "kagent CRDs already present. Ensuring local chart deployment is up to date..."
    # helm upgrade --install kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
    helm upgrade --install kagent-crds ../../helm/charts/kagent-crds \
        --namespace kagent \
        --create-namespace \
        --values ../../helm/charts/kagent-crds/values.yaml \
        --wait
fi

# Grant Argo CD's controller RBAC in the kagent namespace (product owns its own
# grant). Dormant until Argo CD manages kagent; harmless now. See
# platforms/argo-cd/README.md ("Namespace-scoped RBAC").
KAGENT_ARGOCD_RBAC="../../infrastructure/environments/kind/kagent/manifests/argocd-rbac.yaml"
if [[ -f "$KAGENT_ARGOCD_RBAC" ]]; then
    echo "Applying Argo CD controller RBAC in kagent..."
    kubectl apply -f "$KAGENT_ARGOCD_RBAC"
fi

#--version 0.7.4 \

# If secret does not exist, create it:
if ! kubectl -n kagent get secret kagent-openai >/dev/null 2>&1; then
    echo "Creating kagent-openai secret..."
    kubectl -n kagent create secret generic kagent-openai --from-literal=OPENAI_API_KEY="$OPENAI_API_KEY"
else
    echo "kagent-openai secret already exists."
fi

echo "Installing/Upgrading kagent via local Helm chart..."
# helm upgrade --install kagent oci://ghcr.io/kagent-dev/kagent/helm/kagent \
helm upgrade --install kagent ../../helm/charts/kagent \
    --namespace kagent \
    --values ../../helm/charts/kagent/values.yaml \
    --wait

# helm uninstall kagent -n kagent
