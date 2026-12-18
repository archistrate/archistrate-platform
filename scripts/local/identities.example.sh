#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Personal / out-of-band identities for the Keycloak `platform` realm.
#
# TEMPLATE. Copy it and edit the DECLARATIONS block at the bottom:
#   cp scripts/local/identities.example.sh scripts/local/identities.sh
# Everything in scripts/local/ except *.example.sh is gitignored, so your copy
# (real usernames, emails, passwords, client secrets) is never committed.
# Re-run it after every cluster (re)bootstrap. See infrastructure/IDENTITIES.md.
#
# Idempotent and ADDITIVE (never deletes or revokes anything):
#   user <username> <email> <first> <last> <password> <group>...
#       Human (authorization code flow). Created if missing (password set on
#       create only, RESET_PASSWORDS=1 also resets existing users), profile
#       kept in sync, joined to the groups. Prints the Keycloak user id, which
#       is the token `sub` (Agent Substrate grants people by `user:<sub>`).
#   m2m_client <clientId> <secret> <realm-role>...
#       Machine (client credentials). Confidential client with ONLY the service
#       account flow and fullScopeAllowed=false (same as operator-created
#       clients, so roles reach tokens only through the microprofile-jwt scope
#       mappings). The secret is set explicitly so it survives a rebootstrap.
#       Its service account (`service-account-<clientId>`) gets the realm roles.
#       Refuses to touch a client this script did not create (product-owned
#       KeycloakOIDCClients are managed by the operator from Git).
#   polaris_principal <name> <principal-role>...
#       Polaris principal (name = token preferred_username; for an m2m client
#       `service-account-<clientId>`) + principal roles, using the Polaris root
#       credentials. Polaris additionally needs the matching polaris-* realm
#       role in the token (double gate).
#   kafka_user <clientId> <acl>...      acl = <topic|group>:<name>[*]:<Op>[,<Op>...]
#       ACL-only Strimzi KafkaUser for an m2m client (Kafka principal = token
#       `azp` = clientId), e.g. topic:app-events:Read,Describe group:my-app*:Read
#       (a trailing * means prefix). Applied with kubectl; it carries no Argo CD
#       tracking, so Argo CD neither shows nor prunes it. Refuses to touch a
#       KafkaUser it did not create. Topics themselves stay central (Git).
#   substrate_grant <username> <owner|viewer> [<atespace>]
#       Agent Substrate role for a user declared above. Substrate authorizes
#       by `user:<Keycloak sub>` (no groups) and its access policies are live
#       state, so re-run after every rebuild or user re-creation. Calls
#       scripts/substrate/grant-access.sh (needs kubectl-ate:
#       scripts/prereqs/install-kubectl-ate.sh).
#
# Realm roles and groups are NOT created here. They come from the env's
# realm-import.yaml (fresh realm) or scripts/bootstrap/sync-keycloak-realm.sh
# (existing realm). A missing role or group is an error.
#
# Usage:
#   scripts/local/identities.sh [env]          env: kind (default) | dev | prod
#
# Env:
#   KUBECONFIG          honoured if set; otherwise ~/.kube/config_kind for kind
#   KC_NAMESPACE        Keycloak namespace (default keycloak)
#   KC_POD              pod to exec kcadm in (default: first Ready Keycloak pod)
#   KC_ADMIN_USER/KC_ADMIN_PASSWORD  master-realm admin (default: Secret
#                       keycloak-bootstrap-admin)
#   KCADM_EXEC          override the kcadm launcher (testing), e.g.
#                       "docker exec kc /opt/keycloak/bin/kcadm.sh"
#   REALM               default platform
#   READY_TIMEOUT       seconds to wait for Keycloak + realm (default 300)
#   RESET_PASSWORDS=1   also reset the password of users that already exist
#   POLARIS_URL         default https://polaris.kind.archistrate.dev (kind)
#   POLARIS_NAMESPACE   default polaris (Secret polaris-root-credentials)
#   POLARIS_ROOT_CLIENT_ID/POLARIS_ROOT_CLIENT_SECRET  root credentials
#                       (default: read from that Secret)
#   KAFKA_NAMESPACE     default kafka;  KAFKA_CLUSTER  default kafka
# Requires: kubectl (unless KCADM_EXEC), jq; curl for polaris_principal.
# ---------------------------------------------------------------------------
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENVIRONMENT="${1:-kind}"
REALM="${REALM:-platform}"
NS="${KC_NAMESPACE:-keycloak}"
READY_TIMEOUT="${READY_TIMEOUT:-300}"
RESET_PASSWORDS="${RESET_PASSWORDS:-0}"
POLARIS_URL="${POLARIS_URL:-https://polaris.kind.archistrate.dev}"
POLARIS_NAMESPACE="${POLARIS_NAMESPACE:-polaris}"
KAFKA_NAMESPACE="${KAFKA_NAMESPACE:-kafka}"
KAFKA_CLUSTER="${KAFKA_CLUSTER:-kafka}"
KC_CONFIG="/tmp/kcadm-local-identities.config"
MANAGED_ATTR="platform.archistrate.dev/managed-by"
MANAGED_BY="local-identities"

die() { echo "Error: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || die "jq is required."

# --- kcadm launcher (same discovery as sync-keycloak-realm.sh) -----------------
if [[ -z "${KCADM_EXEC:-}" ]]; then
  command -v kubectl >/dev/null 2>&1 || die "kubectl is required."
  if [[ -z "${KUBECONFIG:-}" && "$ENVIRONMENT" == "kind" && -f "$HOME/.kube/config_kind" ]]; then
    export KUBECONFIG="$HOME/.kube/config_kind"
  fi
  POD="${KC_POD:-}"
  deadline=$((SECONDS + READY_TIMEOUT))
  while [[ -z "$POD" ]]; do
    POD="$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=keycloak \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
      | awk '$2=="True"{print $1; exit}')"
    [[ -n "$POD" ]] && break
    (( SECONDS >= deadline )) && die "no Ready Keycloak pod in namespace $NS (KUBECONFIG=${KUBECONFIG:-default})"
    echo "==> Waiting for a Ready Keycloak pod in $NS..."; sleep 10
  done
  KCADM=(kubectl -n "$NS" exec "$POD" -- /opt/keycloak/bin/kcadm.sh)
  if [[ -z "${KC_ADMIN_USER:-}" || -z "${KC_ADMIN_PASSWORD:-}" ]]; then
    KC_ADMIN_USER="$(kubectl -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.username}' | base64 -d)"
    KC_ADMIN_PASSWORD="$(kubectl -n "$NS" get secret keycloak-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d)"
  fi
  TARGET="pod $NS/$POD"
else
  read -r -a KCADM <<<"$KCADM_EXEC"
  TARGET="$KCADM_EXEC"
fi
: "${KC_ADMIN_USER:?KC_ADMIN_USER not resolved}"
: "${KC_ADMIN_PASSWORD:?KC_ADMIN_PASSWORD not resolved}"

# kcadm writes progress/noise to stderr; surface it only when a call fails.
kc() {
  local err rc=0
  err="$(mktemp)"
  "${KCADM[@]}" "$@" --config "$KC_CONFIG" 2>"$err" || rc=$?
  (( rc == 0 )) || cat "$err" >&2
  rm -f "$err"
  return "$rc"
}

echo "==> Local identities: env=$ENVIRONMENT realm=$REALM via $TARGET"
kc config credentials --server http://localhost:8080 --realm master \
  --user "$KC_ADMIN_USER" --password "$KC_ADMIN_PASSWORD" >/dev/null \
  || die "kcadm login failed (Keycloak not ready or wrong admin credentials)"
deadline=$((SECONDS + READY_TIMEOUT))
until kc get "realms/$REALM" --fields realm >/dev/null 2>&1; do
  (( SECONDS >= deadline )) && die "realm '$REALM' not found after ${READY_TIMEOUT}s"
  echo "==> Waiting for realm '$REALM' (KeycloakRealmImport)..."; sleep 10
done

GROUPS_JSON="$(kc get groups -r "$REALM" --fields id,name)"
ROLES_JSON="$(kc get roles -r "$REALM" --fields name)"
group_id() { jq -r --arg g "$1" '.[] | select(.name == $g) | .id' <<<"$GROUPS_JSON"; }
has_role() { [[ -n "$(jq -r --arg r "$1" '.[] | select(.name == $r) | .name' <<<"$ROLES_JSON")" ]]; }
user_id() { kc get users -r "$REALM" -q "username=$1" -q exact=true --fields id --format csv --noquotes | head -1; }
client_id() { kc get clients -r "$REALM" -q "clientId=$1" | jq -r --arg c "$1" '.[] | select(.clientId == $c) | .id'; }

# user <username> <email> <first> <last> <password> <group>...
user() {
  local username="$1" email="$2" first="$3" last="$4" password="$5"; shift 5
  local g gid uid live
  for g in "$@"; do
    [[ -n "$(group_id "$g")" ]] || die "user $username: group '$g' not in realm $REALM (add it to realm-import.yaml and run sync-keycloak-realm.sh)"
  done
  [[ -n "$password" ]] || die "user $username: empty password"
  uid="$(user_id "$username")"
  if [[ -z "$uid" ]]; then
    kc create users -r "$REALM" -s "username=$username" -s enabled=true \
      -s "email=$email" -s emailVerified=true -s "firstName=$first" -s "lastName=$last" >/dev/null
    uid="$(user_id "$username")"
    kc set-password -r "$REALM" --userid "$uid" --new-password "$password" >/dev/null
    echo "    + user $username (password set)"
  else
    kc update "users/$uid" -r "$REALM" -s enabled=true \
      -s "email=$email" -s emailVerified=true -s "firstName=$first" -s "lastName=$last" >/dev/null
    if [[ "$RESET_PASSWORDS" == "1" ]]; then
      kc set-password -r "$REALM" --userid "$uid" --new-password "$password" >/dev/null
      echo "    ~ user $username (password reset)"
    else
      echo "    = user $username (password untouched)"
    fi
  fi
  live="$(kc get "users/$uid/groups" -r "$REALM" --fields name)"
  for g in "$@"; do
    if [[ -n "$(jq -r --arg g "$g" '.[] | select(.name == $g) | .name' <<<"$live")" ]]; then
      echo "      = in $g"
    else
      gid="$(group_id "$g")"
      kc update "users/$uid/groups/$gid" -r "$REALM" -s "realm=$REALM" -s "userId=$uid" -s "groupId=$gid" -n >/dev/null
      echo "      + in $g"
    fi
  done
  echo "      sub (Keycloak id): $uid"
}

# m2m_client <clientId> <secret> <realm-role>...
m2m_client() {
  local client="$1" secret="$2"; shift 2
  local r cid owner sa_uid live
  for r in "$@"; do
    has_role "$r" || die "client $client: realm role '$r' not in realm $REALM (add it to realm-import.yaml and run sync-keycloak-realm.sh)"
  done
  [[ -n "$secret" ]] || die "client $client: empty secret"
  cid="$(client_id "$client")"
  if [[ -z "$cid" ]]; then
    kc create clients -r "$REALM" -s "clientId=$client" -s enabled=true -s protocol=openid-connect \
      -s publicClient=false -s clientAuthenticatorType=client-secret -s "secret=$secret" \
      -s serviceAccountsEnabled=true -s standardFlowEnabled=false -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false -s fullScopeAllowed=false \
      -s "attributes.\"$MANAGED_ATTR\"=$MANAGED_BY" >/dev/null
    cid="$(client_id "$client")"
    echo "    + client $client (client credentials)"
  else
    owner="$(kc get "clients/$cid" -r "$REALM" | jq -r --arg a "$MANAGED_ATTR" '.attributes[$a] // ""')"
    [[ "$owner" == "$MANAGED_BY" ]] || die "client $client exists but was not created by this script (product-owned?) — pick another clientId"
    if [[ "$(kc get "clients/$cid/client-secret" -r "$REALM" | jq -r '.value // ""')" == "$secret" ]]; then
      echo "    = client $client"
    else
      kc update "clients/$cid" -r "$REALM" -s "secret=$secret" >/dev/null
      echo "    ~ client $client (secret updated)"
    fi
  fi
  sa_uid="$(kc get "clients/$cid/service-account-user" -r "$REALM" --fields id | jq -r '.id')"
  live="$(kc get "users/$sa_uid/role-mappings/realm" -r "$REALM" --fields name)"
  for r in "$@"; do
    if [[ -n "$(jq -r --arg r "$r" '.[] | select(.name == $r) | .name' <<<"$live")" ]]; then
      echo "      = service-account-$client -> $r"
    else
      kc add-roles -r "$REALM" --uid "$sa_uid" --rolename "$r" >/dev/null
      echo "      + service-account-$client -> $r"
    fi
  done
}

# polaris_principal <name> <principal-role>...
POLARIS_TOKEN=""
polaris_curl() {
  local curl=(curl -fsS -H "Polaris-Realm: POLARIS")
  [[ "$POLARIS_URL" == https://*.kind.archistrate.dev* ]] && curl+=(-k)
  "${curl[@]}" "$@"
}
polaris() {  # polaris <METHOD> <management path> [json body]
  local args=(-X "$1" -H "Authorization: Bearer $POLARIS_TOKEN")
  [[ $# -ge 3 ]] && args+=(-H "Content-Type: application/json" -d "$3")
  polaris_curl "${args[@]}" "$POLARIS_URL/api/management/v1$2"
}
polaris_principal() {
  local name="$1"; shift
  local role have id secret
  command -v curl >/dev/null 2>&1 || die "curl is required for polaris_principal."
  if [[ -z "$POLARIS_TOKEN" ]]; then
    id="${POLARIS_ROOT_CLIENT_ID:-$(kubectl -n "$POLARIS_NAMESPACE" get secret polaris-root-credentials -o jsonpath='{.data.client-id}' | base64 -d)}"
    secret="${POLARIS_ROOT_CLIENT_SECRET:-$(kubectl -n "$POLARIS_NAMESPACE" get secret polaris-root-credentials -o jsonpath='{.data.client-secret}' | base64 -d)}"
    POLARIS_TOKEN="$(polaris_curl -d grant_type=client_credentials --data-urlencode "client_id=$id" \
      --data-urlencode "client_secret=$secret" -d scope=PRINCIPAL_ROLE:ALL \
      "$POLARIS_URL/api/catalog/v1/oauth/tokens" | jq -r '.access_token')"
  fi
  if polaris GET "/principals/$name" >/dev/null 2>&1; then
    echo "    = polaris principal $name"
  else
    polaris POST /principals "$(jq -cn --arg n "$name" '{principal: {name: $n, properties: {}}, credentialRotationRequired: false}')" >/dev/null
    echo "    + polaris principal $name"
  fi
  have="$(polaris GET "/principals/$name/principal-roles")"
  for role in "$@"; do
    if [[ -n "$(jq -r --arg r "$role" '.roles[]? | select(.name == $r) | .name' <<<"$have")" ]]; then
      echo "      = $name -> $role"
    else
      polaris PUT "/principals/$name/principal-roles" "$(jq -cn --arg r "$role" '{principalRole: {name: $r}}')" >/dev/null
      echo "      + $name -> $role"
    fi
  done
}

# substrate_grant <username> <role> [<atespace>]
substrate_grant() {
  local username="$1" role="$2" atespace="${3:-}" uid
  uid="$(user_id "$username")"
  [[ -n "$uid" ]] || die "substrate_grant: user $username not in realm $REALM (declare it with user first)"
  "$REPO_ROOT/scripts/substrate/grant-access.sh" "$uid" "$role" ${atespace:+-a "$atespace"} | sed 's/^/    /'
}

# kafka_user <clientId> <acl>...
kafka_user() {
  local client="$1"; shift
  local acl type rest name ops pattern owner acls="[]"
  [[ $# -gt 0 ]] || die "kafka_user $client: no ACLs"
  for acl in "$@"; do
    type="${acl%%:*}"; rest="${acl#*:}"; name="${rest%%:*}"; ops="${rest#*:}"
    [[ "$type" == topic || "$type" == group ]] || die "kafka_user $client: '$acl' must start with topic: or group:"
    [[ -n "$name" && -n "$ops" && "$ops" != "$rest" ]] || die "kafka_user $client: '$acl' is not <type>:<name>:<Op>[,<Op>...]"
    pattern=literal
    if [[ "$name" == *"*" ]]; then pattern=prefix; name="${name%\*}"; fi
    acls="$(jq -c --arg t "$type" --arg n "$name" --arg p "$pattern" --arg o "$ops" \
      '. + [{resource: {type: $t, name: $n, patternType: $p}, operations: ($o | split(","))}]' <<<"$acls")"
  done
  if owner="$(kubectl -n "$KAFKA_NAMESPACE" get kafkauser "$client" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)"; then
    [[ "$owner" == "$MANAGED_BY" ]] || die "KafkaUser $client exists but was not created by this script (Git-managed?) — pick another clientId"
  fi
  jq -n --arg n "$client" --arg ns "$KAFKA_NAMESPACE" --arg c "$KAFKA_CLUSTER" --arg m "$MANAGED_BY" --argjson acls "$acls" '{
    apiVersion: "kafka.strimzi.io/v1", kind: "KafkaUser",
    metadata: {name: $n, namespace: $ns, labels: {"strimzi.io/cluster": $c, "app.kubernetes.io/managed-by": $m}},
    spec: {authorization: {type: "simple", acls: $acls}}}' \
    | kubectl apply -f - | sed 's/^/    /'
  kubectl -n "$KAFKA_NAMESPACE" wait --for=condition=Ready "kafkauser/$client" --timeout=120s >/dev/null \
    || die "KafkaUser $client not Ready (kubectl -n $KAFKA_NAMESPACE describe kafkauser $client)"
}

# =============================================================================
# DECLARATIONS — edit in your untracked copy (scripts/local/identities.sh).
# Group → access map: infrastructure/IDENTITIES.md §3. Prefer reading secrets
# from your password manager or the environment over inlining them, e.g.
#   "$(pass show archistrate/kind/jdoe)"   or   "${JDOE_PASSWORD:?export JDOE_PASSWORD}"
# =============================================================================

# Yourself: SSO into every product.
# user jdoe jdoe@example.com Jane Doe "${JDOE_PASSWORD:?export JDOE_PASSWORD}" \
#   argocd-admins argo-workflows-admins agentgateway-ui-users kagent-users \
#   opensearch-admins lakehouse-admins

# A read-only colleague.
# user viewer viewer@example.com View Only "${VIEWER_PASSWORD:?export VIEWER_PASSWORD}" \
#   argocd-viewers argo-workflows-viewers agentgateway-ui-users kagent-users \
#   opensearch-users opensearch-rag-readers spark-users

# A machine identity (client credentials), e.g. a laptop RAG ingestion tool.
# m2m_client rag-ingest "${RAG_INGEST_SECRET:?export RAG_INGEST_SECRET}" \
#   opensearch-rag-writer

# Polaris principals (only if the identity uses the lakehouse catalog).
# polaris_principal jdoe lakehouse-admin
# polaris_principal service-account-rag-ingest lakehouse-reader

# Agent Substrate (kubectl ate) for yourself: owner or viewer, global.
# substrate_grant jdoe owner

# Kafka ACLs for an m2m client (external listener kafka-oauth.kind.archistrate.dev:443).
# kafka_user rag-ingest topic:rag-documents:Write,Describe group:rag-ingest*:Read,Describe

echo "==> Done. New group/role memberships apply at the user's next login."
