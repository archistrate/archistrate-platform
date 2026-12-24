#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Reconcile product realm content (roles, groups, scope mappings, kind test
# users) from the environment's realm import into an EXISTING Keycloak realm.
#
# WHY: KeycloakRealmImport is bootstrap-only — the operator's import Job skips a
# realm that already exists. So when a product adds realm roles/groups to
# environments/<env>/keycloak/manifests/realm-import.yaml (Argo Workflows,
# agentgateway UI, kagent, OpenSearch, ...), a live realm never receives them
# and SSO fails with "no permission". This script applies the SAME file
# (single source of truth) with kcadm, so nothing is ever hand-maintained.
#
# WHAT (all idempotent, ADDITIVE ONLY — nothing is ever deleted):
#   spec.realm.roles.realm[]   create missing realm roles (+ description)
#   spec.realm.groups[]        create missing groups; grant their realmRoles
#   spec.realm.scopeMappings[] map realm roles into client scopes (e.g.
#                              microprofile-jwt — operator-created clients have
#                              fullScopeAllowed=false, so without this the
#                              `groups` claim never reaches the app)
#   spec.realm.users[]         kind (or --with-users) only: create missing
#                              users (password set ONLY on create) and join
#                              their groups. dev/prod users come from a
#                              federated corporate IdP, never from Git.
#   client service accounts    for every product-owned KeycloakOIDCClient in
#                              environments/<env>/*/manifests/**/keycloak-client*.yaml
#                              whose loginFlows contain SERVICE_ACCOUNT:
#                              grant the realm roles listed in the client's
#                              annotation
#                                platform.archistrate.dev/service-account-realm-roles
#                              (comma/space separated) to its service-account
#                              user — the CRD's spec.client.serviceAccountRoles
#                              is read-only in Keycloak 26.7's client admin API
#                              v2, so roles can't be set through the CR. (The
#                              operator does enable the service account; the
#                              script enables it too if it ever isn't.)
#                              A client the operator hasn't created yet is
#                              skipped — re-run once the product has synced.
#   spec.realm.clients[] URLs  redirectUris/webOrigins of import-defined clients
#                              (argocd) are REPLACED with the file's values when
#                              they differ: a realm restored from a CNPG backup
#                              otherwise keeps stale callback URLs (e.g. the
#                              pre-0.6b *.local ones) and SSO fails with
#                              "Invalid parameter: redirect_uri".
#   client device grant        for every product-owned KeycloakOIDCClient whose
#                              loginFlows contain DEVICE: set the client
#                              attribute oauth2.device.authorization.grant.enabled
#                              (the operator's admin API v2 ignores DEVICE).
# NOT managed here: client registration itself (the `argocd` client lives in
# the import; every product owns its KeycloakOIDCClient), realm settings,
# deletions/renames (remove stale roles/groups/grants by hand with kcadm).
#
# Usage:
#   scripts/bootstrap/sync-keycloak-realm.sh [env] [--dry-run] [--with-users] [--if-ready]
#     env           kind (default) | dev | prod  -> which realm-import.yaml
#     --dry-run     print what would change, change nothing
#     --with-users  also sync users outside kind (not recommended)
#     --if-ready    exit 0 quietly if Keycloak/realm is not up yet (used by
#                   scripts/argocd/deploy-applicationsets.sh — a fresh realm
#                   is already complete from the import)
#
# Env:
#   KUBECONFIG          honoured if set (e.g. ~/.kube/config-remote); otherwise
#                       ~/.kube/config_kind (kind) or ~/.kube/config
#   KC_NAMESPACE        Keycloak namespace            (default keycloak)
#   KC_POD              pod to exec kcadm in           (default: first Ready
#                       pod of the Keycloak StatefulSet)
#   KC_ADMIN_USER/KC_ADMIN_PASSWORD  master-realm admin (default: Secret
#                       keycloak-bootstrap-admin, the break-glass admin)
#   KCADM_EXEC          override the kcadm launcher (testing), e.g.
#                       "docker exec kc /opt/keycloak/bin/kcadm.sh"
#   READY_TIMEOUT       seconds to wait for Keycloak + realm (default 300)
#   CLIENTS_DIR         where to look for keycloak-client*.yaml (default
#                       infrastructure/environments/<env>; testing)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

ENVIRONMENT="kind"; DRY_RUN=0; WITH_USERS=0; IF_READY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --with-users) WITH_USERS=1 ;;
    --if-ready) IF_READY=1 ;;
    -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo/!p}' "$0"; exit 0 ;;
    -*) echo "Unknown option: $arg"; exit 2 ;;
    *) ENVIRONMENT="$arg" ;;
  esac
done
[[ "$ENVIRONMENT" == "kind" ]] && WITH_USERS=1

REALM_FILE="$REPO_ROOT/infrastructure/environments/$ENVIRONMENT/keycloak/manifests/realm-import.yaml"
NS="${KC_NAMESPACE:-keycloak}"
READY_TIMEOUT="${READY_TIMEOUT:-300}"
KC_CONFIG="/tmp/kcadm-realm-sync.config"

command -v yq >/dev/null 2>&1 || { echo "Error: yq is required."; exit 1; }
[[ -f "$REALM_FILE" ]] || { echo "Error: $REALM_FILE not found."; exit 1; }

REALM="$(yq -r '.spec.realm.realm' "$REALM_FILE")"
[[ -n "$REALM" && "$REALM" != "null" ]] || { echo "Error: no spec.realm.realm in $REALM_FILE"; exit 1; }

skip_or_die() {
  if [[ "$IF_READY" == "1" ]]; then echo "==> Realm sync skipped: $1"; exit 0; fi
  echo "Error: $1"; exit 1
}

# --- kcadm launcher -----------------------------------------------------------
if [[ -z "${KCADM_EXEC:-}" ]]; then
  command -v kubectl >/dev/null 2>&1 || { echo "Error: kubectl is required."; exit 1; }
  if [[ -z "${KUBECONFIG:-}" ]]; then
    case "$ENVIRONMENT" in
      kind) [[ -f "$HOME/.kube/config_kind" ]] && export KUBECONFIG="$HOME/.kube/config_kind" ;;
    esac
  fi
  kubectl cluster-info >/dev/null 2>&1 || skip_or_die "cluster unreachable (KUBECONFIG=${KUBECONFIG:-default})"

  POD="${KC_POD:-}"
  deadline=$((SECONDS + READY_TIMEOUT))
  while [[ -z "$POD" ]]; do
    POD="$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=keycloak \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
      | awk '$2=="True"{print $1; exit}')"
    [[ -n "$POD" ]] && break
    [[ "$IF_READY" == "1" ]] && skip_or_die "no Ready Keycloak pod in namespace $NS yet"
    (( SECONDS >= deadline )) && skip_or_die "no Ready Keycloak pod in namespace $NS after ${READY_TIMEOUT}s"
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
# Mutating call: printed in dry-run mode instead of executed.
mut() {
  if [[ "$DRY_RUN" == "1" ]]; then echo "    [dry-run] kcadm $*"; else kc "$@" >/dev/null; fi
}

echo "==> Keycloak realm sync: env=$ENVIRONMENT realm=$REALM via $TARGET$([[ $DRY_RUN == 1 ]] && echo ' (DRY RUN)')"
echo "    source: ${REALM_FILE#$REPO_ROOT/}"

kc config credentials --server http://localhost:8080 --realm master \
  --user "$KC_ADMIN_USER" --password "$KC_ADMIN_PASSWORD" >/dev/null \
  || skip_or_die "kcadm login failed (Keycloak not ready or wrong admin credentials)"

deadline=$((SECONDS + READY_TIMEOUT))
until kc get "realms/$REALM" --fields realm >/dev/null 2>&1; do
  [[ "$IF_READY" == "1" ]] && skip_or_die "realm '$REALM' does not exist yet (the realm import will create it complete)"
  (( SECONDS >= deadline )) && skip_or_die "realm '$REALM' not found after ${READY_TIMEOUT}s"
  echo "==> Waiting for realm '$REALM' (KeycloakRealmImport)..."; sleep 10
done

changes=0

# --- 1) realm roles -----------------------------------------------------------
echo "--> realm roles"
live_roles="$(kc get roles -r "$REALM" --fields name,description)"
n="$(yq -r '.spec.realm.roles.realm // [] | length' "$REALM_FILE")"
for i in $(seq 0 $((n - 1))); do
  role="$(yq -r ".spec.realm.roles.realm[$i].name" "$REALM_FILE")"
  desc="$(yq -r ".spec.realm.roles.realm[$i].description // \"\"" "$REALM_FILE")"
  live_desc="$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .description // ""' <<<"$live_roles")"
  if [[ -z "$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .name' <<<"$live_roles")" ]]; then
    echo "    + role $role"; mut create roles -r "$REALM" -s "name=$role" -s "description=$desc"; changes=$((changes + 1))
  elif [[ "$live_desc" != "$desc" ]]; then
    echo "    ~ role $role (description)"; mut update "roles/$role" -r "$REALM" -s "description=$desc"; changes=$((changes + 1))
  else
    echo "    = role $role"
  fi
done

# --- 2) groups + their realm roles -------------------------------------------
echo "--> groups"
# Group list is cached (each kcadm call costs a JVM start); refreshed after a create.
GROUPS_JSON="$(kc get groups -r "$REALM" --fields id,name)"
refresh_groups() { GROUPS_JSON="$(kc get groups -r "$REALM" --fields id,name)"; }
group_id() { G="$1" yq -p json -r '.[] | select(.name == strenv(G)) | .id' <<<"$GROUPS_JSON"; }
n="$(yq -r '.spec.realm.groups // [] | length' "$REALM_FILE")"
for i in $(seq 0 $((n - 1))); do
  group="$(yq -r ".spec.realm.groups[$i].name" "$REALM_FILE")"
  gid="$(group_id "$group")"
  if [[ -z "$gid" ]]; then
    echo "    + group $group"; mut create groups -r "$REALM" -s "name=$group"; changes=$((changes + 1))
    [[ "$DRY_RUN" == "1" ]] || { refresh_groups; gid="$(group_id "$group")"; }
  else
    echo "    = group $group"
  fi
  live_group_roles=""
  [[ -n "$gid" ]] && live_group_roles="$(kc get "groups/$gid/role-mappings/realm" -r "$REALM" --fields name)"
  while IFS= read -r role; do
    [[ -z "$role" ]] && continue
    if [[ -n "$live_group_roles" && -n "$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .name' <<<"$live_group_roles")" ]]; then
      echo "      = $group -> $role"
    else
      echo "      + $group -> $role"; mut add-roles -r "$REALM" --gname "$group" --rolename "$role"; changes=$((changes + 1))
    fi
  done < <(yq -r ".spec.realm.groups[$i].realmRoles // [] | .[]" "$REALM_FILE")
done

# --- 3) client-scope role mappings --------------------------------------------
echo "--> scope mappings"
scopes="$(kc get client-scopes -r "$REALM" --fields id,name)"
n="$(yq -r '.spec.realm.scopeMappings // [] | length' "$REALM_FILE")"
for i in $(seq 0 $((n - 1))); do
  scope="$(yq -r ".spec.realm.scopeMappings[$i].clientScope // \"\"" "$REALM_FILE")"
  if [[ -z "$scope" ]]; then
    echo "    ! scopeMappings[$i] has no clientScope (client scope mappings are not synced) — skipped"; continue
  fi
  sid="$(S="$scope" yq -p json -r '.[] | select(.name == strenv(S)) | .id' <<<"$scopes")"
  [[ -n "$sid" ]] || { echo "    ! client scope $scope not found in realm $REALM — skipped"; continue; }
  live_mapped="$(kc get "client-scopes/$sid/scope-mappings/realm" -r "$REALM" --fields name)"
  while IFS= read -r role; do
    [[ -z "$role" ]] && continue
    if [[ -n "$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .name' <<<"$live_mapped")" ]]; then
      echo "    = $scope <- $role"
    else
      echo "    + $scope <- $role"; changes=$((changes + 1))
      if [[ "$DRY_RUN" == "1" ]]; then
        echo "    [dry-run] kcadm create client-scopes/$sid/scope-mappings/realm -b [role $role]"
      else
        kc create "client-scopes/$sid/scope-mappings/realm" -r "$REALM" \
          -b "[$(kc get "roles/$role" -r "$REALM" --fields id,name)]" >/dev/null
      fi
    fi
  done < <(yq -r ".spec.realm.scopeMappings[$i].roles // [] | .[]" "$REALM_FILE")
done

# --- 3b) URLs of import-defined clients (Git is authoritative) ---------------
echo "--> import-defined client URLs"
n="$(yq -r '.spec.realm.clients // [] | length' "$REALM_FILE")"
for i in $(seq 0 $((n - 1))); do
  cid="$(yq -r ".spec.realm.clients[$i].clientId" "$REALM_FILE")"
  live="$(kc get clients -r "$REALM" -q "clientId=$cid" --fields id,redirectUris,webOrigins)"
  uuid="$(yq -p json -r '.[0].id // ""' <<<"$live")"
  [[ -n "$uuid" ]] || { echo "    ! client $cid not found in realm $REALM — skipped"; continue; }
  for field in redirectUris webOrigins; do
    want="$(yq -o json -I0 ".spec.realm.clients[$i].$field // [] | sort" "$REALM_FILE")"
    have="$(yq -p json -o json -I0 ".[0].$field // [] | sort" <<<"$live")"
    if [[ "$want" == "$have" ]]; then
      echo "    = $cid $field"
    else
      echo "    ~ $cid $field: $have -> $want"
      mut update "clients/$uuid" -r "$REALM" -s "$field=$want"; changes=$((changes + 1))
    fi
  done
done

# --- 4) users (kind / --with-users only) --------------------------------------
# `${NAME}` values of the realm import come from the Secret in spec.placeholders.
resolve_placeholder() {
  local name secret key value
  [[ "$1" =~ ^\$\{([A-Z0-9_]+)\}$ ]] || { printf '%s' "$1"; return 0; }
  name="${BASH_REMATCH[1]}"
  secret="$(N="$name" yq -r '.spec.placeholders[strenv(N)].secret.name' "$REALM_FILE")"
  key="$(N="$name" yq -r '.spec.placeholders[strenv(N)].secret.key' "$REALM_FILE")"
  value="$(kubectl -n "$NS" get secret "$secret" -o "go-template={{ index .data \"$key\" }}" | base64 -d)"
  [[ -n "$value" ]] || { echo "Error: placeholder $name: key $key of Secret $NS/$secret is empty." >&2; return 1; }
  printf '%s' "$value"
}
n="$(yq -r '.spec.realm.users // [] | length' "$REALM_FILE")"
if [[ "$WITH_USERS" == "1" && "$n" != "0" ]]; then
  echo "--> users"
  for i in $(seq 0 $((n - 1))); do
    user="$(yq -r ".spec.realm.users[$i].username" "$REALM_FILE")"
    uid="$(kc get users -r "$REALM" -q "username=$user" -q exact=true --fields id --format csv --noquotes 2>/dev/null | head -1)"
    if [[ -z "$uid" ]]; then
      echo "    + user $user"; changes=$((changes + 1))
      args=(-s "username=$user" -s "enabled=$(yq -r ".spec.realm.users[$i].enabled // true" "$REALM_FILE")")
      for f in email firstName lastName; do
        v="$(yq -r ".spec.realm.users[$i].$f // \"\"" "$REALM_FILE")"; [[ -n "$v" ]] && args+=(-s "$f=$v")
      done
      ev="$(yq -r ".spec.realm.users[$i].emailVerified // \"\"" "$REALM_FILE")"; [[ -n "$ev" ]] && args+=(-s "emailVerified=$ev")
      mut create users -r "$REALM" "${args[@]}"
      pw="$(yq -r ".spec.realm.users[$i].credentials[0].value // \"\"" "$REALM_FILE")"
      if [[ -n "$pw" && "$DRY_RUN" == "1" ]]; then
        echo "    [dry-run] set the password of $user"
      elif [[ -n "$pw" ]]; then
        kc set-password -r "$REALM" --username "$user" --new-password "$(resolve_placeholder "$pw")" >/dev/null
      fi
      [[ "$DRY_RUN" == "1" ]] || uid="$(kc get users -r "$REALM" -q "username=$user" -q exact=true --fields id --format csv --noquotes | head -1)"
    else
      echo "    = user $user (password untouched)"
    fi
    live_user_groups=""
    [[ -n "$uid" ]] && live_user_groups="$(kc get "users/$uid/groups" -r "$REALM" --fields name)"
    while IFS= read -r gpath; do
      [[ -z "$gpath" ]] && continue
      gname="${gpath#/}"
      if [[ -n "$live_user_groups" && -n "$(G="$gname" yq -p json -r '.[] | select(.name == strenv(G)) | .name' <<<"$live_user_groups")" ]]; then
        echo "      = $user in $gname"; continue
      fi
      echo "      + $user in $gname"; changes=$((changes + 1))
      gid="$(group_id "$gname")"
      if [[ "$DRY_RUN" == "1" || -z "$uid" || -z "$gid" ]]; then
        echo "    [dry-run] kcadm update users/<id>/groups/<gid> ($user -> $gname)"
      else
        kc update "users/$uid/groups/$gid" -r "$REALM" -s "realm=$REALM" -s "userId=$uid" -s "groupId=$gid" -n >/dev/null
      fi
    done < <(yq -r ".spec.realm.users[$i].groups // [] | .[]" "$REALM_FILE")
  done
elif [[ "$n" != "0" ]]; then
  echo "--> users: skipped (env=$ENVIRONMENT; pass --with-users to force)"
fi

# --- 5) client service accounts (product-owned KeycloakOIDCClients) -------------
SA_ROLES_ANNOTATION="platform.archistrate.dev/service-account-realm-roles"
CLIENTS_DIR="${CLIENTS_DIR:-$REPO_ROOT/infrastructure/environments/$ENVIRONMENT}"
echo "--> client service accounts"
live_roles="$(kc get roles -r "$REALM" --fields name)"
declared=0
while IFS= read -r file; do
  # One TSV line per KeycloakOIDCClient (this realm) that asks for SERVICE_ACCOUNT:
  # <clientId> \t <roles annotation>
  while IFS=$'\t' read -r client roles_csv; do
    [[ -z "$client" ]] && continue
    declared=$((declared + 1))
    rel="${file#$REPO_ROOT/}"
    cjson="$(kc get clients -r "$REALM" -q "clientId=$client" --fields id,clientId,serviceAccountsEnabled)"
    cid="$(C="$client" yq -p json -r '.[] | select(.clientId == strenv(C)) | .id' <<<"$cjson")"
    if [[ -z "$cid" ]]; then
      echo "    ! client $client ($rel) not in realm yet — skipped (re-run after the product syncs)"; continue
    fi
    sa_enabled="$(C="$client" yq -p json -r '.[] | select(.clientId == strenv(C)) | .serviceAccountsEnabled // false' <<<"$cjson")"
    if [[ "$sa_enabled" == "true" ]]; then
      echo "    = $client service account enabled"
    else
      echo "    + $client service account (enable)"; changes=$((changes + 1))
      mut update "clients/$cid" -r "$REALM" -s serviceAccountsEnabled=true
    fi
    read -r -a roles <<<"${roles_csv//,/ }"
    (( ${#roles[@]} == 0 )) && continue
    sa_uid=""; live_sa_roles="[]"
    # In a dry run a not-yet-enabled client has no service-account user to read.
    if [[ "$sa_enabled" == "true" || "$DRY_RUN" != "1" ]]; then
      sa_uid="$(kc get "clients/$cid/service-account-user" -r "$REALM" --fields id | yq -p json -r '.id // ""')"
      [[ -n "$sa_uid" ]] && live_sa_roles="$(kc get "users/$sa_uid/role-mappings/realm" -r "$REALM" --fields name)"
    fi
    for role in "${roles[@]}"; do
      if [[ -z "$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .name' <<<"$live_roles")" && "$DRY_RUN" != "1" ]]; then
        echo "      ! $client -> $role: realm role does not exist (add it to $(basename "$REALM_FILE")) — skipped"; continue
      fi
      if [[ -n "$(R="$role" yq -p json -r '.[] | select(.name == strenv(R)) | .name' <<<"$live_sa_roles")" ]]; then
        echo "      = service-account-$client -> $role"
      else
        echo "      + service-account-$client -> $role"; changes=$((changes + 1))
        if [[ "$DRY_RUN" == "1" || -z "$sa_uid" ]]; then
          echo "    [dry-run] kcadm add-roles --uusername service-account-$client --rolename $role"
        else
          kc add-roles -r "$REALM" --uid "$sa_uid" --rolename "$role" >/dev/null
        fi
      fi
    done
  done < <(R="$REALM" yq -r "select(.kind == \"KeycloakOIDCClient\" and .spec.realm == strenv(R) and ((.spec.client.loginFlows // []) | contains([\"SERVICE_ACCOUNT\"]))) | [.metadata.name, (.metadata.annotations[\"$SA_ROLES_ANNOTATION\"] // \"\")] | @tsv" "$file")
done < <(find "$CLIENTS_DIR" -path '*/manifests/*' -name 'keycloak-client*.yaml' -type f 2>/dev/null | sort)
(( declared == 0 )) && echo "    (no KeycloakOIDCClient requests SERVICE_ACCOUNT under ${CLIENTS_DIR#$REPO_ROOT/})"

# --- 6) device authorization grant (product-owned KeycloakOIDCClients) ----------
# Keycloak 26.7's client admin API v2 (used by the operator) does not turn
# loginFlows: [DEVICE] into the client attribute
# oauth2.device.authorization.grant.enabled, so the device endpoint answers
# "flow is disabled for the client". Enable it here; the operator keeps the
# attribute on later reconciles (verified). Example: spark-connect (spark tier).
echo "--> client device authorization grant"
declared=0
while IFS= read -r file; do
  while IFS= read -r client; do
    [[ -z "$client" ]] && continue
    declared=$((declared + 1))
    cjson="$(kc get clients -r "$REALM" -q "clientId=$client" --fields id,clientId)"
    cid="$(C="$client" yq -p json -r '.[] | select(.clientId == strenv(C)) | .id' <<<"$cjson")"
    if [[ -z "$cid" ]]; then
      echo "    ! client $client (${file#$REPO_ROOT/}) not in realm yet — skipped (re-run after the product syncs)"; continue
    fi
    # Full representation: kcadm `--fields attributes` projects an EMPTY map.
    enabled="$(kc get "clients/$cid" -r "$REALM" | yq -p json -r '.attributes["oauth2.device.authorization.grant.enabled"] // "false"')"
    if [[ "$enabled" == "true" ]]; then
      echo "    = $client device grant enabled"
    else
      echo "    + $client device grant (enable)"; changes=$((changes + 1))
      mut update "clients/$cid" -r "$REALM" -s 'attributes."oauth2.device.authorization.grant.enabled"=true'
    fi
  done < <(R="$REALM" yq -r "select(.kind == \"KeycloakOIDCClient\" and .spec.realm == strenv(R) and ((.spec.client.loginFlows // []) | contains([\"DEVICE\"]))) | .metadata.name" "$file")
done < <(find "$CLIENTS_DIR" -path '*/manifests/*' -name 'keycloak-client*.yaml' -type f 2>/dev/null | sort)
(( declared == 0 )) && echo "    (no KeycloakOIDCClient requests DEVICE under ${CLIENTS_DIR#$REPO_ROOT/})"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "==> Dry run complete: $changes change(s) would be applied."
else
  echo "==> Realm '$REALM' in sync ($changes change(s) applied). Users get new roles at their next login."
fi
