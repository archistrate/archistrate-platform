#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KINDCONFIG_PATH="$(cd "$SCRIPT_DIR/../../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

export KUBECONFIG="$HOME/.kube/config"

kubectl apply -f "$SCRIPT_DIR/../../kind/keycloak-namespaces.yaml"
kubectl apply -n keycloak-system -f "$SCRIPT_DIR/../../kind/keycloak-operator-manifests.yaml"
kubectl apply -n keycloak -f "$SCRIPT_DIR/../../kind/keycloak-app-instance.yaml"
