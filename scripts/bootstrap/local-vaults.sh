#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Persist the kind "local vaults" across cluster recreates.
#
# On kind every tier's secrets come from a mock vault: an in-cluster Secret
# `<name>-local-vault` seeded ONCE by scripts/bootstrap/deploy-<product>.sh and
# read by ESO. In dev/prod that vault is AWS Secrets Manager, which OUTLIVES the
# cluster. Without this script a kind recreate re-generates every password,
# which breaks anything restored from a backup: a restored Polaris realm keeps
# its old root credentials, a restored Grafana its admin password, restored
# Keycloak clients their old client secrets, and so on.
#
#   snapshot   save every `*-local-vault` Secret (all namespaces, except the
#              GitOps-managed keycloak vault) to $LOCAL_VAULTS_DIR
#   restore    re-create each saved vault Secret that does not exist yet,
#              waiting (bounded) for its namespace from the Argo CD prereq
#              waves. Optional namespace arguments restore only those
#              namespaces. Run BEFORE the seeder writes: seed_if_absent then
#              keeps the restored values.
#
# Each seeder restores its own namespace right after it appears
# (seed-namespace.sh), and scripts/argocd/deploy-applicationsets.sh runs
# `snapshot` after the seeders. Snapshots are plaintext (like the in-cluster mock vault):
# kept under the gitignored local_mount/, directory 0700, files 0600. Delete
# $LOCAL_VAULTS_DIR to start with fresh credentials (then do not restore
# databases from backups taken with the old ones).
#
# Usage:
#   scripts/bootstrap/local-vaults.sh snapshot [environment]                 # kind
#   scripts/bootstrap/local-vaults.sh restore [environment] [namespace...]  # kind
# Env:
#   LOCAL_VAULTS_DIR      default <repo>/local_mount/local-vaults
#   LOCAL_VAULTS_TIMEOUT  restore: seconds to wait for namespaces (default 300)
# ---------------------------------------------------------------------------
set -euo pipefail

ACTION="${1:-}"
ENVIRONMENT="${2:-kind}"
ONLY_NAMESPACES=" ${*:3} "
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIR="${LOCAL_VAULTS_DIR:-$REPO_ROOT/local_mount/local-vaults}"
TIMEOUT="${LOCAL_VAULTS_TIMEOUT:-300}"
# GitOps-managed (committed mock values), never snapshotted or restored.
EXCLUDE_NAMESPACES=" keycloak "

if [[ "$ENVIRONMENT" != "kind" ]]; then
  echo "==> local-vaults [$ENVIRONMENT]: nothing to do — secrets live in AWS Secrets Manager."
  exit 0
fi
command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }

snapshot() {
  mkdir -p "$DIR"; chmod 700 "$DIR"
  local n=0 ns name
  while read -r ns name; do
    [[ -z "$name" || "$EXCLUDE_NAMESPACES" == *" $ns "* ]] && continue
    ( umask 077
      kubectl -n "$ns" get secret "$name" -o json \
        | yq -p json -o yaml '{"apiVersion": "v1", "kind": "Secret",
            "metadata": {"name": .metadata.name, "namespace": .metadata.namespace},
            "type": .type, "data": .data}' > "$DIR/$ns.$name.yaml" )
    n=$((n + 1))
  done < <(kubectl get secrets -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
             | awk '$2 ~ /-local-vault$/')
  echo "==> local-vaults: saved $n vault Secret(s) to $DIR"
}

restore() {
  [[ -d "$DIR" ]] || { echo "==> local-vaults: no snapshot in $DIR (fresh credentials will be seeded)."; return 0; }
  local deadline=$((SECONDS + TIMEOUT)) f ns name restored=0 pending=()
  for f in "$DIR"/*.yaml; do
    [[ -e "$f" ]] || continue
    [[ -z "${ONLY_NAMESPACES// /}" || "$ONLY_NAMESPACES" == *" $(yq '.metadata.namespace' "$f") "* ]] && pending+=("$f")
  done
  while ((${#pending[@]})); do
    local next=()
    for f in ${pending[@]+"${pending[@]}"}; do
      ns="$(yq '.metadata.namespace' "$f")"; name="$(yq '.metadata.name' "$f")"
      if ! kubectl get namespace "$ns" >/dev/null 2>&1; then next+=("$f"); continue; fi
      if kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
        echo "    $ns/$name exists — kept as is"
      else
        kubectl create -f "$f" >/dev/null && echo "    $ns/$name restored" && restored=$((restored + 1))
      fi
    done
    pending=(${next[@]+"${next[@]}"})
    ((${#pending[@]})) || break
    if (( SECONDS >= deadline )); then
      echo "==> local-vaults: namespaces never appeared for: ${pending[*]##*/} (product not active?) — skipped."
      break
    fi
    sleep 5
  done
  echo "==> local-vaults: restored $restored vault Secret(s) from $DIR"
}

case "$ACTION" in
  snapshot) snapshot ;;
  restore) restore ;;
  *) echo "Usage: $0 snapshot [environment] | restore [environment] [namespace...]"; exit 1 ;;
esac
