# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Sourced by the per-product seeders (scripts/bootstrap/deploy-<product>.sh).
#
#   wait_for_seed_namespace <namespace> <tier> <environment>
#
# Call it AFTER the seeder's /etc/hosts step and BEFORE it writes its vault:
#   1. SEED_HOSTS_ONLY=1 -> exit 0 here. deploy-applicationsets.sh runs every
#      seeder this way first, one at a time, so sudo prompts are serial and up
#      front, then runs the real seeders in parallel.
#   2. Wait for the namespace (an Argo CD prereq app creates it). With the
#      ApplicationSet waves a late tier's namespace appears 20-30 min into a
#      bootstrap, so deploy-applicationsets.sh raises the wait.
#        NAMESPACE_WAIT_TIMEOUT  seconds (default 180)
#   3. Restore this namespace's saved local vaults (local-vaults.sh) before
#      the seeder writes, so seed_if_absent keeps the restored values instead
#      of generating fresh credentials that no longer match restored databases.
# ---------------------------------------------------------------------------

wait_for_seed_namespace() {
  local ns="$1" tier="$2" env="$3" timeout="${NAMESPACE_WAIT_TIMEOUT:-180}"
  [[ -n "${SEED_HOSTS_ONLY:-}" ]] && exit 0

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
