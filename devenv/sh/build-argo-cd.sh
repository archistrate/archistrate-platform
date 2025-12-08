#!/bin/sh

KINDCONFIG_PATH="$(cd "$(dirname "$0")/../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

# Install Argo CD via Helm - Non-HA version
# Multi-tenant > Cluster > Non-HA Install
helm upgrade -i argo-cd ../helm/charts/argo-cd -n argocd --create-namespace -f ../helm/charts/argo-cd/values.yaml

# Host entry to add
HOST_ENTRY="127.0.0.1   argocd.local"

# Check if the entry already exists in /etc/hosts
if grep -q "argocd.local" /etc/hosts; then
    echo "Entry 'argocd.local' already exists in /etc/hosts"
else
    echo "Adding '$HOST_ENTRY' to /etc/hosts..."
    echo "$HOST_ENTRY" | sudo tee -a /etc/hosts > /dev/null
    echo "Entry added successfully!"
fi

# admin username: password
echo "Admin password: $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo)"
PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d)
# kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
argocd login --insecure --grpc-web argocd.local --username admin --password "$PASSWORD"
# File created at:
# $HOME/.config/argocd/config

# Change password (so not stored in secrets):
# argocd account update-password

# argocd context
# argocd logout <context>

# Swagger
# http://argocd.local/swagger.json
# http://argocd.local/swagger-ui

# Generate session token for API
# http://argocd.local/api/v1/session

curl -H "Content-Type: application/json" \
-XPOST -k https://argocd.local/api/v1/session \
-d "{\"username\":\"admin\",\"password\":\"$PASSWORD\"}" | jq -r

TOKEN=$(curl -H "Content-Type: application/json" -XPOST -k https://argocd.local/api/v1/session -d "{\"username\":\"admin\",\"password\":\"$PASSWORD\"}" | jq -r '.token')

curl -k -H "Authorization: Bearer $TOKEN" \
https://argocd.local/api/v1/settings | jq -r

# K0NTAK275aDQQSle

# An Argo CD Application is a custom resource that contains a logical collection of related Kubernetes resources (i,e., a collection of YAML or JSON files).
# It is the atomic working unit in Argo CD.
# An Argo CD Application is the smallest unit of work in Argo CD and is where Argo interfaces with Kubernetes in order to deploy Kubernetes objects.
# Application templating is possible with ApplicationSets, which will be discussed in chater 10.

# Kustomize

# Only one source can be configured per application.

# A destination refers to a Kubernetes cluster and namespace where the application resources will be deployed.

# Helm enables us to prevent copying the same YAML all over the place.

# Argo CD removes helm from managing the releases after deployment. Instead, Argo CD takes over the management of the deployed resources:
# helm template <options> | kubectl apply -f -

# Creating an application (through Argo CD):
kubectl apply -f quarkus-app.yaml

# Stop an application from being managed by Argo CD:
# kubectl delete application quarkus-app -n argocd

# A deleted application will not delete the deployed resources by default. To delete the deployed resources, use the --cascade flag:
# kubectl delete application quarkus-app -n argocd --cascade
# or use this finalizer argument in the Application manifest:
# finalizers:
#   - resources-finalizer.argocd.argoproj.io

# SyncOrder

# Hooks break the deployment into phases, allowing certain resources to be deployed before others:
# PreSync
# Sync
# PostSync
# SyncFail
# PostDelete

# SyncWaves: order manifests are applied within a sync operation.
# Resources with lower wave values are applied before resources with higher wave values.

