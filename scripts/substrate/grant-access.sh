#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Grant (or revoke) a role in Agent Substrate's access policy, global or per
# atespace, as the break-glass bootstrap owner `ate-system/substrate-admin`.
#
# Substrate authorizes people by principal (`user:<Keycloak sub>`), not by
# Keycloak group, and access policies are live state (not Git), so grants must
# be re-applied after a rebuild or when a user is recreated (new sub). The
# local identities script calls this through its `substrate_grant` verb.
#
# The admin token (10 min) and the policy manifest live in a private temp
# directory that is removed on exit: nothing is written to the working tree.
#
# Usage:
#   scripts/substrate/grant-access.sh <sub|user:principal> <owner|viewer> [-a <atespace>] [--revoke]
#     sub          a Keycloak user id (token `sub`); `user:` is prefixed if missing
#     -a NAME      the atespace's policy instead of the global one
#     --revoke     remove the principal from the role (drops an empty binding)
#
# Env: KUBECONFIG (honoured; default ~/.kube/config_kind if present)
# Requires: kubectl, kubectl-ate (scripts/local_installs/install-kubectl-ate.sh), yq.
# ---------------------------------------------------------------------------
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^# Env:/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1; exit 2; }
[[ $# -ge 2 ]] || usage
PRINCIPAL="$1"; ROLE="$2"; shift 2
SCOPE=(--global); SCOPE_NAME="global"; REVOKE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -a|--atespace) SCOPE=(-a "$2"); SCOPE_NAME="atespace $2"; shift 2 ;;
    --revoke) REVOKE=1; shift ;;
    *) usage ;;
  esac
done
[[ "$PRINCIPAL" == user:* ]] || PRINCIPAL="user:$PRINCIPAL"
[[ "$ROLE" =~ ^[a-z][a-z-]*$ ]] || { echo "Error: invalid role '$ROLE'"; exit 2; }

for c in kubectl yq; do command -v "$c" >/dev/null 2>&1 || { echo "Error: $c is required."; exit 1; }; done
kubectl ate --version >/dev/null 2>&1 || { echo "Error: kubectl-ate is required (scripts/local_installs/install-kubectl-ate.sh)."; exit 1; }
if [[ -z "${KUBECONFIG:-}" && -f "$HOME/.kube/config_kind" ]]; then export KUBECONFIG="$HOME/.kube/config_kind"; fi

TMP="$(mktemp -d)"; chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT
kubectl -n ate-system create token substrate-admin --audience api.ate-system.svc --duration 10m > "$TMP/admin.token"
ATE=(kubectl ate --token-file "$TMP/admin.token")

"${ATE[@]}" get access-policy "${SCOPE[@]}" -o yaml > "$TMP/policy.yaml" 2> "$TMP/err" || { cat "$TMP/err" >&2; exit 1; }
export P="$PRINCIPAL" R="$ROLE"
has_member() { [[ "$(yq '[.bindings[]? | select(.role == strenv(R)) | .members[]? | select(. == strenv(P))] | length' "$TMP/policy.yaml")" != "0" ]]; }

if [[ ! -s "$TMP/policy.yaml" ]]; then
  # No policy yet (`<scope> has no access policy`): create it.
  if [[ "$REVOKE" == 1 ]]; then echo "= $SCOPE_NAME has no access policy; nothing to revoke"; exit 0; fi
  yq -n '.bindings = [{"role": strenv(R), "members": [strenv(P)]}]' > "$TMP/policy.yaml"
  "${ATE[@]}" create access-policy "${SCOPE[@]}" -f "$TMP/policy.yaml" >/dev/null
  echo "+ $SCOPE_NAME: $ROLE <- $PRINCIPAL (policy created)"
  exit 0
fi

if [[ "$REVOKE" == 1 ]]; then
  has_member || { echo "= $SCOPE_NAME: $PRINCIPAL does not have $ROLE"; exit 0; }
  yq -i '(.bindings[] | select(.role == strenv(R)) | .members) |= map(select(. != strenv(P))) | .bindings |= map(select((.members // []) | length > 0))' "$TMP/policy.yaml"
  "${ATE[@]}" update access-policy "${SCOPE[@]}" -f "$TMP/policy.yaml" >/dev/null
  echo "- $SCOPE_NAME: $ROLE -/-> $PRINCIPAL"
  exit 0
fi

has_member && { echo "= $SCOPE_NAME: $ROLE <- $PRINCIPAL"; exit 0; }
if [[ "$(yq '[.bindings[]? | select(.role == strenv(R))] | length' "$TMP/policy.yaml")" != "0" ]]; then
  yq -i '(.bindings[] | select(.role == strenv(R)) | .members) += [strenv(P)]' "$TMP/policy.yaml"
else
  yq -i '.bindings += [{"role": strenv(R), "members": [strenv(P)]}]' "$TMP/policy.yaml"
fi
"${ATE[@]}" update access-policy "${SCOPE[@]}" -f "$TMP/policy.yaml" >/dev/null
echo "+ $SCOPE_NAME: $ROLE <- $PRINCIPAL"
