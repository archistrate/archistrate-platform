#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# sed in-place flags differ between BSD (macOS) and GNU (Linux)
if [[ "$OSTYPE" == "darwin"* ]]; then
    SED_I_BAK=(-i '.bak')
    SED_I_NOBAK=(-i '')
else
    SED_I_BAK=(-i.bak)
    SED_I_NOBAK=(-i)
fi

#KUBECONFIG_PATH="$(dirname "$0")/../kind/kind-config.yaml"
KINDCONFIG_PATH="$(cd "$SCRIPT_DIR/../../../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

#export KUBECONFIG=~/.kube/config_kind
export KUBECONFIG="$HOME/.kube/config_kind"

LOCAL_MOUNT="$(cd "$SCRIPT_DIR/../../../../local_mount" && pwd)"
mkdir -p "$LOCAL_MOUNT"
#LOCAL_MOUNT="$(dirname "$0")/../local_mount"
echo "$LOCAL_MOUNT"
export LOCAL_MOUNT="$LOCAL_MOUNT"

#export namespace=distributed
export CLUSTER=distributed-cluster

"$SCRIPT_DIR/shutdown-kind.sh" #cluster
kind delete cluster --name "$CLUSTER"

sed "${SED_I_BAK[@]}" -E "s|(^[[:space:]]*- hostPath:).*|\1|" "$KINDCONFIG_PATH"
#sed -i '' '1,/^\s*- hostPath:\s*$/s|^\(\s*\)- hostPath:\s*$|\1- hostPath: '"$LOCAL_MOUNT"'|' "$KINDCONFIG_PATH"
sed "${SED_I_NOBAK[@]}" -E '1,/^[[:space:]]*- hostPath:[[:space:]]*$/s|^([[:space:]]*- hostPath:)[[:space:]]*$|\1 '"$LOCAL_MOUNT"'|' "$KINDCONFIG_PATH"

kind create cluster \
    --name "$CLUSTER" \
    --kubeconfig "$KUBECONFIG" \
    --config "$KINDCONFIG_PATH"

sed "${SED_I_BAK[@]}" -E "s|(^[[:space:]]*- hostPath:).*|\1|" "$KINDCONFIG_PATH"

# Load Images into K8s (as proxy for downloading from container registry)
#kind load docker-image XXX:latest --name $cluster

# ./deploy-nginx.sh
"$SCRIPT_DIR/deploy-kgateway.sh"
