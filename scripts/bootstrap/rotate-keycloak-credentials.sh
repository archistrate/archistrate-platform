#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Rotate the keycloak tier's generated credentials on a RUNNING kind cluster.
#
# Keycloak reads its vault only when it creates something, so a new value in
# keycloak-local-vault alone would lock the scripts and the operator out. This
# script generates new values and changes Keycloak itself to match:
#   platform-admin, limited-user   realm `platform` (their sessions end)
#   client `argocd`                and Secret argocd/argocd-oidc-client
#   client `keycloak-operator`     realm `master`
#   admin                          realm `master`, last
#   keycloak-db owner + superuser  CNPG follows the Secrets; the Keycloak pods
#                                  restart one by one
#
# Safe to re-run after a failure: the vault keeps the previous admin password
# (key `previous-admin-password`) until the new one works.
#
# Take a database backup afterwards (cnpg-backups.sh backup): older backups hold
# the old credentials.
#
# Usage:
#   KUBECONFIG=... scripts/bootstrap/rotate-keycloak-credentials.sh
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS="keycloak"
VAULT="keycloak-local-vault"
REALM="platform"
KC_CONFIG="/tmp/kcadm-rotate.config"

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required."; exit 1; }
# shellcheck source=scripts/bootstrap/seed-namespace.sh
source "$SCRIPT_DIR/seed-namespace.sh"
use_seed_cluster

secret_value() { kubectl -n "$NS" get secret "$1" -o json | jq -r --arg k "$2" '.data[$k] // "" | @base64d'; }

if kubectl -n "$NS" get secret "$VAULT" -o json \
    | jq -e '.metadata.annotations["argocd.argoproj.io/tracking-id"] // empty' >/dev/null; then
  echo "Error: Argo CD still manages $NS/$VAULT and would revert the new values."; exit 1
fi

POD="$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=keycloak -o json \
  | jq -r '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))][0].metadata.name // ""')"
[[ -n "$POD" ]] || { echo "Error: no Ready Keycloak pod in $NS."; exit 1; }
kc() { kubectl -n "$NS" exec -i "$POD" -- /opt/keycloak/bin/kcadm.sh "$@" --config "$KC_CONFIG"; }
# The password goes through stdin (kcadm reads KC_CLI_PASSWORD), not the process list.
login() {
  printf '%s' "$1" | kubectl -n "$NS" exec -i "$POD" -- sh -c \
    'KC_CLI_PASSWORD="$(cat)" /opt/keycloak/bin/kcadm.sh config credentials --server http://localhost:8080 --realm master --user admin --config "$0"' \
    "$KC_CONFIG" >/dev/null 2>&1
}
trap 'kubectl -n "$NS" exec "$POD" -- rm -f "$KC_CONFIG" >/dev/null 2>&1 || true' EXIT

# A failed earlier run left previous-admin-password behind: finish that one.
if [[ -z "$(secret_value "$VAULT" previous-admin-password)" ]]; then
  login "$(secret_value "$VAULT" admin-password)" \
    || { echo "Error: the vault's admin password does not sign in; nothing changed."; exit 1; }
  echo "==> Generating new values..."
  kubectl -n "$NS" get secret "$VAULT" -o json | jq '
      {data: (.data | {"previous-admin-password": .["admin-password"]}
        + ({"admin-password": null, "operator-client-secret": null, "platform-admin-password": null,
            "limited-user-password": null, "argocd-oidc-client-secret": null,
            "db-password": null, "db-superuser-password": null}))}' \
    | kubectl -n "$NS" patch secret "$VAULT" --type merge --patch-file /dev/stdin >/dev/null
else
  echo "==> Finishing an interrupted rotation..."
fi
bash "$SCRIPT_DIR/deploy-keycloak.sh" kind >/dev/null

login "$(secret_value "$VAULT" previous-admin-password)" || login "$(secret_value "$VAULT" admin-password)" \
  || { echo "Error: neither the previous nor the new admin password signs in."; exit 1; }

set_password() {  # <realm> <user> <vault key>
  local uid
  uid="$(kc get users -r "$1" -q "username=$2" -q exact=true --fields id | jq -r '.[0].id // ""')"
  [[ -n "$uid" ]] || { echo "    ! $2 not found in realm $1; skipped"; return 0; }
  jq -n --arg v "$(secret_value "$VAULT" "$3")" '{type: "password", temporary: false, value: $v}' \
    | kc update "users/$uid/reset-password" -r "$1" -n -f - >/dev/null
  echo "    $1/$2"
  [[ "$1" == master ]] || kc create "users/$uid/logout" -r "$1" >/dev/null 2>&1 || true
}
set_client_secret() {  # <realm> <client id> <vault key>
  local id
  id="$(kc get clients -r "$1" -q "clientId=$2" --fields id | jq -r '.[0].id // ""')"
  [[ -n "$id" ]] || { echo "Error: client $2 not found in realm $1."; exit 1; }
  jq -n --arg v "$(secret_value "$VAULT" "$3")" '{secret: $v}' | kc update "clients/$id" -r "$1" -m -f - >/dev/null
  echo "    $1/client $2"
}

echo "==> Changing Keycloak..."
set_password "$REALM" platform-admin platform-admin-password
set_password "$REALM" limited-user limited-user-password
set_client_secret "$REALM" argocd argocd-oidc-client-secret
set_client_secret master "$(secret_value "$VAULT" operator-client-id)" operator-client-secret
set_password master admin admin-password
login "$(secret_value "$VAULT" admin-password)" || { echo "Error: the new admin password does not sign in; re-run."; exit 1; }

echo "==> Refreshing the ExternalSecrets..."
for es in keycloak-bootstrap-admin keycloak-admin keycloak-realm-seed keycloak-db-app keycloak-db-superuser; do
  kubectl -n "$NS" annotate externalsecret "$es" force-sync="$(date +%s)" --overwrite >/dev/null
done
deadline=$((SECONDS + 120))
until [[ "$(secret_value keycloak-bootstrap-admin password)" == "$(secret_value "$VAULT" admin-password)" \
      && "$(secret_value keycloak-admin client-secret)" == "$(secret_value "$VAULT" operator-client-secret)" \
      && "$(secret_value keycloak-db-app password)" == "$(secret_value "$VAULT" db-password)" ]]; do
  (( SECONDS < deadline )) || { echo "Error: the ExternalSecrets did not refresh; re-run."; exit 1; }
  sleep 3
done

echo "==> Waiting for Postgres to take the new password..."
db_login() {
  local primary
  primary="$(kubectl -n "$NS" get cluster.postgresql.cnpg.io keycloak-db -o jsonpath='{.status.currentPrimary}')"
  secret_value keycloak-db-app password | kubectl -n "$NS" exec -i "$primary" -c postgres -- sh -c \
    'PGPASSWORD="$(cat)" psql -h 127.0.0.1 -U keycloak -d keycloak -tAc "select 1"' >/dev/null 2>&1
}
deadline=$((SECONDS + 180))
until db_login; do
  (( SECONDS < deadline )) || { echo "Error: Postgres still rejects the new password. Keycloak pods can't restart until it does; re-run."; exit 1; }
  sleep 3
done
kubectl -n "$NS" patch secret "$VAULT" --type merge -p '{"data":{"previous-admin-password":null}}' >/dev/null
bash "$SCRIPT_DIR/local-vaults.sh" snapshot kind

echo "Done. Next: check that the Keycloak pods restarted and are Ready, then"
echo "  scripts/bootstrap/cnpg-backups.sh backup"
