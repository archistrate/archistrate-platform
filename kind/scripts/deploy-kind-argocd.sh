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
KINDCONFIG_PATH="$(cd "$SCRIPT_DIR/../../kind" && pwd)/kind-config.yaml"
echo "$KINDCONFIG_PATH"
export KINDCONFIG="$KINDCONFIG_PATH"

# --- kind-config extraMounts: dynamic hostPath injection --------------------
# The kind config ships with EMPTY hostPath values (no machine-specific paths in
# git). fill_mount injects a hostPath for a given containerPath (hostPath is the
# line immediately after it); reset_mounts blanks ALL hostPaths again so the
# committed config stays clean.
fill_mount() {
    local cpath="$1" hpath="$2"
    sed "${SED_I_NOBAK[@]}" -E "\\|^[[:space:]]*- containerPath: ${cpath}[[:space:]]*\$|{n; s|^([[:space:]]*hostPath:).*|\\1 ${hpath}|;}" "$KINDCONFIG_PATH"
}
reset_mounts() {
    sed "${SED_I_NOBAK[@]}" -E "s|^([[:space:]]*hostPath:).*|\\1|" "$KINDCONFIG_PATH"
}

#export KUBECONFIG=~/.kube/config_kind
export KUBECONFIG="$HOME/.kube/config_kind"

# Persistent data lives inside the repo at devenv/local_mount (2 dirs up from
# kind/scripts), bind-mounted into the worker node.
LOCAL_MOUNT="$(cd "$SCRIPT_DIR/../../local_mount" && pwd)"
mkdir -p "$LOCAL_MOUNT"
# Persistent host dirs bind-mounted into the worker node (see kind-config.yaml
# extraMounts). These survive `kind delete` + recreate, so Kafka/kagent/
# JetStream data persist across local cluster restarts.
mkdir -p \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-0" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-1" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-2" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-0" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-1" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-2" \
    "$LOCAL_MOUNT/keycloak-db-data/instance-1" \
    "$LOCAL_MOUNT/keycloak-db-data/instance-2" \
    "$LOCAL_MOUNT/kagent"
# Let the non-root pod UIDs create their data inside these mounts. Done here —
# before any pod starts and while you still own these freshly-created dirs (so
# NO sudo is needed). Local dev only — do NOT use loose permissions on real
# clusters.
chmod 777 \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-0" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-1" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-2" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-0" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-1" \
    "$LOCAL_MOUNT/argo-events-jetstream-data/node-2" \
    "$LOCAL_MOUNT/keycloak-db-data/instance-1" \
    "$LOCAL_MOUNT/keycloak-db-data/instance-2" \
    "$LOCAL_MOUNT/kagent"

# Strimzi KRaft records a cluster ID in its data dir. A full kind recreate makes
# Argo create a FRESH Kafka CR (new cluster ID) that mismatches any persisted
# KRaft metadata -> brokers CrashLoop ("Invalid cluster.id"). Kafka data can't
# survive a from-scratch recreate anyway, so wipe the broker dirs for a clean
# format. (kagent data is left intact — it has no cluster-ID coupling.)
rm -rf "$LOCAL_MOUNT/strimzi-kafka-data/node-0/"* \
       "$LOCAL_MOUNT/strimzi-kafka-data/node-1/"* \
       "$LOCAL_MOUNT/strimzi-kafka-data/node-2/"* 2>/dev/null || true

# Argo Events JetStream persists NATS stream state + a peer/cluster identity. A
# full kind recreate spins up a FRESH EventBus, so stale JetStream data would
# mismatch the new peers -> NATS CrashLoop. Wipe the dirs for a clean re-init
# (event history can't survive a from-scratch recreate anyway).
rm -rf "$LOCAL_MOUNT/argo-events-jetstream-data/node-0/"* \
       "$LOCAL_MOUNT/argo-events-jetstream-data/node-1/"* \
       "$LOCAL_MOUNT/argo-events-jetstream-data/node-2/"* 2>/dev/null || true

# Keycloak's operator only provisions the master-realm admin service account
# (spec.bootstrapAdmin.service, used by client-admin-api:v2 to manage the
# KeycloakOIDCClient CRs) on a FRESH master realm. A persisted DB skips that
# bootstrap, so the operator can't create clients -> kagent SSO "Client not
# found". A full kind recreate is a from-scratch bootstrap anyway, so wipe the
# keycloak DB dirs for a clean re-init.
rm -rf "$LOCAL_MOUNT/keycloak-db-data/instance-1/"* \
       "$LOCAL_MOUNT/keycloak-db-data/instance-2/"* 2>/dev/null || true

#LOCAL_MOUNT="$(dirname "$0")/../local_mount"
echo "$LOCAL_MOUNT"
export LOCAL_MOUNT="$LOCAL_MOUNT"

#export namespace=distributed
export CLUSTER=distributed-cluster

"$SCRIPT_DIR/shutdown-kind.sh" #cluster
kind delete cluster --name "$CLUSTER"

# Inject all mount hostPaths (keyed by containerPath) before creating the cluster.
reset_mounts
fill_mount /mnt/kubernetes_local_storage "$LOCAL_MOUNT"
fill_mount /opt/strimzi-kafka-data/node-0 "$LOCAL_MOUNT/strimzi-kafka-data/node-0"
fill_mount /opt/strimzi-kafka-data/node-1 "$LOCAL_MOUNT/strimzi-kafka-data/node-1"
fill_mount /opt/strimzi-kafka-data/node-2 "$LOCAL_MOUNT/strimzi-kafka-data/node-2"
fill_mount /opt/argo-events-jetstream-data/node-0 "$LOCAL_MOUNT/argo-events-jetstream-data/node-0"
fill_mount /opt/argo-events-jetstream-data/node-1 "$LOCAL_MOUNT/argo-events-jetstream-data/node-1"
fill_mount /opt/argo-events-jetstream-data/node-2 "$LOCAL_MOUNT/argo-events-jetstream-data/node-2"
fill_mount /opt/keycloak-db-data/instance-1 "$LOCAL_MOUNT/keycloak-db-data/instance-1"
fill_mount /opt/keycloak-db-data/instance-2 "$LOCAL_MOUNT/keycloak-db-data/instance-2"
fill_mount /opt/kagent-data "$LOCAL_MOUNT/kagent"

# --- Node-level GHCR auth (kubelet config.json) -----------------------------
# Generate a Docker config.json from the LOCAL GHCR creds and mount it into the
# nodes at /var/lib/kubelet/config.json (see kind-config.yaml). The kubelet uses
# it as a cluster-wide image pull credential — the local analog of AKS
# attach-ACR / EKS ECR — so workloads need NO imagePullSecrets and Argo CD never
# manages a registry secret. The file is gitignored; only the blank mount is
# committed, and its hostPath is blanked again by reset_mounts below.
GHCR_DOCKER_CONFIG="$(dirname "$KINDCONFIG_PATH")/.ghcr-docker-config.json"
REGISTRY_FILE="$(cd "$SCRIPT_DIR/../.." && pwd)/infrastructure/registry.yaml"
GHCR_USER_VAL="${GHCR_USER:-${GITHUB_ACTOR:-}}"
GHCR_TOKEN_VAL="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
if [[ -n "$GHCR_USER_VAL" && -n "$GHCR_TOKEN_VAL" ]]; then
    REG_HOST="$(yq -r '.registry.target' "$REGISTRY_FILE" | cut -d/ -f1)"
    AUTH_B64="$(printf '%s:%s' "$GHCR_USER_VAL" "$GHCR_TOKEN_VAL" | base64 | tr -d '\n')"
    ( umask 077; printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$REG_HOST" "$AUTH_B64" > "$GHCR_DOCKER_CONFIG" )
    fill_mount /var/lib/kubelet/config.json "$GHCR_DOCKER_CONFIG"
    echo "Node registry auth configured for $REG_HOST (kubelet config.json)."
else
    echo "WARNING: GHCR_USER/GHCR_TOKEN not set — node registry auth NOT configured."
    echo "         Private-mirror images will ImagePullBackOff. Export creds and re-run."
fi

kind create cluster \
    --name "$CLUSTER" \
    --kubeconfig "$KUBECONFIG" \
    --config "$KINDCONFIG_PATH"

# Blank the hostPaths again so no machine-specific paths remain in the config.
reset_mounts

# Load Images into K8s (as proxy for downloading from container registry)
#kind load docker-image XXX:latest --name $cluster

# ./deploy-nginx.sh
"$SCRIPT_DIR/deploy-kgateway.sh"

# --- GitOps prerequisites + Argo CD -----------------------------------------
# namespaces + Argo CD controller RBAC are GitOps sync-wave "-2" prerequisites
# (environments/kind/<product>/manifests/prereq + the broadened cluster
# ClusterRole in infrastructure/bootstrap/templates/cluster-rbac.yaml).
#
# Image pull auth is NODE-LEVEL now (kubelet config.json injected above), so
# there are NO per-namespace pull secrets to seed here. The remaining
# out-of-band items are TRUE secrets / host config, and deploy-argo-cd.sh
# auto-seeds them from your LOCAL env for whichever products have an
# ApplicationSet in environments/kind/applicationsets/ (no manual step):
#   * OPENAI_API_KEY vault (kagent)  -> from $OPENAI_API_KEY
#   * /etc/hosts broker entries (kafka)
# Only the postgres vault secret must be filled by hand / a real vault.
BOOTSTRAP_DIR="$SCRIPT_DIR/../../scripts/bootstrap"
# Stand up Argo CD + the ApplicationSets (installs the bootstrap Helm chart,
# which hands the environment over to GitOps).
"$BOOTSTRAP_DIR/deploy-argo-cd.sh" kind

echo ""
echo "kind cluster + kgateway + Argo CD ready."
echo "Watch:  KUBECONFIG=~/.kube/config_kind kubectl -n argocd get applicationsets,applications"
