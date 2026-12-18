#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Switch this workstation between the LOCAL kind cluster (deploy-kind*.sh on
# this machine) and the REMOTE kind cluster (same scripts run on the server).
#
#   use-cluster.sh local          kubectl -> ~/.kube/config_kind,   *.kind.archistrate.dev -> 127.0.0.1
#   use-cluster.sh remote         kubectl -> ~/.kube/config-remote, *.kind.archistrate.dev -> $KIND_REMOTE_IP
#   use-cluster.sh fetch-remote   copy the server's kubeconfig into ~/.kube/config-remote
#                                 (run after every re-bootstrap of the remote cluster)
#   use-cluster.sh trust-ca [local|remote]
#                                 trust the kind CA that signs the gateway cert (the
#                                 remote one is copied by fetch-remote) in this OS's store
#   use-cluster.sh status         show what is currently active
#
# What a switch touches:
#   * ~/.kube/config becomes a symlink to the selected kubeconfig, so anything
#     using the default path (KUBECONFIG=~/.kube/config in .profile and the VS
#     Code workspace, k9s, ...) follows without re-sourcing a shell. Refuses to
#     replace a real (non-symlink) ~/.kube/config that defines clusters.
#   * A managed "# BEGIN/END archistrate-kind" block in /etc/hosts and, on WSL, in the
#     Windows hosts file (for Windows browsers; one UAC prompt per change). Any
#     uncommented entries for the same hostnames outside the block (e.g. the
#     127.0.0.1 lines scripts/bootstrap/deploy-*.sh append) are removed so the
#     block is the single source of truth. Unchanged files are not rewritten.
#     On macOS the DNS cache is flushed after a change. Pre-0.6b `*.local`
#     aliases of the managed names are removed too.
#
# Runs on Linux, WSL and macOS (BSD userland; bash 3.2 or Homebrew bash). On
# the Mac that hosts the cluster, use `local`.
#
# The local deploy scripts always use ~/.kube/config_kind explicitly, so running
# them never touches the remote cluster, whichever mode is active.
#
# Env overrides:
#   KIND_REMOTE_IP          server LAN IP (must be in kind-config.yaml certSANs) [192.168.1.47]
#   KIND_REMOTE_SSH         scp source for fetch-remote               [stevenenglehardt@$KIND_REMOTE_IP]
#   KIND_REMOTE_KUBECONFIG  kubeconfig path on the server, relative to its home [.kube/config_kind]
#   KIND_REMOTE_CA          kind CA path on the server, relative to its home [.local/state/archistrate/tls/ca.crt]
# ---------------------------------------------------------------------------
set -euo pipefail

REMOTE_IP="${KIND_REMOTE_IP:-192.168.1.47}"
REMOTE_SSH="${KIND_REMOTE_SSH:-stevenenglehardt@${REMOTE_IP}}"
REMOTE_KUBECONFIG_PATH="${KIND_REMOTE_KUBECONFIG:-.kube/config_kind}"
REMOTE_CA_PATH="${KIND_REMOTE_CA:-.local/state/archistrate/tls/ca.crt}"

# Written by kind/scripts/deploy-kgateway.sh (same TLS_DIR default).
TLS_DIR="${TLS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls}"
LOCAL_CA="$TLS_DIR/ca.crt"
REMOTE_CA="$TLS_DIR/remote-ca.crt"
KIND_DOMAIN="kind.archistrate.dev"

KUBE_DIR="$HOME/.kube"
DEFAULT_KUBECONFIG="$KUBE_DIR/config"
LOCAL_KUBECONFIG="$KUBE_DIR/config_kind"
REMOTE_KUBECONFIG="$KUBE_DIR/config-remote"

# Every hostname the kind environment serves through kgateway (kept in sync with
# the /etc/hosts loops in scripts/bootstrap/deploy-{argo-cd,kagent,kafka,...}.sh).
HOSTNAMES=(
    kagent.kind.archistrate.dev
    cd.argo.kind.archistrate.dev
    workflows.argo.kind.archistrate.dev
    events.argo.kind.archistrate.dev
    iam.kind.archistrate.dev
    agentgateway.kind.archistrate.dev
    opensearch.kind.archistrate.dev
    polaris.kind.archistrate.dev
    spark.kind.archistrate.dev
    spark-connect.kind.archistrate.dev
    grafana.kind.archistrate.dev
    jaeger.kind.archistrate.dev
    rustfs.kind.archistrate.dev
    agentregistry.kind.archistrate.dev
    kafka.kind.archistrate.dev
    kafka-broker-0.kind.archistrate.dev
    kafka-broker-1.kind.archistrate.dev
    kafka-broker-2.kind.archistrate.dev
    kafka-oauth.kind.archistrate.dev
    kafka-oauth-broker-0.kind.archistrate.dev
    kafka-oauth-broker-1.kind.archistrate.dev
    kafka-oauth-broker-2.kind.archistrate.dev
)

BEGIN_MARK="# BEGIN archistrate-kind (managed by kind/scripts/use-cluster.sh)"
END_MARK="# END archistrate-kind"
# Pre-rename (Step 0.3a) block: replaced on the next local/remote switch.
LEGACY_BEGIN_MARK="# BEGIN devenv-kind (managed by kind/scripts/use-cluster.sh)"
LEGACY_END_MARK="# END devenv-kind"

WIN_HOSTS="/mnt/c/Windows/System32/drivers/etc/hosts"
WIN_HOSTS_W='C:\Windows\System32\drivers\etc\hosts'
POWERSHELL="/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"

die() { echo "Error: $*" >&2; exit 1; }

usage() {
    sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

is_wsl() { [[ -f "$WIN_HOSTS" && -x "$POWERSHELL" ]] && grep -qi microsoft /proc/version 2>/dev/null; }

# Reads a hosts file (LF) on stdin, writes it back with the managed block set to $1.
render_hosts() {
    local ip="$1" mode="$2"
    awk -v ip="$ip" -v mode="$mode" -v names="${HOSTNAMES[*]}" -v domain=".$KIND_DOMAIN" \
        -v begin="$BEGIN_MARK" -v end="$END_MARK" \
        -v lbegin="$LEGACY_BEGIN_MARK" -v lend="$LEGACY_END_MARK" '
        BEGIN {
            n = split(names, h, " ")
            for (i = 1; i <= n; i++) {
                managed[h[i]] = 1
                # Pre-0.6b alias: <name>.local
                managed[substr(h[i], 1, length(h[i]) - length(domain)) ".local"] = 1
            }
        }
        $0 == begin || $0 == lbegin { skip = 1; next }
        skip { if ($0 == end || $0 == lend) skip = 0; next }
        /^[[:space:]]*#/ || NF < 2 { lines[++c] = $0; next }
        {
            # Drop managed names from active entries; keep any other names on the line.
            out = $1; kept = 0; dropped = 0
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) { for (j = i; j <= NF; j++) out = out " " $j; break }
                if ($i in managed) { dropped = 1; continue }
                out = out "\t" $i; kept++
            }
            if (!dropped) lines[++c] = $0
            else if (kept) lines[++c] = out
        }
        END {
            while (c > 0 && lines[c] ~ /^[[:space:]]*$/) c--
            for (i = 1; i <= c; i++) print lines[i]
            print ""
            print begin
            print "# mode: " mode
            for (i = 1; i <= n; i++) print ip "\t" h[i]
            print end
        }'
}

update_linux_hosts() {
    local ip="$1" mode="$2" new
    new="$(mktemp)"
    render_hosts "$ip" "$mode" < /etc/hosts > "$new"
    if cmp -s "$new" /etc/hosts; then
        echo "  /etc/hosts already up to date."
    else
        echo "  Updating /etc/hosts (sudo)..."
        sudo tee /etc/hosts < "$new" > /dev/null
        if [[ "$OSTYPE" == "darwin"* ]]; then
            # macOS caches lookups in mDNSResponder; flush so the new IPs apply now.
            sudo dscacheutil -flushcache
            sudo killall -HUP mDNSResponder 2>/dev/null || true
        fi
    fi
    rm -f "$new"
    if is_wsl && ! grep -qiE '^[[:space:]]*generateHosts[[:space:]]*=[[:space:]]*false' /etc/wsl.conf 2>/dev/null; then
        echo "  NOTE: WSL rewrites /etc/hosts at startup (dropping this block). Re-run this after a WSL restart,"
        echo "        or set [network] generateHosts = false in /etc/wsl.conf."
    fi
}

update_windows_hosts() {
    local ip="$1" mode="$2" new staged staged_w tmp_w inner enc
    new="$(mktemp)"
    tr -d '\r' < "$WIN_HOSTS" | render_hosts "$ip" "$mode" | sed 's/$/\r/' > "$new"
    if cmp -s "$new" "$WIN_HOSTS"; then
        echo "  Windows hosts already up to date."
        rm -f "$new"
        return
    fi

    # Stage the new file where an elevated Windows process can read it, then
    # overwrite the hosts file in place (keeps its ACL) and flush the DNS cache.
    tmp_w="$("$POWERSHELL" -NoProfile -Command '[IO.Path]::GetTempPath()' | tr -d '\r\n')"
    staged="$(wslpath -u "$tmp_w")/archistrate-kind-hosts.$$"
    cp "$new" "$staged"
    staged_w="$(wslpath -w "$staged")"
    inner="\$ErrorActionPreference = 'Stop'
\$f = Get-Item -LiteralPath '$WIN_HOSTS_W' -Force
\$ro = \$f.IsReadOnly
Copy-Item -LiteralPath '$WIN_HOSTS_W' -Destination '$WIN_HOSTS_W.archistrate.bak' -Force
if (\$ro) { \$f.IsReadOnly = \$false }
[IO.File]::WriteAllBytes('$WIN_HOSTS_W', [IO.File]::ReadAllBytes('$staged_w'))
if (\$ro) { \$f.IsReadOnly = \$true }
ipconfig /flushdns | Out-Null"
    enc="$(printf '%s' "$inner" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"

    echo "  Updating Windows hosts (approve the UAC prompt)..."
    "$POWERSHELL" -NoProfile -Command \
        "Start-Process -FilePath powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList '-NoProfile','-EncodedCommand','$enc'" \
        || { rm -f "$staged" "$new"; die "elevation was cancelled or failed; Windows hosts unchanged."; }
    rm -f "$staged"

    if cmp -s "$new" "$WIN_HOSTS"; then
        echo "  Windows hosts updated (backup: $WIN_HOSTS_W.archistrate.bak; DNS cache flushed)."
    else
        rm -f "$new"
        die "Windows hosts was not updated (check $WIN_HOSTS_W manually)."
    fi
    rm -f "$new"
}

link_kubeconfig() {
    local target="$1"
    [[ -f "$target" ]] || die "$target not found${2:+ — $2}"
    if [[ -e "$DEFAULT_KUBECONFIG" && ! -L "$DEFAULT_KUBECONFIG" ]]; then
        if grep -qE '^[[:space:]]*server:' "$DEFAULT_KUBECONFIG"; then
            die "$DEFAULT_KUBECONFIG is a real kubeconfig with clusters; move it aside first."
        fi
        mv "$DEFAULT_KUBECONFIG" "$DEFAULT_KUBECONFIG.pre-use-cluster"
    fi
    ln -sfn "$target" "$DEFAULT_KUBECONFIG"
    echo "  $DEFAULT_KUBECONFIG -> $target"
}

check_api() {
    command -v kubectl > /dev/null 2>&1 || return 0
    if kubectl --kubeconfig "$1" --request-timeout=5s get --raw /version > /dev/null 2>&1; then
        echo "  API server reachable."
    else
        echo "  WARNING: API server not reachable with $1 (cluster down, or kubeconfig stale?)."
    fi
}

switch_to() {
    local mode="$1" ip kubeconfig hint=""
    case "$mode" in
        local)  ip=127.0.0.1;    kubeconfig="$LOCAL_KUBECONFIG";  hint="create the local cluster with kind/scripts/deploy-kind-argocd.sh" ;;
        remote) ip="$REMOTE_IP"; kubeconfig="$REMOTE_KUBECONFIG"; hint="run '$0 fetch-remote' first" ;;
    esac
    echo "Switching to $mode kind cluster ($ip)..."
    link_kubeconfig "$kubeconfig" "$hint"
    update_linux_hosts "$ip" "$mode"
    if is_wsl; then update_windows_hosts "$ip" "$mode"; fi
    check_api "$kubeconfig"
    echo "Done. New shells and the VS Code terminal use KUBECONFIG=~/.kube/config."
    # A child process cannot change the calling shell's environment.
    if [[ -n "${KUBECONFIG:-}" && "$KUBECONFIG" != "$DEFAULT_KUBECONFIG" ]]; then
        echo "NOTE: this shell still has KUBECONFIG=$KUBECONFIG, which overrides the switch. Run:"
        echo "  export KUBECONFIG=\$HOME/.kube/config"
    fi
}

fetch_remote() {
    local tmp
    mkdir -p "$KUBE_DIR"
    tmp="$(mktemp "$KUBE_DIR/.config-remote.XXXXXX")"
    echo "Copying $REMOTE_SSH:$REMOTE_KUBECONFIG_PATH -> $REMOTE_KUBECONFIG ..."
    scp -q "$REMOTE_SSH:$REMOTE_KUBECONFIG_PATH" "$tmp" || { rm -f "$tmp"; die "scp failed."; }
    # kind writes the API server as 0.0.0.0/127.0.0.1; point it at the server's
    # LAN IP. No tls-server-name needed: kind-config.yaml adds that IP to certSANs.
    # (sed to a new file: `sed -i` differs between GNU and BSD/macOS.)
    sed -E "s#server: https://[^:]+:6443#server: https://${REMOTE_IP}:6443#" "$tmp" > "$tmp.new"
    mv "$tmp.new" "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$REMOTE_KUBECONFIG"
    check_api "$REMOTE_KUBECONFIG"

    mkdir -p "$TLS_DIR"
    if scp -q "$REMOTE_SSH:$REMOTE_CA_PATH" "$REMOTE_CA.new" 2>/dev/null; then
        if [[ -f "$REMOTE_CA" ]] && cmp -s "$REMOTE_CA.new" "$REMOTE_CA"; then
            rm -f "$REMOTE_CA.new"
            echo "  Remote kind CA unchanged ($REMOTE_CA)."
        else
            mv "$REMOTE_CA.new" "$REMOTE_CA"
            echo "  Remote kind CA saved to $REMOTE_CA. Trust it once: $0 trust-ca remote"
        fi
    else
        rm -f "$REMOTE_CA.new"
        echo "  WARNING: no kind CA at $REMOTE_SSH:$REMOTE_CA_PATH (run deploy-kgateway.sh there first)."
    fi
}

# Adds the kind CA to this machine's trust store (and, on WSL, the Windows user
# store that Chrome/Edge use). Firefox keeps its own store: import it there by hand.
trust_ca() {
    local which="${1:-local}" ca name win
    case "$which" in
        local)  ca="$LOCAL_CA" ;;
        remote) ca="$REMOTE_CA" ;;
        *)      usage 1 ;;
    esac
    [[ -f "$ca" ]] || die "$ca not found (local: run deploy-kgateway.sh; remote: run '$0 fetch-remote')."
    openssl x509 -noout -subject -enddate -in "$ca"
    name="archistrate-kind-$which-ca"
    if [[ "$OSTYPE" == "darwin"* ]]; then
        echo "  Adding to the macOS System keychain (sudo, then approve the trust-settings dialog on the"
        echo "  Mac's screen; macOS requires it even under sudo, so this waits until it is answered)..."
        sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$ca"
    elif [[ -d /usr/local/share/ca-certificates ]] && command -v update-ca-certificates > /dev/null; then
        echo "  Adding to the system CA bundle (sudo)..."
        sudo cp "$ca" "/usr/local/share/ca-certificates/$name.crt"
        sudo update-ca-certificates > /dev/null
    else
        echo "  WARNING: unknown trust store on this OS; import $ca by hand."
    fi
    if is_wsl; then
        win="$("$POWERSHELL" -NoProfile -Command '[IO.Path]::GetTempPath()' | tr -d '\r\n')"
        cp "$ca" "$(wslpath -u "$win")/$name.crt"
        echo "  Adding to the Windows user Root store (confirm the dialog)..."
        /mnt/c/Windows/System32/certutil.exe -user -addstore Root "$win$name.crt" > /dev/null \
            || die "certutil failed; Windows store unchanged."
        rm -f "$(wslpath -u "$win")/$name.crt"
    fi
    echo "Done. Restart the browser so it picks up the new CA."
}

status() {
    local active="(not a symlink)" hosts_ip
    [[ -L "$DEFAULT_KUBECONFIG" ]] && active="$(readlink "$DEFAULT_KUBECONFIG")"
    echo "kubeconfig : $DEFAULT_KUBECONFIG -> $active (KUBECONFIG in this shell: ${KUBECONFIG:-<unset>})"
    hosts_ip="$(awk -v b="$BEGIN_MARK" -v lb="$LEGACY_BEGIN_MARK" '$0 == b || $0 == lb {f = 1} f && $2 == "iam.kind.archistrate.dev" {print $1; exit}' /etc/hosts)"
    echo "/etc/hosts : ${hosts_ip:-no managed block}"
    if is_wsl; then
        hosts_ip="$(tr -d '\r' < "$WIN_HOSTS" | awk -v b="$BEGIN_MARK" -v lb="$LEGACY_BEGIN_MARK" '$0 == b || $0 == lb {f = 1} f && $2 == "iam.kind.archistrate.dev" {print $1; exit}')"
        echo "Windows    : ${hosts_ip:-no managed block}"
    fi
    [[ -L "$DEFAULT_KUBECONFIG" ]] && check_api "$DEFAULT_KUBECONFIG"
    return 0
}

case "${1:-}" in
    local | remote) switch_to "$1" ;;
    fetch-remote)   fetch_remote ;;
    trust-ca)       trust_ca "${2:-local}" ;;
    status)         status ;;
    -h | --help)    usage 0 ;;
    *)              usage 1 ;;
esac
