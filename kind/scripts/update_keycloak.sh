#!/usr/bin/env bash
set -euo pipefail

# Define variables
TARGET_NS="keycloak-system"
KEYCLOAK_VERSION="26.7.3"
OUTPUT_FILE="../keycloak-operator-manifests.yaml"

echo "Creating temporary build context..."
BUILD_DIR=$(mktemp -d)
trap 'rm -rf "$BUILD_DIR"' EXIT

# Generate the kustomization configuration dynamically
cat <<EOF > "$BUILD_DIR/kustomization.yaml"
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

namespace: ${TARGET_NS}

resources:
    - github.com/keycloak/keycloak-k8s-resources/kubernetes/cluster-wide?ref=${KEYCLOAK_VERSION}

# Patch the deployment to change the namespace it watches
patches:
  - target:
      kind: Deployment
      name: keycloak-operator
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/env/-
        value:
          name: WATCH_NAMESPACE
          value: "keycloak"
EOF

echo "Building manifests using kubectl kustomize..."
# Outputs all resolved resources into a single, source-controllable file
kubectl kustomize "$BUILD_DIR" > "$OUTPUT_FILE"

echo "Success! Raw manifests written to: $OUTPUT_FILE"
