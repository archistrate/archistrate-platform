#!/bin/sh

export KUBECONFIG=~/.kube/config_kind

./shutdown-kind.sh #cluster

#export namespace=distributed
export cluster=distributed-cluster

kind delete cluster --name $cluster

kind create cluster \
    --name $cluster \
    --kubeconfig ~/.kube/config_kind \
    --config kind-config.yaml
    
# Load Images into K8s (as proxy for downloading from container registry)
#kind load docker-image XXX:latest --name $cluster

./build-nginx.sh
