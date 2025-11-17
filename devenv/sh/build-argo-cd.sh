#!/bin/sh

KINDCONFIG_PATH="$(cd "$(dirname "$0")/../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

helm upgrade -i argo-cd ../helm/charts/argo-cd -n argocd --create-namespace -f ../helm/charts/argo-cd/values.yaml

# admin username: password
echo "Admin password: $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo)"
