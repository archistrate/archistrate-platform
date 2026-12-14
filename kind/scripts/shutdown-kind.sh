#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

export NAMESPACE=distributed
export CLUSTER_NAME="distributed-cluster"
KINDCONFIG_PATH="$(cd "$SCRIPT_DIR/../../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

# Cluster name can be overridden via environment; default to "kind"
#CLUSTER_NAME=${CLUSTER_NAME:-kind}

# --- Check for Kind Cluster ---
# Capture active clusters
activeClusters=$(kind get clusters 2>/dev/null || true)

# If the desired kind cluster exists already, skip creation
# TODO: handle when namespace does not exist
if [[ "$activeClusters" =~ (^|[[:space:]])"$CLUSTER_NAME"($|[[:space:]]) ]]; then
    echo "Deleting Namespace Resources"
    kubectl delete all --all --namespace $NAMESPACE --ignore-not-found
    echo "Deleting Namespace"
    kubectl delete namespace $NAMESPACE --ignore-not-found
else
    echo "Kind cluster '$CLUSTER_NAME' does not exist."
fi

if [ "$1" = "cluster" ]; then
    echo "Deleting Cluster"
    kind delete cluster --name "$CLUSTER_NAME" # Delete if exists
fi

if [[ "$OSTYPE" == "darwin"* ]]; then
    sed -i '.bak' -E "s|(^[[:space:]]*- hostPath:).*|\1|" "$KINDCONFIG_PATH"
else
    sed -i.bak -E "s|(^[[:space:]]*- hostPath:).*|\1|" "$KINDCONFIG_PATH"
fi
