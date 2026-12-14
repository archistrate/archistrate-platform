# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Host kernel prerequisites for kind (sourced by deploy-kind*.sh).
#
# kind nodes are containers, so they share the kernel of the machine that runs
# Docker, and non-namespaced sysctls (vm.max_map_count, the inotify limits)
# must be raised THERE:
#   * Linux/WSL: that kernel is the host's. Set it with sysctl and persist it in
#     /etc/sysctl.d/ (needs sudo).
#   * macOS: Docker runs in a Linux VM (Docker Desktop, OrbStack, Colima), so
#     read and set the VM kernel's value through a privileged container. Docker
#     Desktop's defaults already meet every minimum below (vm.max_map_count
#     262144, inotify 8192/1048576). A value raised this way does not survive a
#     VM restart; persist it in the VM's own config if your VM needs it.
# See infrastructure/ADDING-A-PRODUCT.md "Host kernel prerequisites (kind)".
# ---------------------------------------------------------------------------

# Reads a sysctl from the kernel the kind nodes run on.
kind_kernel_sysctl() {
    if [[ "$OSTYPE" == "darwin"* ]]; then
        docker run --rm --privileged busybox sysctl -n "$1" 2>/dev/null || echo 0
    else
        sysctl -n "$1" 2>/dev/null || echo 0
    fi
}

# ensure_kind_sysctl <name> <minimum> <sysctl.d file> <reason>
ensure_kind_sysctl() {
    local name="$1" min="$2" conf="$3" reason="$4" cur
    cur="$(kind_kernel_sysctl "$name")"
    (( cur >= min )) && return 0
    if [[ "$OSTYPE" == "darwin"* ]]; then
        echo "Setting $name=$min in the Docker VM kernel (was $cur; $reason)..."
        docker run --rm --privileged busybox sysctl -w "$name=$min" >/dev/null
        echo "  NOTE: not persistent across Docker VM restarts."
    else
        echo "Setting $name=$min on the host (was $cur; $reason; needs sudo)..."
        sudo sysctl -w "$name=$min" >/dev/null
        { grep -v "^$name=" "/etc/sysctl.d/$conf" 2>/dev/null; echo "$name=$min"; } \
            | sudo tee "/etc/sysctl.d/$conf.tmp" >/dev/null
        sudo mv "/etc/sysctl.d/$conf.tmp" "/etc/sysctl.d/$conf"
    fi
}
