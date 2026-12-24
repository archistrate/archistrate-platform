# shellcheck shell=bash
# ---------------------------------------------------------------------------
# The managed /etc/hosts block for the kind gateway hostnames, shared by
# kind/scripts/quickstart.sh and kind/scripts/use-cluster.sh. Bash 3.2-safe
# (macOS) and BSD/GNU-neutral.
#
#   # BEGIN archistrate (managed by kind/scripts)
#   # mode: local
#   127.0.0.1   iam.kind.archistrate.dev
#   ...
#   # END archistrate
#
# Uncommented entries for the managed names outside the block (e.g. the
# 127.0.0.1 lines older seeders appended) are removed, so the block is the
# single source of truth. Older markers (archistrate-kind, devenv-kind) and
# pre-0.6b `*.local` aliases are replaced too.
#
# Public DNS also maps *.kind.archistrate.dev to the archistrate.dev owner's
# kind host on their LAN; everyone else needs this block.
#
# Env: HOSTS_FILE (default /etc/hosts; tests point it at a scratch file, which
# is then written without sudo).
# ---------------------------------------------------------------------------

KIND_DOMAIN="kind.archistrate.dev"
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
HOSTS_BEGIN_MARK="# BEGIN archistrate (managed by kind/scripts)"
HOSTS_END_MARK="# END archistrate"
# Earlier markers, replaced on the next write.
HOSTS_LEGACY_MARKS="# BEGIN archistrate-kind (managed by kind/scripts/use-cluster.sh)|# END archistrate-kind|# BEGIN devenv-kind (managed by kind/scripts/use-cluster.sh)|# END devenv-kind"

# Every hostname the kind gateway serves, known before the cluster exists. New
# gateway hostnames go here; kind_gateway_hostnames adds the live routes' names.
KIND_HOSTNAMES=(
    "kagent.$KIND_DOMAIN"
    "cd.argo.$KIND_DOMAIN"
    "workflows.argo.$KIND_DOMAIN"
    "events.argo.$KIND_DOMAIN"
    "iam.$KIND_DOMAIN"
    "agentgateway.$KIND_DOMAIN"
    "opensearch.$KIND_DOMAIN"
    "polaris.$KIND_DOMAIN"
    "spark.$KIND_DOMAIN"
    "spark-connect.$KIND_DOMAIN"
    "grafana.$KIND_DOMAIN"
    "jaeger.$KIND_DOMAIN"
    "rustfs.$KIND_DOMAIN"
    "agentregistry.$KIND_DOMAIN"
    "clickhouse.$KIND_DOMAIN"
    "clickhouse-native.$KIND_DOMAIN"
    "kafka.$KIND_DOMAIN"
    "kafka-broker-0.$KIND_DOMAIN"
    "kafka-broker-1.$KIND_DOMAIN"
    "kafka-broker-2.$KIND_DOMAIN"
    "kafka-oauth.$KIND_DOMAIN"
    "kafka-oauth-broker-0.$KIND_DOMAIN"
    "kafka-oauth-broker-1.$KIND_DOMAIN"
    "kafka-oauth-broker-2.$KIND_DOMAIN"
    # workloads examples/11-kafka-markets console (Kafka lab).
    "kafka-lab.$KIND_DOMAIN"
    # workloads examples/05-edge-exposure.
    "ex-05-edge.$KIND_DOMAIN"
)

# Prints the baseline names plus every concrete *.kind.archistrate.dev hostname
# on the cluster's Gateway listeners and HTTP/gRPC/TLS routes (when reachable),
# sorted and unique.
kind_gateway_hostnames() {
    {
        printf '%s\n' "${KIND_HOSTNAMES[@]}"
        if command -v kubectl >/dev/null 2>&1 && kubectl --request-timeout=5s get --raw /version >/dev/null 2>&1; then
            kubectl get gateways.gateway.networking.k8s.io -A \
                -o jsonpath='{range .items[*]}{range .spec.listeners[*]}{.hostname}{"\n"}{end}{end}' 2>/dev/null || true
            local kind
            for kind in httproutes grpcroutes tlsroutes; do
                kubectl get "$kind.gateway.networking.k8s.io" -A \
                    -o jsonpath='{range .items[*]}{range .spec.hostnames[*]}{@}{"\n"}{end}{end}' 2>/dev/null || true
            done
        fi
    } | awk -v d=".$KIND_DOMAIN" 'length($0) > length(d) && substr($0, length($0) - length(d) + 1) == d && $0 !~ /\*/' \
      | sort -u
}

# Reads a hosts file (LF) on stdin and writes it with the managed block set to
# <ip> for the remaining arguments' names. An empty <ip> removes the block.
render_hosts() {
    local ip="$1" mode="$2"
    shift 2
    awk -v ip="$ip" -v mode="$mode" -v names="$*" -v domain=".$KIND_DOMAIN" \
        -v begin="$HOSTS_BEGIN_MARK" -v end="$HOSTS_END_MARK" -v legacy="$HOSTS_LEGACY_MARKS" '
        BEGIN {
            n = split(names, h, " ")
            for (i = 1; i <= n; i++) {
                managed[h[i]] = 1
                # Pre-0.6b alias: <name>.local
                managed[substr(h[i], 1, length(h[i]) - length(domain)) ".local"] = 1
            }
            split(legacy, l, "|")
            lbegin[begin] = 1; lend[end] = 1
            for (i = 1; i in l; i += 2) { lbegin[l[i]] = 1; lend[l[i + 1]] = 1 }
        }
        $0 in lbegin { skip = 1; next }
        skip { if ($0 in lend) skip = 0; next }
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
            if (ip == "") exit
            print ""
            print begin
            print "# mode: " mode
            for (i = 1; i <= n; i++) print ip "\t" h[i]
            print end
        }'
}

# hosts_write <ip> <mode> [names...]: writes the block (an empty <ip> removes
# it) only if the file changes; sudo only for the real /etc/hosts.
hosts_write() {
    local new
    new="$(mktemp)"
    render_hosts "$@" < "$HOSTS_FILE" > "$new"
    # The "# mode:" label is informational: a change to it alone isn't worth a sudo.
    if cmp -s <(grep -v '^# mode: ' "$new") <(grep -v '^# mode: ' "$HOSTS_FILE"); then
        echo "  $HOSTS_FILE already up to date."
    elif [[ "$HOSTS_FILE" != /etc/hosts ]]; then
        cat "$new" > "$HOSTS_FILE"
        echo "  $HOSTS_FILE updated."
    else
        echo "  Updating /etc/hosts (sudo)..."
        # shellcheck disable=SC2024 # the input is a user-readable temp file
        sudo tee /etc/hosts < "$new" > /dev/null
        if [[ "$OSTYPE" == "darwin"* ]]; then
            # macOS caches lookups in mDNSResponder; flush so the new IPs apply now.
            sudo dscacheutil -flushcache
            sudo killall -HUP mDNSResponder 2>/dev/null || true
        fi
    fi
    rm -f "$new"
}

# Prints the first IPv4 address <name> resolves to through the OS resolver
# (honours /etc/hosts), or nothing.
resolve_ipv4() {
    if [[ "$OSTYPE" == "darwin"* ]]; then
        dscacheutil -q host -a name "$1" 2>/dev/null | awk '/^ip_address:/ { print $2; exit }'
    elif command -v getent >/dev/null 2>&1; then
        getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }'
    else
        python3 -c 'import socket, sys; print(socket.gethostbyname(sys.argv[1]))' "$1" 2>/dev/null
    fi
}

# hosts_check <ip> [names...]: every name must resolve to <ip>; lists the others.
hosts_check() {
    local ip="$1" name got bad=0
    shift
    for name in "$@"; do
        got="$(resolve_ipv4 "$name")"
        if [[ "$got" != "$ip" ]]; then
            echo "  $name resolves to '${got:-nothing}', not $ip" >&2
            bad=1
        fi
    done
    return "$bad"
}
