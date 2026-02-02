#!/bin/sh

export KUBECONFIG=~/.kube/config_kind

# --- Install kagent (CRDs and controller) ---
if ! kubectl get crd agents.kagent.dev &> /dev/null; then
    echo "kagent CRDs not found. Installing kagent CRDs via Helm (OCI)..."
    helm upgrade --install kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
        --namespace kagent \
        --create-namespace \
        --values /Users/stevenenglehardt/repos/dotfiles/devenv/helm/charts/kagent-crds/values.yaml \
        --wait
else
    echo "kagent CRDs already present. Ensuring they are up to date..."
    helm upgrade --install kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds \
        --namespace kagent \
        --create-namespace \
        --values /Users/stevenenglehardt/repos/dotfiles/devenv/helm/charts/kagent-crds/values.yaml \
        --wait
fi

#--version 0.7.4 \


# If secret does not exist, create it:
if ! kubectl -n kagent get secret kagent-openai &> /dev/null; then
    echo "Creating kagent-openai secret..."
    kubectl -n kagent create secret generic kagent-openai --from-literal=OPENAI_API_KEY="$OPENAI_API_KEY"
else
    echo "kagent-openai secret already exists."
fi

echo "Installing/Upgrading kagent via Helm (OCI)..."
helm upgrade --install kagent oci://ghcr.io/kagent-dev/kagent/helm/kagent \
    --namespace kagent \
    --values /Users/stevenenglehardt/repos/dotfiles/devenv/helm/charts/kagent/values.yaml \
    --set cilium.enabled=false \
    --wait

    #--set providers.default=openAI \
    #--set providers.anthropic.enabled=false \
    #--set providers.openAI.enabled=true \
    #--set providers.default=openAI \
    #--set providers.anthropic.enabled=false \
    #--set providers.openAI.enabled=true \
    #--set providers.openAI.apiKey="$OPENAI_API_KEY" \



# helm uninstall kagent -n kagent