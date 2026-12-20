#!/usr/bin/env bash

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
    sed "${SED_I_NOBAK[@]}" -E "s|^([[:space:]]*hostPath:).*|\\1|; /# kind-api-san\$/d" "$KINDCONFIG_PATH"
}
# Extra API server SANs from KIND_API_SANS (space-separated; the owner profile
# sets the kind host's LAN IP), inserted after the committed "localhost" SAN.
add_api_sans() {
    local san
    for san in ${KIND_API_SANS:-}; do
        [[ "$san" =~ ^[A-Za-z0-9.:-]+$ ]] || { echo "Error: invalid KIND_API_SANS entry: $san" >&2; exit 1; }
        sed "${SED_I_NOBAK[@]}" -E "/^[[:space:]]*- \"localhost\"\$/a\\
        - \"$san\" # kind-api-san
" "$KINDCONFIG_PATH"
    done
}

#export KUBECONFIG=~/.kube/config_kind
export KUBECONFIG="$HOME/.kube/config_kind"

# Persistent data lives inside the repo at archistrate-platform/local_mount (2 dirs up from
# kind/scripts), bind-mounted into the worker node.
# Created on first use (a fresh clone has no local_mount yet).
mkdir -p "$SCRIPT_DIR/../../local_mount"
LOCAL_MOUNT="$(cd "$SCRIPT_DIR/../../local_mount" && pwd)"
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
    "$LOCAL_MOUNT/kagent"

# --- Host kernel prerequisite: inotify limits (multi-node kind) --------------
# Every kind node's containerd/kubelet takes inotify instances from the shared
# kernel; the common Linux/WSL default of 128 runs out with 4 nodes (+ any other
# kind cluster), and containerd then fails to load its CRI plugin ("failed to
# create fsnotify watcher: too many open files") so kubeadm init times out.
# https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
# shellcheck source=lib-host-prereqs.sh
source "$SCRIPT_DIR/lib-host-prereqs.sh"
ensure_kind_sysctl fs.inotify.max_user_instances 512 99-kind-inotify.conf "multi-node kind requirement"
ensure_kind_sysctl fs.inotify.max_user_watches 524288 99-kind-inotify.conf "multi-node kind requirement"

#LOCAL_MOUNT="$(dirname "$0")/../local_mount"
echo "$LOCAL_MOUNT"
export LOCAL_MOUNT="$LOCAL_MOUNT"

#export namespace=distributed
export CLUSTER=distributed-cluster

"$SCRIPT_DIR/shutdown-kind.sh" #cluster
kind delete cluster --name "$CLUSTER"

# Wipe persisted local data that cannot survive a from-scratch recreate. Runs
# AFTER `kind delete`: wiping while the old cluster still runs lets its pods
# re-create state (a restarting Kafka broker re-formats its emptied dir with
# the OLD cluster ID -> "Invalid cluster.id" in the new cluster). The pods
# write these dirs as NON-ROOT UIDs (Kafka 1001, NATS 1000), so a host-side
# `rm -rf` by the invoking user silently fails on permission (the old
# `2>/dev/null` hid it) and leaves stale state -> CrashLoop on redeploy. Wipe as
# root via a throwaway container that mounts LOCAL_MOUNT. Reasons per dir:
#   * Kafka KRaft records a cluster ID; a fresh Kafka CR mints a new one that
#     mismatches persisted metadata -> "Invalid cluster.id".
#   * Argo Events JetStream persists NATS peer/cluster identity a fresh EventBus
#     mismatches -> NATS CrashLoop.
# (kagent data is left intact — it has no cluster-ID coupling.)
docker run --rm -v "$LOCAL_MOUNT:/data" busybox sh -c '
  rm -rf /data/strimzi-kafka-data/node-0/* /data/strimzi-kafka-data/node-1/* /data/strimzi-kafka-data/node-2/* \
         /data/argo-events-jetstream-data/node-0/* /data/argo-events-jetstream-data/node-1/* /data/argo-events-jetstream-data/node-2/*' 2>/dev/null || true

# Inject all mount hostPaths (keyed by containerPath) before creating the cluster.
reset_mounts
add_api_sans
fill_mount /mnt/kubernetes_local_storage "$LOCAL_MOUNT"
fill_mount /opt/strimzi-kafka-data/node-0 "$LOCAL_MOUNT/strimzi-kafka-data/node-0"
fill_mount /opt/strimzi-kafka-data/node-1 "$LOCAL_MOUNT/strimzi-kafka-data/node-1"
fill_mount /opt/strimzi-kafka-data/node-2 "$LOCAL_MOUNT/strimzi-kafka-data/node-2"
fill_mount /opt/argo-events-jetstream-data/node-0 "$LOCAL_MOUNT/argo-events-jetstream-data/node-0"
fill_mount /opt/argo-events-jetstream-data/node-1 "$LOCAL_MOUNT/argo-events-jetstream-data/node-1"
fill_mount /opt/argo-events-jetstream-data/node-2 "$LOCAL_MOUNT/argo-events-jetstream-data/node-2"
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

# --- Cluster metrics + monitoring ---
"$SCRIPT_DIR/deploy-metrics-server.sh"
#"$SCRIPT_DIR/deploy-prometheus.sh"
# Lean, Operator-less alternative (no Grafana) — swap for the line above:
"$SCRIPT_DIR/deploy-prometheus-community.sh"

echo ""
echo "kind cluster + kgateway ready."
echo "Watch:  KUBECONFIG=~/.kube/config_kind kubectl -n argocd get applicationsets,applications"
echo "Make it the active cluster (kubectl + the /etc/hosts block): $SCRIPT_DIR/use-cluster.sh local"

echo "Configuring Docker container auto-restart policies..."
CURRENT_CLUSTER=$(kind get clusters | head -n 1)
docker update --restart unless-stopped $(docker ps -a -q --filter label=io.x-k8s.kind.cluster=${CURRENT_CLUSTER})
echo "Done! Your cluster will now survive Docker restarts and reboots."
