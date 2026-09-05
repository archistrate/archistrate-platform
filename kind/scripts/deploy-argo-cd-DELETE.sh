#!/bin/sh

KINDCONFIG_PATH="$(cd "$(dirname "$0")/../../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

# Install Argo CD via Helm - Non-HA version
# Multi-tenant > Cluster > Non-HA Install
helm upgrade -i argo-cd ../../helm/charts/argo-cd -n argocd --create-namespace -f ../../helm/charts/argo-cd/values.yaml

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

# Wait for argocd-server to be ready
kubectl wait --for=condition=available --timeout=300s deployment/argo-cd-argocd-server -n argocd

# --- Register the kind AppProject + root app-of-apps ------------------------
# The AppProject must exist before the root app (which references project: kind).
# Applying only the root reconciles the whole tree: root -> product parents ->
# component apps (operator + migrations at wave 0, then cluster at wave 1).
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
echo "Registering kind AppProject + root app-of-apps..."
kubectl apply -f "$REPO_ROOT/infrastructure/projects/kind.yaml"
kubectl apply -f "$REPO_ROOT/infrastructure/releases/kind.yaml"

# admin username: password
# Check if the secret exists
if kubectl -n argocd get secret argocd-initial-admin-secret &>/dev/null; then
    echo "Admin password: $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo)"
    PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d)
    # kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
    argocd login --insecure --grpc-web argocd.local --username admin --password "$PASSWORD"
else
    echo "Warning: argocd-initial-admin-secret not found. Please retrieve the password manually or it may have been deleted."
    echo "You can login manually with: argocd login --insecure --grpc-web argocd.local --username admin"
    exit 1
fi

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
# kubectl apply -f quarkus-app.yaml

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

# Database schema setup example using SyncWaves and sync options:
cat <<EOF | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: pricelist-app
  namespace: argocd
  finalizers:
  - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    path: ch05/manifests/
    repoURL: https://github.com/senglehardt/argocd-up-and-running-book
    targetRevision: main
  destination:
    namespace: pricelist
    name: in-cluster
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
    - CreateNamespace=true
    retry:
      limit: 5
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m
EOF
#kubectl patch deployment mysql -n pricelist -p '{"spec":{"template":{"spec":{"containers":[{"name":"mysql","image":"mysql:8.0"}]}}}}'


kubectl delete application pricelist-app -n argocd --cascade=foreground --wait=false

echo "Admin password: $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo)"
