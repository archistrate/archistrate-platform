# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Sourced by the per-product seeders (scripts/bootstrap/deploy-<product>.sh).
#
#   wait_for_seed_namespace <namespace> <tier> <environment>
#
# Call it BEFORE the seeder writes its vault:
#   1. Wait for the namespace (an Argo CD prereq app creates it). With the
#      ApplicationSet waves a late tier's namespace appears 20-30 min into a
#      bootstrap, so deploy-applicationsets.sh raises the wait.
#        NAMESPACE_WAIT_TIMEOUT  seconds (default 180)
#   2. Restore this namespace's saved local vaults (local-vaults.sh) before
#      the seeder writes, so seed_if_absent keeps the restored values instead
#      of generating fresh credentials that no longer match restored databases.
# ---------------------------------------------------------------------------

wait_for_seed_namespace() {
  local ns="$1" tier="$2" env="$3" timeout="${NAMESPACE_WAIT_TIMEOUT:-180}"

  echo "==> Waiting for namespace '$ns' (created by the Argo CD prereq wave; up to ${timeout}s)..."
  local deadline=$((SECONDS + timeout))
  until kubectl get namespace "$ns" >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      echo "Error: namespace '$ns' did not appear within ${timeout}s."
      echo "Bootstrap Argo CD + the $tier ApplicationSet first: scripts/bootstrap/deploy-argo-cd.sh $env"
      exit 1
    fi
    sleep 5
  done

  bash "$(dirname "${BASH_SOURCE[0]}")/local-vaults.sh" restore "$env" "$ns" \
    || { echo "Error: restoring the saved local vaults of '$ns' failed; not seeding (it would replace them)."; exit 1; }
}

# --- Helpers for seeders that only generate values ---------------------------
#   use_seed_cluster                              tools + kubeconfig checks
#   ensure_vault <namespace> <vault>              create the vault if missing
#   seed_vault_key <namespace> <vault> <key> <value>   set once, kept on re-run

use_seed_cluster() {
  local tool candidate
  for tool in kubectl openssl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Error: $tool is required."; exit 1; }
  done
  if [[ -z "${KUBECONFIG:-}" ]]; then
    for candidate in "$HOME/.kube/config_kind" "$HOME/.kube/config"; do
      if [[ -f "$candidate" ]] && kubectl --kubeconfig "$candidate" config current-context >/dev/null 2>&1; then
        export KUBECONFIG="$candidate"; break
      fi
    done
    [[ -n "${KUBECONFIG:-}" ]] || { echo "Error: no valid kubeconfig with a current context was found."; exit 1; }
  fi
  kubectl cluster-info >/dev/null 2>&1 || { echo "Error: cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }
}

ensure_vault() {
  kubectl -n "$1" get secret "$2" >/dev/null 2>&1 || kubectl -n "$1" create secret generic "$2" >/dev/null
}

# The value goes through stdin, so it never shows up in the process list.
seed_vault_key() {
  local current
  current="$(kubectl -n "$1" get secret "$2" -o "go-template={{ with .data }}{{ index . \"$3\" }}{{ end }}")"
  [[ -z "$current" || "$current" == "<no value>" ]] || return 0
  printf '{"data":{"%s":"%s"}}' "$3" "$(printf '%s' "$4" | base64 | tr -d '\n')" \
    | kubectl -n "$1" patch secret "$2" --type merge --patch-file /dev/stdin >/dev/null
}
