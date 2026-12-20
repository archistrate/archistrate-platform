#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Fail before deleting anything: deploy-argo-cd.sh (run at the end) requires it.
if [[ -z "${ARGOCD_REPO_TOKEN:-}" && "${ARGOCD_REPO_PUBLIC:-0}" != "1" ]]; then
    echo "Error: ARGOCD_REPO_TOKEN is not set (fine-grained, read-only token for the GitOps repo;" >&2
    echo "       or ARGOCD_REPO_PUBLIC=1 for a public repo). See scripts/bootstrap/deploy-argo-cd.sh." >&2
    exit 1
fi

# Gateway TLS: with CLOUDFLARE_API_TOKEN the cert-manager seeder issues a Let's
# Encrypt certificate (archistrate.dev owner only; KIND_PUBLIC_TLS=1 makes it
# mandatory). Without it the per-machine local CA signs the gateway cert, and
# every OIDC client trusts that CA too. Check a given token before deleting anything.
if [[ -n "${CLOUDFLARE_API_TOKEN:-}" || "${KIND_PUBLIC_TLS:-0}" == "1" ]]; then
    "$SCRIPT_DIR/deploy-cloudflare-dns-tls.sh" --check || {
        echo "Error: export a working CLOUDFLARE_API_TOKEN (see kind/scripts/deploy-cloudflare-dns-tls.sh)," >&2
        echo "       or unset it (and KIND_PUBLIC_TLS) to use the local CA." >&2
        exit 1
    }
else
    echo "No CLOUDFLARE_API_TOKEN: the gateway uses a certificate from this machine's local CA."
fi

# Catch placeholders (e.g. a pasted `…`) before the old cluster is deleted: a bad
# token otherwise only surfaces ~20 min later as a GHCR 403 / ImagePullBackOff.
check_token() {
    local name="$1" value="$2" pattern="$3"
    [[ -z "$value" || "$value" =~ $pattern ]] && return 0
    echo "Error: $name does not look like a real token (length ${#value}); was a placeholder exported?" >&2
    exit 1
}
check_token GHCR_TOKEN "${GHCR_TOKEN:-}" '^[A-Za-z0-9_]{36,}$'
check_token GITHUB_TOKEN "${GITHUB_TOKEN:-}" '^[A-Za-z0-9_]{36,}$'
check_token ARGOCD_REPO_TOKEN "${ARGOCD_REPO_TOKEN:-}" '^[A-Za-z0-9_]{36,}$'
check_token OPENAI_API_KEY "${OPENAI_API_KEY:-}" '^[A-Za-z0-9_-]{20,}$'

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
    "$LOCAL_MOUNT/keycloak-db-data/instance-1" \
    "$LOCAL_MOUNT/keycloak-db-data/instance-2" \
    "$LOCAL_MOUNT/kagent-db-data/instance-1" \
    "$LOCAL_MOUNT/kagent-db-data/instance-2" \
    "$LOCAL_MOUNT/opensearch-data/node-0" \
    "$LOCAL_MOUNT/opensearch-data/node-1" \
    "$LOCAL_MOUNT/opensearch-data/node-2" \
    "$LOCAL_MOUNT/polaris-db-data/instance-1" \
    "$LOCAL_MOUNT/grafana-db-data/instance-1" \
    "$LOCAL_MOUNT/substrate-db-data/instance-1" \
    "$LOCAL_MOUNT/substrate-db-data/instance-2" \
    "$LOCAL_MOUNT/agentregistry-db-data/instance-1" \
    "$LOCAL_MOUNT/rustfs-data"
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
    "$LOCAL_MOUNT/kagent-db-data/instance-1" \
    "$LOCAL_MOUNT/kagent-db-data/instance-2" \
    "$LOCAL_MOUNT/opensearch-data/node-0" \
    "$LOCAL_MOUNT/opensearch-data/node-1" \
    "$LOCAL_MOUNT/opensearch-data/node-2" \
    "$LOCAL_MOUNT/polaris-db-data/instance-1" \
    "$LOCAL_MOUNT/grafana-db-data/instance-1" \
    "$LOCAL_MOUNT/substrate-db-data/instance-1" \
    "$LOCAL_MOUNT/substrate-db-data/instance-2" \
    "$LOCAL_MOUNT/agentregistry-db-data/instance-1" \
    "$LOCAL_MOUNT/rustfs-data"

# --- Host kernel prerequisites (kind-kernel sysctls; see lib-host-prereqs.sh) --
# vm.max_map_count: kind nodes share one kernel and vm.max_map_count is not
# namespaced, so OpenSearch's mmap requirement (>= 262144) must be met on that
# kernel itself. The OpenSearchCluster sets setVMMaxMapCount: false (no
# privileged init container).
# inotify: every kind node's containerd/kubelet takes inotify instances from the
# shared kernel; the common Linux/WSL default of 128 runs out with 4 nodes (+
# any other kind cluster), and containerd then fails to load its CRI plugin
# ("failed to create fsnotify watcher: too many open files") so kubeadm init
# times out.
# https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
# shellcheck source=lib-host-prereqs.sh
source "$SCRIPT_DIR/lib-host-prereqs.sh"
ensure_kind_sysctl vm.max_map_count 262144 99-opensearch.conf "OpenSearch requirement"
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
# write these dirs as NON-ROOT UIDs (Kafka 1001, NATS 1000, Postgres 26), so a
# host-side `rm -rf` by the invoking user silently fails on permission (the old
# `2>/dev/null` hid it) and leaves stale state -> CrashLoop on redeploy. Wipe as
# root via a throwaway container that mounts LOCAL_MOUNT. Reasons per dir:
#   * Kafka KRaft records a cluster ID; a fresh Kafka CR mints a new one that
#     mismatches persisted metadata -> "Invalid cluster.id".
#   * Argo Events JetStream persists NATS peer/cluster identity a fresh EventBus
#     mismatches -> NATS CrashLoop.
#   * CNPG databases (keycloak, kagent, polaris, grafana, substrate,
#     agentregistry): a fresh
#     Cluster cannot reuse another cluster's PGDATA. Their DATA is not lost:
#     every cluster continuously archives to RustFS (Barman Cloud plugin), and
#     scripts/argocd/deploy-applicationsets.sh restores each one from its newest
#     completed backup (scripts/bootstrap/cnpg-backups.sh; CNPG_RESTORE=0 for
#     empty databases). Credentials stay valid because the local vaults are
#     persisted too (scripts/bootstrap/local-vaults.sh). Grafana: keep
#     dashboards as code anyway (grafana_dashboard ConfigMaps).
#   * OpenSearch persists its cluster UUID + security index; a fresh
#     OpenSearchCluster bootstraps a NEW cluster (new admin certs/passwords) and
#     the old data nodes would refuse to join it. (Index data: restore from the
#     platform-s3 snapshot repository in RustFS.)
# NOT wiped: local_mount/rustfs-data, the shared RustFS object store (kind S3
# stand-in: database backups, the lakehouse, Substrate snapshots, Argo
# artifacts, OpenSearch snapshots). It must outlive the cluster; delete it by
# hand to start empty. The lakehouse lives there too, so a restored polaris-db
# finds every file its catalog references.
docker run --rm -v "$LOCAL_MOUNT:/data" busybox sh -c "
  rm -rf /data/strimzi-kafka-data/node-0/* /data/strimzi-kafka-data/node-1/* /data/strimzi-kafka-data/node-2/* \
         /data/argo-events-jetstream-data/node-0/* /data/argo-events-jetstream-data/node-1/* /data/argo-events-jetstream-data/node-2/* \
         /data/keycloak-db-data/instance-1/* /data/keycloak-db-data/instance-2/* \
         /data/kagent-db-data/instance-1/* /data/kagent-db-data/instance-2/* \
         /data/opensearch-data/node-0/* /data/opensearch-data/node-1/* /data/opensearch-data/node-2/* \
         /data/polaris-db-data/instance-1/* \
         /data/grafana-db-data/instance-1/* \
         /data/substrate-db-data/instance-1/* /data/substrate-db-data/instance-2/* \
         /data/agentregistry-db-data/instance-1/*" 2>/dev/null || true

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
fill_mount /opt/keycloak-db-data/instance-1 "$LOCAL_MOUNT/keycloak-db-data/instance-1"
fill_mount /opt/keycloak-db-data/instance-2 "$LOCAL_MOUNT/keycloak-db-data/instance-2"
fill_mount /opt/kagent-db-data/instance-1 "$LOCAL_MOUNT/kagent-db-data/instance-1"
fill_mount /opt/kagent-db-data/instance-2 "$LOCAL_MOUNT/kagent-db-data/instance-2"
fill_mount /opt/opensearch-data/node-0 "$LOCAL_MOUNT/opensearch-data/node-0"
fill_mount /opt/opensearch-data/node-1 "$LOCAL_MOUNT/opensearch-data/node-1"
fill_mount /opt/opensearch-data/node-2 "$LOCAL_MOUNT/opensearch-data/node-2"
fill_mount /opt/polaris-db-data/instance-1 "$LOCAL_MOUNT/polaris-db-data/instance-1"
fill_mount /opt/grafana-db-data/instance-1 "$LOCAL_MOUNT/grafana-db-data/instance-1"
fill_mount /opt/substrate-db-data/instance-1 "$LOCAL_MOUNT/substrate-db-data/instance-1"
fill_mount /opt/substrate-db-data/instance-2 "$LOCAL_MOUNT/substrate-db-data/instance-2"
fill_mount /opt/agentregistry-db-data/instance-1 "$LOCAL_MOUNT/agentregistry-db-data/instance-1"
fill_mount /opt/rustfs-data "$LOCAL_MOUNT/rustfs-data"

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
    echo "GHCR_USER/GHCR_TOKEN not set: nodes pull GHCR images anonymously. That works only"
    echo "  while the mirror packages are public; otherwise pods hit ImagePullBackOff."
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
# Prometheus/Alertmanager/Grafana now come from GitOps: the monitoring tier
# (infrastructure/environments/kind/applicationsets/kind-monitoring.yaml) —
# kube-prometheus-stack with Grafana behind Keycloak SSO at https://grafana.kind.archistrate.dev.
# It is optional: drop kind-monitoring.yaml from applicationSets.include in
# infrastructure/environments/kind/bootstrap/values.yaml to run without it.
# Fallback WITHOUT Argo CD (imperative helm install, no SSO, port-forward only):
# "$SCRIPT_DIR/deploy-prometheus.sh"
# Lean, Operator-less alternative (no Grafana):
# "$SCRIPT_DIR/deploy-prometheus-community.sh"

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
# The gateway hostnames' /etc/hosts block is separate: kind/scripts/quickstart.sh
# hosts (or use-cluster.sh local); the owner's LAN resolves them via public DNS.
# Only the postgres vault secret must be filled by hand / a real vault.
BOOTSTRAP_DIR="$SCRIPT_DIR/../../scripts/bootstrap"
# Stand up Argo CD + the ApplicationSets (installs the bootstrap Helm chart,
# which hands the environment over to GitOps).
"$BOOTSTRAP_DIR/deploy-argo-cd.sh" kind

echo ""
echo "kind cluster + kgateway + Argo CD ready."
echo "Watch:  KUBECONFIG=~/.kube/config_kind kubectl -n argocd get applicationsets,applications"
echo "Make it the active cluster (kubectl + the /etc/hosts block): $SCRIPT_DIR/use-cluster.sh local"

echo "Configuring Docker container auto-restart policies..."
CURRENT_CLUSTER=$(kind get clusters | head -n 1)
docker update --restart unless-stopped $(docker ps -a -q --filter label=io.x-k8s.kind.cluster=${CURRENT_CLUSTER})
echo "Done! Your cluster will now survive Docker restarts and reboots."
