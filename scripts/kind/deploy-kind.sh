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
# scripts/kind), bind-mounted into the worker node.
LOCAL_MOUNT="$(cd "$SCRIPT_DIR/../../local_mount" && pwd)"
mkdir -p "$LOCAL_MOUNT"
# Persistent host dirs bind-mounted into the worker node (see kind-config.yaml
# extraMounts). These survive `kind delete` + recreate, so Postgres and kagent
# data persist across local cluster restarts.
mkdir -p \
    "$LOCAL_MOUNT/postgres-data/instance-1" \
    "$LOCAL_MOUNT/postgres-data/instance-2" \
    "$LOCAL_MOUNT/postgres-data/instance-3" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-0" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-1" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-2" \
    "$LOCAL_MOUNT/kagent"
# Let the non-root pod UIDs (Postgres runs as uid 26) create their data inside
# these mounts. Done here — before any pod starts and while you still own these
# freshly-created dirs (so NO sudo is needed). Non-recursive on purpose:
# Postgres requires its PGDATA subdir to stay 0700, so we only open the PARENT
# dirs. Local dev only — do NOT use loose permissions on real clusters.
chmod 777 \
    "$LOCAL_MOUNT/postgres-data/instance-1" \
    "$LOCAL_MOUNT/postgres-data/instance-2" \
    "$LOCAL_MOUNT/postgres-data/instance-3" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-0" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-1" \
    "$LOCAL_MOUNT/strimzi-kafka-data/node-2" \
    "$LOCAL_MOUNT/kagent"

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
fill_mount /opt/postgres-data/instance-1 "$LOCAL_MOUNT/postgres-data/instance-1"
fill_mount /opt/postgres-data/instance-2 "$LOCAL_MOUNT/postgres-data/instance-2"
fill_mount /opt/postgres-data/instance-3 "$LOCAL_MOUNT/postgres-data/instance-3"
fill_mount /opt/strimzi-kafka-data/node-0 "$LOCAL_MOUNT/strimzi-kafka-data/node-0"
fill_mount /opt/strimzi-kafka-data/node-1 "$LOCAL_MOUNT/strimzi-kafka-data/node-1"
fill_mount /opt/strimzi-kafka-data/node-2 "$LOCAL_MOUNT/strimzi-kafka-data/node-2"
fill_mount /opt/kagent-data "$LOCAL_MOUNT/kagent"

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

# Bootstrap GitOps prerequisites right after the cluster + kgateway exist. Each
# script ONLY creates objects (namespaces, Argo CD RBAC, pull secrets, and for
# Kafka the /etc/hosts entries) — no charts, no workloads/CRs, so no product
# pods start here. Argo CD reconciles the operators/clusters afterwards. The
# Argo CD install itself and the ESO/Postgres vault credentials remain separate
# steps.
BOOTSTRAP_DIR="$SCRIPT_DIR/../bootstrap"
"$BOOTSTRAP_DIR/deploy-external-secrets.sh" kind
"$BOOTSTRAP_DIR/deploy-kafka.sh" kind
"$BOOTSTRAP_DIR/deploy-postgres.sh" kind
"$BOOTSTRAP_DIR/deploy-kagent.sh" kind
