#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Archistrate platform on a local kind cluster, for anyone (QUICKSTART.md).
#
#   quickstart.sh up [--without <tier>[,<tier>...]] [--yes] [--skip-host-setup]
#       Check prerequisites and Docker resources, create the kind cluster, bootstrap
#       Argo CD with the stranger-safe defaults (local CA, fresh databases, no owner
#       tokens), add the managed /etc/hosts block and trust the local CA (sudo),
#       wait for the apps, then print the URLs and the seeded login.
#       --without drops optional tiers, plus every tier that needs them.
#   quickstart.sh tiers                 list the tiers, their memory and dependencies
#   quickstart.sh hosts [<ip>]          (re)write the /etc/hosts block [127.0.0.1]
#   quickstart.sh teardown [--purge]    delete the cluster and the /etc/hosts block;
#                                       --purge also deletes the persisted data and
#                                       this machine's local CA (and untrusts it)
#
# Env:
#   ARGOCD_REPO_TOKEN   read token for a private repo (not needed once it is public)
#   GHCR_USER/GHCR_TOKEN  GHCR read credentials (not needed once the images are public)
#   OPENAI_API_KEY      optional: enables kagent's OpenAI models
#   ARGOCD_TARGET_REVISION  deploy a pushed branch instead of main
#   QUICKSTART_WAIT     seconds to wait for all apps to be Healthy [3600]
#   QUICKSTART_FORCE=1  skip the Docker memory check
# The archistrate.dev owner's extras (Let's Encrypt, the LAN DNS record, backups)
# come from the owner profile in senglehardt/devenv, not from this script.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=SCRIPTDIR/lib-hosts.sh
source "$SCRIPT_DIR/lib-hosts.sh"

CLUSTER_NAME="archistrate"
KIND_KUBECONFIG="$HOME/.kube/config_kind"
# `hosts` follows an exported KUBECONFIG (e.g. a remote kind cluster); `up` always uses kind's.
export KUBECONFIG="${KUBECONFIG:-$KIND_KUBECONFIG}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/archistrate"
TLS_DIR="${TLS_DIR:-$STATE_DIR/tls}"
OVERLAY="$STATE_DIR/quickstart-values.yaml"
LOCAL_MOUNT="$REPO_ROOT/local_mount"
LOGIN_USER="platform-admin"

die() { echo "Error: $*" >&2; exit 1; }
usage() { sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# --- Tiers -------------------------------------------------------------------
# One ApplicationSet each (infrastructure/environments/kind/applicationsets/).
# Memory: observed working set on the owner's cluster, MiB. Needs: removing a
# tier also removes every tier that needs it (soft needs too: a degraded
# element stalls the later ApplicationSet waves).
CORE_TIERS="shared-infra cert-manager postgres rustfs keycloak"
CORE_MIB=9400 # the core tiers + kube-system, Argo CD and kgateway
OPTIONAL_TIERS="agentgateway kafka monitoring argo-workflows polaris substrate kagent spark clickhouse opensearch jaeger agentregistry integrations"

tier_mib() {
    case "$1" in
        kafka) echo 4600 ;; opensearch) echo 4100 ;; monitoring) echo 2000 ;;
        substrate) echo 600 ;; spark) echo 500 ;; polaris) echo 400 ;;
        clickhouse) echo 1100 ;; argo-workflows | kagent) echo 300 ;; *) echo 100 ;;
    esac
}
tier_needs() {
    case "$1" in
        argo-workflows | polaris) echo "monitoring" ;;
        substrate) echo "monitoring agentgateway" ;;
        kagent) echo "substrate agentgateway" ;;
        spark) echo "polaris argo-workflows kafka" ;;
        clickhouse) echo "kafka monitoring polaris" ;;
        opensearch) echo "kafka kagent agentgateway substrate" ;;
        jaeger) echo "opensearch agentgateway" ;;
        agentregistry) echo "kagent agentgateway substrate" ;;
        integrations) echo "kagent opensearch" ;;
        *) echo "" ;;
    esac
}
tier_desc() {
    case "$1" in
        agentgateway) echo "AI/MCP gateway (LLM egress, JWT policies) + its UI" ;;
        kafka) echo "Strimzi Kafka with Keycloak OAuth" ;;
        monitoring) echo "Prometheus, Alertmanager, Grafana" ;;
        argo-workflows) echo "Argo Workflows + Events" ;;
        polaris) echo "Apache Polaris (Iceberg REST catalog)" ;;
        substrate) echo "Agent Substrate (runs kagent agents)" ;;
        kagent) echo "kagent (agents, UI)" ;;
        spark) echo "Spark operator + History Server" ;;
        clickhouse) echo "ClickHouse (analytics SQL; alpha operator)" ;;
        opensearch) echo "OpenSearch + Dashboards (RAG, traces)" ;;
        jaeger) echo "Jaeger tracing UI" ;;
        agentregistry) echo "Agent Registry" ;;
        integrations) echo "cross-tier wiring: RustFS console SSO, LLM egress keys" ;;
    esac
}
tier_url() {
    case "$1" in
        core) echo "https://cd.argo.$KIND_DOMAIN https://rustfs.$KIND_DOMAIN https://iam.$KIND_DOMAIN/realms/platform/account" ;;
        agentgateway) echo "https://agentgateway.$KIND_DOMAIN" ;;
        monitoring) echo "https://grafana.$KIND_DOMAIN" ;;
        argo-workflows) echo "https://workflows.argo.$KIND_DOMAIN" ;;
        kagent) echo "https://kagent.$KIND_DOMAIN" ;;
        spark) echo "https://spark.$KIND_DOMAIN" ;;
        opensearch) echo "https://opensearch.$KIND_DOMAIN" ;;
        jaeger) echo "https://jaeger.$KIND_DOMAIN" ;;
        agentregistry) echo "https://agentregistry.$KIND_DOMAIN" ;;
        *) echo "" ;;
    esac
}
in_list() { [[ " $2 " == *" $1 "* ]]; }

# Sets REMOVED (space-separated) from a comma-separated --without list, plus the cascade.
resolve_removed() {
    local t n changed=1
    REMOVED=""
    REMOVED_WHY=""
    for t in ${1//,/ }; do
        in_list "$t" "$CORE_TIERS" && die "'$t' is a core tier and can't be removed (core: $CORE_TIERS)."
        in_list "$t" "$OPTIONAL_TIERS" || die "unknown tier '$t' (see: $0 tiers)."
        in_list "$t" "$REMOVED" || REMOVED="$REMOVED $t"
    done
    while ((changed)); do
        changed=0
        for t in $OPTIONAL_TIERS; do
            in_list "$t" "$REMOVED" && continue
            for n in $(tier_needs "$t"); do
                if in_list "$n" "$REMOVED"; then
                    REMOVED="$REMOVED $t"
                    REMOVED_WHY="$REMOVED_WHY"$'\n'"  also removing $t (needs $n)"
                    changed=1
                    break
                fi
            done
        done
    done
}

list_tiers() {
    local t
    printf '%-15s %7s  %-38s %s\n' TIER "~MEMORY" "NEEDS" "WHAT"
    printf '%-15s %7s  %-38s %s\n' core "$((CORE_MIB / 1024)) GiB" "-" "$CORE_TIERS (always on)"
    for t in $OPTIONAL_TIERS; do
        printf '%-15s %7s  %-38s %s\n' "$t" "$(awk -v m="$(tier_mib "$t")" 'BEGIN { printf "%.1f GiB", m / 1024 }')" \
            "$(tier_needs "$t" | sed 's/^$/-/')" "$(tier_desc "$t")"
    done
    echo
    echo "Opt out with: $0 up --without <tier>[,<tier>...]  (e.g. --without kafka,opensearch saves ~10 GiB)"
}

# --- Checks ------------------------------------------------------------------
check_prereqs() {
    local cmd missing=""
    for cmd in docker kind kubectl helm yq jq openssl curl git; do
        command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
    done
    [[ -z "$missing" ]] || die "missing tools:$missing (see QUICKSTART.md)."
    grep -q mikefarah <<<"$(yq --version 2>&1)" || die "yq must be mikefarah/yq v4 (https://github.com/mikefarah/yq), not the Python yq."
    docker info >/dev/null 2>&1 || die "Docker is not running (or this user can't reach it)."
}

check_resources() {
    local need_mib="$1" mem_bytes ncpu have_mib min_mib rec_mib
    read -r mem_bytes ncpu < <(docker info --format '{{.MemTotal}} {{.NCPU}}')
    have_mib=$((mem_bytes / 1048576))
    # Every kind node sees the whole Docker VM, so usage (plus page cache for
    # Kafka/OpenSearch and startup peaks) is the limit, not the pods' requests.
    min_mib=$((need_mib * 13 / 10))
    rec_mib=$((need_mib * 9 / 5))
    echo "Docker: $(((have_mib + 512) / 1024)) GiB memory, $ncpu CPUs. Selected tiers: ~$(((need_mib + 1023) / 1024)) GiB in use;" \
         "minimum $(((min_mib + 1023) / 1024)) GiB, recommended $(((rec_mib + 1023) / 1024)) GiB."
    # Docker Desktop reports about 1 GiB less than its setting (e.g. 40 GB -> 39.1 GiB).
    have_mib=$((have_mib + 1024))
    if ((have_mib < min_mib)); then
        if [[ "${QUICKSTART_FORCE:-0}" == "1" ]]; then
            echo "WARNING: below the minimum (QUICKSTART_FORCE=1); expect evictions and restarts."
        else
            echo "Error: give Docker more memory (Docker Desktop: Settings > Resources), or drop tiers:" >&2
            echo "       $0 tiers   (then up --without ...; QUICKSTART_FORCE=1 skips this check)" >&2
            exit 1
        fi
    elif ((have_mib < rec_mib)); then
        echo "WARNING: below the recommended memory; the first sync may be slow."
    fi
    ((ncpu >= 8)) || echo "WARNING: fewer than 8 CPUs (12+ recommended for every tier); the bootstrap will be slow."
}

check_tokens() {
    if [[ -z "${ARGOCD_REPO_TOKEN:-}" && "${ARGOCD_REPO_PUBLIC:-0}" != "1" ]]; then
        local url
        url="$(yq -r '.global.repoURL' "$REPO_ROOT/infrastructure/bootstrap/values.yaml")"
        if GIT_TERMINAL_PROMPT=0 git ls-remote "$url" HEAD >/dev/null 2>&1 </dev/null; then
            export ARGOCD_REPO_PUBLIC=1
            echo "GitOps repo is public: Argo CD reads it without a token."
        else
            die "$url is not publicly readable: export ARGOCD_REPO_TOKEN (fine-grained, Contents: read)."
        fi
    fi
    [[ -n "${GHCR_TOKEN:-}${GITHUB_TOKEN:-}" ]] || echo "No GHCR_TOKEN: images are pulled anonymously (needs public GHCR packages)."
    [[ -n "${OPENAI_API_KEY:-}" ]] || echo "No OPENAI_API_KEY: kagent's OpenAI models stay unavailable (seed later: scripts/bootstrap/deploy-kagent.sh)."
    [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]] || echo "CLOUDFLARE_API_TOKEN set: the gateway gets a Let's Encrypt certificate (owner setup)."
}

# --- Steps -------------------------------------------------------------------
write_overlay() {
    local t files=""
    mkdir -p "$STATE_DIR"
    for t in $REMOVED; do files="$files,kind-$t.yaml"; done
    if [[ -n "$files" ]]; then
        printf '# Written by kind/scripts/quickstart.sh: tiers opted out with --without.\napplicationSets:\n  exclude: "{%s}"\n' \
            "${files#,}" > "$OVERLAY"
        export BOOTSTRAP_VALUES_EXTRA="${BOOTSTRAP_VALUES_EXTRA:+$BOOTSTRAP_VALUES_EXTRA:}$OVERLAY"
    else
        rm -f "$OVERLAY"
    fi
}

host_setup() {
    local names=() name
    while IFS= read -r name; do names+=("$name"); done < <(kind_gateway_hostnames)
    echo "==> /etc/hosts block (${#names[@]} names -> 127.0.0.1) and trusting the local CA (sudo)..."
    sudo -v
    hosts_write 127.0.0.1 quickstart "${names[@]}"
    "$SCRIPT_DIR/use-cluster.sh" trust-ca local
    echo "==> Checking that every name resolves to 127.0.0.1..."
    hosts_check 127.0.0.1 "${names[@]}" || die "some names don't resolve to 127.0.0.1 (a VPN or DNS override?). See QUICKSTART.md."
}

wait_for_apps() {
    local timeout="${QUICKSTART_WAIT:-3600}" deadline counts total healthy last="" changed=$SECONDS nudged="" app
    deadline=$((SECONDS + timeout))
    echo "==> Waiting for every Argo CD Application to be Synced and Healthy (up to ${timeout}s)..."
    while :; do
        counts="$(kubectl -n argocd get applications.argoproj.io -o json 2>/dev/null \
            | jq -r '"\(.items | length) \([.items[] | select(.status.health.status == "Healthy" and .status.sync.status == "Synced")] | length)"' \
            || echo "0 0")"
        read -r total healthy <<<"$counts"
        if [[ "$counts" != "$last" ]]; then echo "    $healthy/$total Synced+Healthy"; last="$counts"; changed=$SECONDS; fi
        ((total > 0 && healthy == total)) && return 0
        # A RollingSync step can finish without syncing an app: it stays OutOfSync/Missing
        # with auto-sync left disabled and no operation. Sync it once (as in the Argo CD
        # UI), with its own sync options. Once per stall.
        if ((SECONDS - changed >= 300)) && [[ "$nudged" != "$counts" ]]; then
            nudged="$counts"
            while read -r app opts; do
                [[ -n "$app" ]] || continue
                echo "    $app was skipped by its RollingSync step; syncing it once."
                kubectl -n argocd patch applications.argoproj.io "$app" --type merge \
                    -p "{\"operation\":{\"initiatedBy\":{\"username\":\"quickstart\"},\"sync\":{\"syncOptions\":$opts}}}" >/dev/null
            done < <(kubectl -n argocd get applications.argoproj.io -o json | jq -r '.items[]
                | select(.status.sync.status == "OutOfSync" and .status.operationState == null
                         and .spec.syncPolicy.automated.enabled == false)
                | "\(.metadata.name) \(.spec.syncPolicy.syncOptions // [] | tojson)"')
        fi
        if ((SECONDS >= deadline)); then
            echo "WARNING: not all apps are Healthy yet; check: kubectl -n argocd get applications" >&2
            return 0
        fi
        sleep 30
    done
}

print_summary() {
    local t url password
    password="$(kubectl -n keycloak get secret keycloak-local-vault -o jsonpath='{.data.platform-admin-password}' | base64 -d)"
    echo
    echo "=== Archistrate is up ==="
    echo "Sign in with Keycloak as $LOGIN_USER / $password (generated for this cluster; see infrastructure/IDENTITIES.md)."
    for t in core $OPTIONAL_TIERS; do
        in_list "$t" "$REMOVED" && continue
        for url in $(tier_url "$t"); do echo "  $url"; done
    done
    echo "Argo CD break-glass admin password:"
    echo "  kubectl --kubeconfig $KUBECONFIG -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
    echo "kubectl: export KUBECONFIG=$KUBECONFIG"
    echo "Firefox keeps its own trust store: import $TLS_DIR/ca.crt there (QUICKSTART.md)."
}

cmd_up() {
    local without="" yes="" skip_hosts="" t need_mib
    while (($#)); do
        case "$1" in
            --without) [[ $# -ge 2 ]] || usage 1; without="$without,$2"; shift 2 ;;
            --without=*) without="$without,${1#--without=}"; shift ;;
            --yes | -y) yes=1; shift ;;
            --skip-host-setup) skip_hosts=1; shift ;;
            -h | --help) usage 0 ;;
            *) usage 1 ;;
        esac
    done
    resolve_removed "$without"
    [[ -z "$REMOVED_WHY" ]] || echo "Opt-outs:$REMOVED_WHY"
    [[ -z "$REMOVED" ]] || echo "Not installing:$REMOVED"
    need_mib=$CORE_MIB
    for t in $OPTIONAL_TIERS; do in_list "$t" "$REMOVED" || need_mib=$((need_mib + $(tier_mib "$t"))); done

    check_prereqs
    check_resources "$need_mib"
    check_tokens

    if grep -qx "$CLUSTER_NAME" < <(kind get clusters 2>/dev/null) && [[ -z "$yes" ]]; then
        read -r -p "kind cluster '$CLUSTER_NAME' exists and will be DELETED. Continue? [y/N] " t
        [[ "$t" == [yY]* ]] || die "aborted."
    fi

    write_overlay
    export TLS_DIR KUBECONFIG="$KIND_KUBECONFIG"
    "$SCRIPT_DIR/deploy-kind-argocd.sh"

    [[ -n "$skip_hosts" ]] || host_setup
    wait_for_apps
    if ! in_list keycloak "$REMOVED"; then
        bash "$REPO_ROOT/scripts/bootstrap/sync-keycloak-realm.sh" kind \
            || echo "WARNING: realm sync failed; re-run scripts/bootstrap/sync-keycloak-realm.sh kind"
    fi
    print_summary
    [[ -z "$skip_hosts" ]] || echo "Host setup skipped: run '$0 hosts' and 'kind/scripts/use-cluster.sh trust-ca' on the browser's machine."
}

cmd_hosts() {
    local ip="${1:-127.0.0.1}" names=() name
    while IFS= read -r name; do names+=("$name"); done < <(kind_gateway_hostnames)
    hosts_write "$ip" quickstart "${names[@]}"
    hosts_check "$ip" "${names[@]}" && echo "All ${#names[@]} names resolve to $ip."
}

untrust_ca() {
    local name="archistrate-kind-local-ca"
    if [[ "$OSTYPE" == "darwin"* ]]; then
        sudo security remove-trusted-cert -d "$TLS_DIR/ca.crt" 2>/dev/null || true
        sudo security delete-certificate -c "$(openssl x509 -noout -subject -nameopt multiline -in "$TLS_DIR/ca.crt" \
            | awk -F' = ' '/commonName/ { print $2 }')" /Library/Keychains/System.keychain 2>/dev/null || true
    elif [[ -f "/usr/local/share/ca-certificates/$name.crt" ]]; then
        sudo rm -f "/usr/local/share/ca-certificates/$name.crt"
        sudo update-ca-certificates --fresh >/dev/null
    else
        local anchor
        for anchor in /etc/pki/ca-trust/source/anchors /etc/ca-certificates/trust-source/anchors; do
            if [[ -f "$anchor/$name.crt" ]]; then sudo rm -f "$anchor/$name.crt"; sudo update-ca-trust; fi
        done
    fi
    if command -v certutil >/dev/null 2>&1 && [[ -d "$HOME/.pki/nssdb" ]]; then
        certutil -d "sql:$HOME/.pki/nssdb" -D -n "$name" 2>/dev/null || true
    fi
    # WSL: trust-ca also added it to the Windows user Root store.
    if [[ -x /mnt/c/Windows/System32/certutil.exe ]] && grep -qi microsoft /proc/version 2>/dev/null; then
        /mnt/c/Windows/System32/certutil.exe -user -delstore Root \
            "$(openssl x509 -noout -serial -in "$TLS_DIR/ca.crt" | cut -d= -f2)" >/dev/null 2>&1 || true
    fi
}

cmd_teardown() {
    local purge=""
    [[ "${1:-}" == "--purge" ]] && purge=1
    command -v kind >/dev/null 2>&1 && kind delete cluster --name "$CLUSTER_NAME"
    echo "==> Removing the /etc/hosts block..."
    hosts_write "" removed || echo "WARNING: couldn't update $HOSTS_FILE; delete its '# BEGIN archistrate' block by hand." >&2
    rm -f "$OVERLAY"
    if [[ -n "$purge" ]]; then
        echo "==> Deleting persisted data ($LOCAL_MOUNT) and this machine's local CA ($TLS_DIR)..."
        # The pods wrote as other UIDs: delete as root inside a throwaway container.
        [[ -d "$LOCAL_MOUNT" ]] && docker run --rm -v "$LOCAL_MOUNT:/data" busybox sh -c 'rm -rf /data/* /data/.[!.]*'
        if [[ -f "$TLS_DIR/ca.crt" ]]; then untrust_ca; fi
        rm -rf "$TLS_DIR"
    fi
    echo "Done."
}

# No default command: `up` deletes and rebuilds the cluster, so it must be asked for.
case "${1:-}" in
    up) shift; cmd_up "$@" ;;
    "" | -h | --help | help) usage 0 ;;
    -*) echo "Error: '$1' needs a command; did you mean: $0 up $*" >&2; exit 1 ;;
    tiers) list_tiers ;;
    hosts) shift; cmd_hosts "$@" ;;
    teardown) shift; cmd_teardown "$@" ;;
    *) usage 1 ;;
esac
