#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Vendor (regenerate) the Keycloak Operator manifest into
# infrastructure/products/keycloak/operator/keycloak-operator.yaml.
#
# The Keycloak Operator ships NO Helm chart, so it is NOT handled by
# mirror-charts.sh / registry.yaml. Per the official install guide
# (https://www.keycloak.org/operator/installation) the operator is installed
# with KUSTOMIZE. This script renders that kustomization deterministically so an
# upgrade is a single reproducible command instead of hand-editing a ~19k-line
# file.
#
# It uses the CLUSTER-WIDE kustomization base (the documented way to run the
# operator watching a namespace OTHER than its own) so the operator can live in
# keycloak-system while WATCHING the keycloak data-plane namespace. On top of the
# base it applies this repo's conventions as kustomize transforms (NOT hand
# edits), so re-running never drifts from what's committed:
#   * namespace         -> keycloak-system
#   * WATCH_NAMESPACE    -> keycloak            (JSON 6902 add)
#   * operator image     -> GHCR mirror         (images: transformer)
#   * RELATED_IMAGE_KEYCLOAK + imagePullPolicy  (strategic-merge patch)
#
# Modeled on kind/scripts/update_keycloak.sh (the local toy installer), but
# writes to the GitOps-vendored location and layers the mirror transforms.
#
# Usage:
#   scripts/staging/vendor-keycloak-operator.sh [version]
#     version  Keycloak Operator version (default: tag in
#              infrastructure/images/keycloak-operator/images.yaml)
#
# Prereqs: kubectl (>=1.27, for `kubectl kustomize` remote bases) + yq, and
# network access to github.com/keycloak/keycloak-k8s-resources.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

REGISTRY_FILE="$REPO_ROOT/infrastructure/registry.yaml"
OPERATOR_IMAGES="$REPO_ROOT/infrastructure/images/keycloak-operator/images.yaml"
SERVER_IMAGES="$REPO_ROOT/infrastructure/images/keycloak/images.yaml"
OUTPUT_FILE="$REPO_ROOT/infrastructure/products/keycloak/operator/keycloak-operator.yaml"

TARGET_NS="keycloak-system"   # operator control-plane namespace
WATCH_NS="keycloak"           # data-plane namespace the operator reconciles

command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq      >/dev/null 2>&1 || { echo "Error: yq is required.";      exit 1; }
for f in "$REGISTRY_FILE" "$OPERATOR_IMAGES" "$SERVER_IMAGES"; do
  [[ -f "$f" ]] || { echo "Error: required file missing: $f"; exit 1; }
done

# --- Resolve version + mirror image references from the tracked manifests -----
VERSION="${1:-$(yq -r '.images[0].tag' "$OPERATOR_IMAGES")}"
SERVER_TAG="$(yq -r '.images[0].tag' "$SERVER_IMAGES")"
TARGET_REGISTRY="$(yq -r '.registry.target' "$REGISTRY_FILE")"   # e.g. ghcr.io/senglehardt

UPSTREAM_OPERATOR_IMAGE="quay.io/keycloak/keycloak-operator"
MIRROR_OPERATOR_IMAGE="${TARGET_REGISTRY}/images/keycloak-operator"
MIRROR_SERVER_IMAGE="${TARGET_REGISTRY}/images/keycloak:${SERVER_TAG}"

echo "Keycloak Operator version : $VERSION"
echo "Operator image (mirror)   : ${MIRROR_OPERATOR_IMAGE}:${VERSION}"
echo "Server image  (mirror)    : ${MIRROR_SERVER_IMAGE}"
echo "Install namespace         : $TARGET_NS  (watches: $WATCH_NS)"

# --- Build the kustomize overlay in a temp dir --------------------------------
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

cat >"$BUILD_DIR/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

# Operator control-plane namespace. Also rewrites ServiceAccount subject
# namespaces in the (Cluster)RoleBindings to keycloak-system.
namespace: ${TARGET_NS}

# CLUSTER-WIDE base: ships the ClusterRoles/ClusterRoleBindings required to watch
# a namespace other than the operator's own (the keycloak data plane).
resources:
  - github.com/keycloak/keycloak-k8s-resources/kubernetes/cluster-wide?ref=${VERSION}

# Repo convention: pull the operator controller image from the GHCR mirror.
images:
  - name: ${UPSTREAM_OPERATOR_IMAGE}
    newName: ${MIRROR_OPERATOR_IMAGE}
    newTag: "${VERSION}"

patches:
  # Narrow the cluster-wide operator to WATCH only the keycloak data plane.
  - target:
      kind: Deployment
      name: keycloak-operator
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/env/-
        value:
          name: WATCH_NAMESPACE
          value: "${WATCH_NS}"
  # Repo conventions: mirror the default server image + pin pull policy.
  - target:
      kind: Deployment
      name: keycloak-operator
    patch: |
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: keycloak-operator
      spec:
        template:
          spec:
            containers:
              - name: keycloak-operator
                imagePullPolicy: IfNotPresent
                env:
                  - name: RELATED_IMAGE_KEYCLOAK
                    value: ${MIRROR_SERVER_IMAGE}
  # Upstream hardcodes this (OpenShift-only) binding's SA subject to the
  # keycloak namespace; the kustomize namespace transformer leaves it. Correct
  # it to the operator's actual namespace so the binding is valid everywhere.
  - target:
      kind: ClusterRoleBinding
      name: keycloak-operator-clusterrole-binding
    patch: |
      - op: replace
        path: /subjects/0/namespace
        value: ${TARGET_NS}
EOF

echo "==> kubectl kustomize (cluster-wide base @ ${VERSION})..."
RENDERED="$BUILD_DIR/rendered.yaml"
kubectl kustomize "$BUILD_DIR" >"$RENDERED"

# --- Prepend the provenance header + write the vendored file ------------------
mkdir -p "$(dirname "$OUTPUT_FILE")"
{
  cat <<EOF
# ===========================================================================
# Keycloak Operator — VENDORED raw manifests (v${VERSION}).  GENERATED — DO NOT
# hand-edit; regenerate with scripts/staging/vendor-keycloak-operator.sh.
#
# The Keycloak Operator ships NO Helm chart (the "operator without a chart"
# archetype in ADDING-A-PRODUCT.md). This file is rendered from the OFFICIAL
# kustomize install (https://www.keycloak.org/operator/installation), CLUSTER-
# WIDE base, and delivered by the kind-keycloak ApplicationSet as a type: path
# source (sync-wave "0", privileged kind project).
#
# Source : github.com/keycloak/keycloak-k8s-resources//kubernetes/cluster-wide?ref=${VERSION}
# Transforms applied by the vendoring script (kustomize, not hand edits):
#   * namespace -> keycloak-system; operator WATCHES keycloak (WATCH_NAMESPACE)
#   * operator image + RELATED_IMAGE_KEYCLOAK -> GHCR mirror; pull IfNotPresent
#
# CRD LIFECYCLE: upgrading may change the bundled k8s.keycloak.org CRDs. Follow
# the upstream CRD-upgrade procedure and keep this at sync-wave "0". See
# UPGRADING.md "Special case — operator with NO Helm chart (Keycloak)".
# ===========================================================================
EOF
  cat "$RENDERED"
} >"$OUTPUT_FILE"

# --- Sanity check -------------------------------------------------------------
yq -e '.' "$OUTPUT_FILE" >/dev/null
echo "==> Wrote $(grep -c '^kind:' "$OUTPUT_FILE") objects to:"
echo "    ${OUTPUT_FILE#$REPO_ROOT/}"
echo "Done. Review the diff (especially CRDs) and commit."
