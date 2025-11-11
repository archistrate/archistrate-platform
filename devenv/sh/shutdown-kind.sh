#!/bin/sh

KUBECONFIG_PATH="$(cd "$(dirname "$0")/../kind" && pwd)/kind-config.yaml"
export KUBECONFIG="$KUBECONFIG_PATH"

export namespace=distributed
export cluster=distributed-cluster

# TODO: add logic in case no namespaces exist
# Check if the KIND cluster is running
if kubectl cluster-info > /dev/null 2>&1; then
    echo "Deleting Namespace Resources"
    kubectl delete all --all --namespace $namespace --ignore-not-found
    echo "Deleting Namespace"
    kubectl delete namespace $namespace --ignore-not-found
fi

if [ "$1" = "cluster" ]; then
    echo "Deleting Cluster"
    kind delete cluster --name $cluster # Delete if exists
fi
