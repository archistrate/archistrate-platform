#!/bin/sh

#KUBECONFIG_PATH="$(dirname "$0")/../kind/kind-config.yaml"
KUBECONFIG_PATH="$(cd "$(dirname "$0")/../kind" && pwd)/kind-config.yaml"
echo "$KUBECONFIG_PATH"
export KUBECONFIG="$KUBECONFIG_PATH"

KUBECONFIG_PATH="$(cd "$(dirname "$0")/../kind" && pwd)/kind-config.yaml"
LOCAL_MOUNT="$(cd "$(dirname "$0")/../../local_mount" && pwd)"
mkdir -p "$LOCAL_MOUNT"
#LOCAL_MOUNT="$(dirname "$0")/../local_mount"
echo "$LOCAL_MOUNT"
export LOCAL_MOUNT="$LOCAL_MOUNT"

./shutdown-kind.sh #cluster

#export namespace=distributed
export cluster=distributed-cluster

sed -i.bak "s|hostPath:.*|hostPath: |" "$KUBECONFIG_PATH"
#sed -i '' '1,/^\s*- hostPath:\s*$/s|^\(\s*\)- hostPath:\s*$|\1- hostPath: '"$LOCAL_MOUNT"'|' "$KUBECONFIG_PATH"
sed -i '' -E '1,/^[[:space:]]*- hostPath:[[:space:]]*$/s|^([[:space:]]*- hostPath:)[[:space:]]*$|\1 '"$LOCAL_MOUNT"'|' "$KUBECONFIG_PATH"

kind delete cluster --name $cluster

kind create cluster \
    --name $cluster \
    --kubeconfig ~/.kube/config_kind \
    --config "$KUBECONFIG_PATH"

sed -i.bak "s|hostPath:.*|hostPath: |" "$KUBECONFIG_PATH"

# Load Images into K8s (as proxy for downloading from container registry)
#kind load docker-image XXX:latest --name $cluster

./build-nginx.sh
