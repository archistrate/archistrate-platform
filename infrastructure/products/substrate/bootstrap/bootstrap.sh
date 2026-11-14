#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# substrate bootstrap — per-cluster key material + API authentication config
# that Agent Substrate's charts consume but do not create. GitOps equivalent of
# the "Create pod certificate CAs" / "Create identity secrets" steps of
# `kubectl ate install` (kagent-dev/substrate cmd/kubectl-ate/internal/install).
#
# Every Secret is CREATE-IF-ABSENT: an existing CA or signing key is never
# rotated here (that would invalidate every identity it issued). Rotation is an
# operator runbook (kubectl ate admin add-jwt-key / a new CA pool entry) — see
# platforms/substrate/README.md. The secrets are created by this Job, not
# rendered by Argo CD, so they are never pruned and never leave the cluster.
#
#   podcertificate-controller-system: service-dns-ca-pool, pod-identity-ca-pool,
#                                     postgres-ca-pool          (ED25519 CAs)
#   ate-system: actor-id-ca-pool, egress-mitm-ca-pool          (ECDSA P-256 CAs)
#               actor-id-jwt-pool                               (ES256 JWT keys)
#               actor-id-ca-certs                               (roots of actor-id-ca-pool)
#               ConfigMap ate-api-authentication                (JWT providers)
#   $TRUST_NAMESPACE: ConfigMap substrate-servicedns-ca            (PUBLIC roots of
#               service-dns-ca-pool; trust-manager Bundle substrate-ca-bundle
#               copies it to relying parties that verify substrate's TLS, e.g.
#               actor-JWT verifiers fetching JWKS from ate-idp-server)
#
# ate-api-authentication IS reconciled on every run: the in-cluster
# ServiceAccount issuer (discovered, so EKS's per-cluster OIDC issuer needs no
# configuration) plus the environment's extra providers (Keycloak) from
# $EXTRA_PROVIDERS_FILE. ate-api-server reads it only at startup, so a change
# restarts it.
#
# Env:
#   SUBSTRATE_NAMESPACE   default ate-system
#   PODCERT_NAMESPACE     default podcertificate-controller-system
#   CA_VALIDITY           default 8760h (upstream default, 1 year)
#   EXTRA_PROVIDERS_FILE  JSON array of extra jwtProviders (may be absent)
#   TRUST_NAMESPACE       trust-manager trust namespace (default cert-manager);
#                         empty skips publishing the service-DNS CA
#   OIDC_CA_FILE          optional CA bundle for extra providers; published in
#                         the ConfigMap as oidc-ca.crt (kind: the per-machine
#                         gateway certificate). A provider whose
#                         certificateAuthorityFile names it falls back to the
#                         system roots when the bundle is absent.
#   KUBECTL / KUBECTL_ATE binaries (tests substitute fakes)
# ---------------------------------------------------------------------------
set -euo pipefail

NS="${SUBSTRATE_NAMESPACE:-ate-system}"
PODCERT_NS="${PODCERT_NAMESPACE:-podcertificate-controller-system}"
CA_VALIDITY="${CA_VALIDITY:-8760h}"
EXTRA_PROVIDERS_FILE="${EXTRA_PROVIDERS_FILE:-/etc/substrate-bootstrap/providers.json}"
OIDC_CA_FILE="${OIDC_CA_FILE:-/etc/substrate-oidc-ca/ca.crt}"
TRUST_NAMESPACE="${TRUST_NAMESPACE-cert-manager}"
KUBECTL="${KUBECTL:-kubectl}"
KUBECTL_ATE="${KUBECTL_ATE:-kubectl-ate}"

AUTHN_CM="ate-api-authentication"
AUTHN_MOUNT="/etc/ateapi/authentication"
OIDC_CA_KEY="oidc-ca.crt"
API_AUDIENCE="api.${NS}.svc"
IN_CLUSTER_ISSUERS=("https://kubernetes.default.svc" "https://kubernetes.default.svc.cluster.local")
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log() { echo "[substrate-bootstrap] $*"; }

secret_exists() { "$KUBECTL" -n "$1" get secret "$2" >/dev/null 2>&1; }

# create_once <ns> <name> <cmd...>: run cmd unless the Secret exists. A failed
# create that raced another writer is fine as long as the Secret now exists.
create_once() {
  local ns="$1" name="$2"; shift 2
  if secret_exists "$ns" "$name"; then
    log "= $ns/$name exists (kept)"
    return 0
  fi
  if "$@"; then
    log "+ $ns/$name created"
  elif secret_exists "$ns" "$name"; then
    log "= $ns/$name created concurrently (kept)"
  else
    log "! failed to create $ns/$name"; return 1
  fi
}

make_ca_pool() {
  local ns="$1" name="$2" keytype="$3"
  create_once "$ns" "$name" "$KUBECTL_ATE" admin make-ca-pool \
    --secret-namespace "$ns" --name "$name" --key-type "$keytype" --ca-id 1 --validity "$CA_VALIDITY"
}

# PEM roots of every CA in a pool Secret (the `pool` key is substrate's JSON
# serialisation: {"CAs":[{"RootCertificateDER":<base64>}...]}).
pool_roots_pem() {
  "$KUBECTL" -n "$1" get secret "$2" -o jsonpath='{.data.pool}' | base64 -d \
    | jq -r '.CAs[].RootCertificateDER' | while read -r der; do
        echo "-----BEGIN CERTIFICATE-----"
        echo "$der" | fold -w 64
        echo "-----END CERTIFICATE-----"
      done
}

# --- 1) pod certificate controller CA pools ----------------------------------
for name in service-dns-ca-pool pod-identity-ca-pool postgres-ca-pool; do
  make_ca_pool "$PODCERT_NS" "$name" ED25519
done

# --- 2) identity secrets ------------------------------------------------------
create_once "$NS" actor-id-jwt-pool "$KUBECTL_ATE" admin make-jwt-pool \
  --secret-namespace "$NS" --name actor-id-jwt-pool --alg ES256
make_ca_pool "$NS" actor-id-ca-pool ECDSAP256
make_ca_pool "$NS" egress-mitm-ca-pool ECDSAP256

if secret_exists "$NS" actor-id-ca-certs; then
  log "= $NS/actor-id-ca-certs exists (kept)"
else
  pool_roots_pem "$NS" actor-id-ca-pool > "$WORK/actor-id-ca.crt"
  [[ -s "$WORK/actor-id-ca.crt" ]] || { log "! actor-id-ca-pool has no roots"; exit 1; }
  create_once "$NS" actor-id-ca-certs \
    "$KUBECTL" -n "$NS" create secret generic actor-id-ca-certs --from-file=ca.crt="$WORK/actor-id-ca.crt"
fi

# --- 3) ate-api-server authentication config ---------------------------------
issuer="$("$KUBECTL" get --raw /.well-known/openid-configuration 2>/dev/null | jq -r '.issuer // empty' || true)"
issuer="${issuer:-https://kubernetes.default.svc}"
log "ServiceAccount issuer: $issuer"

k8s_provider="$(jq -n --arg iss "$issuer" --arg aud "$API_AUDIENCE" '{name:"kubernetes", issuer:$iss, audiences:[$aud]}')"
for in_cluster in "${IN_CLUSTER_ISSUERS[@]}"; do
  if [[ "$issuer" == "$in_cluster" ]]; then
    # Not publicly discoverable: trust the cluster CA and authenticate discovery
    # with ate-api-server's own token (what kubectl ate install writes).
    k8s_provider="$(jq '. + {certificateAuthorityFile:"/var/run/secrets/kubernetes.io/serviceaccount/ca.crt",
                              discoveryTokenFile:"/var/run/secrets/kubernetes.io/serviceaccount/token"}' <<<"$k8s_provider")"
  fi
done

extra='[]'
if [[ -s "$EXTRA_PROVIDERS_FILE" ]]; then
  extra="$(jq -c 'if type == "array" then . else error("providers must be a JSON array") end' "$EXTRA_PROVIDERS_FILE")"
fi
ca_args=()
if [[ -s "$OIDC_CA_FILE" ]]; then
  cp "$OIDC_CA_FILE" "$WORK/$OIDC_CA_KEY"
  ca_args=(--from-file="$OIDC_CA_KEY=$WORK/$OIDC_CA_KEY")
  log "publishing extra-provider CA bundle as $OIDC_CA_KEY"
else
  # Without the bundle, a reference to it would stop ate-api-server at startup.
  extra="$(jq -c --arg f "$AUTHN_MOUNT/$OIDC_CA_KEY" 'map(if .certificateAuthorityFile == $f then del(.certificateAuthorityFile) else . end)' <<<"$extra")"
fi

jq -n --argjson k "$k8s_provider" --argjson x "$extra" '{jwtProviders: ([$k] + $x)}' > "$WORK/authentication.yaml"
log "jwtProviders: $(jq -c '[.jwtProviders[] | {name, issuer}]' "$WORK/authentication.yaml")"

"$KUBECTL" -n "$NS" create configmap "$AUTHN_CM" \
  --from-file=authentication.yaml="$WORK/authentication.yaml" "${ca_args[@]}" \
  --dry-run=client -o json \
  | jq '.metadata.labels = {"app.kubernetes.io/part-of":"substrate-platform","app.kubernetes.io/managed-by":"substrate-bootstrap"}' \
  > "$WORK/authn-cm.json"

old="$("$KUBECTL" -n "$NS" get configmap "$AUTHN_CM" -o json 2>/dev/null | jq -S '.data // {}' || echo 'null')"
new="$(jq -S '.data' "$WORK/authn-cm.json")"
if [[ "$old" == "$new" ]]; then
  log "= $NS/$AUTHN_CM unchanged"
else
  "$KUBECTL" apply --server-side --force-conflicts --field-manager=substrate-bootstrap -f "$WORK/authn-cm.json" >/dev/null
  log "~ $NS/$AUTHN_CM applied"
  if [[ "$old" != "null" ]] && "$KUBECTL" -n "$NS" get deployment ate-api-server >/dev/null 2>&1; then
    # ate-api-server reads the providers only at startup.
    "$KUBECTL" -n "$NS" rollout restart deployment/ate-api-server
    log "~ restarted $NS/ate-api-server to load the new providers"
  fi
fi

# --- 4) publish the service-DNS CA roots for relying parties ----------------
# Only the root CERTIFICATES (public) of service-dns-ca-pool; reconciled every
# run so a CA added to the pool (rotation) reaches relying parties on the next
# sync. ate-idp-server's TLS certificate is issued under this CA.
if [[ -n "$TRUST_NAMESPACE" ]]; then
  pool_roots_pem "$PODCERT_NS" service-dns-ca-pool > "$WORK/servicedns-ca.crt"
  [[ -s "$WORK/servicedns-ca.crt" ]] || { log "! service-dns-ca-pool has no roots"; exit 1; }
  "$KUBECTL" -n "$TRUST_NAMESPACE" create configmap substrate-servicedns-ca \
    --from-file=ca.crt="$WORK/servicedns-ca.crt" --dry-run=client -o json \
    | jq '.metadata.labels = {"app.kubernetes.io/part-of":"substrate-platform","app.kubernetes.io/managed-by":"substrate-bootstrap"}' \
    | "$KUBECTL" apply --server-side --force-conflicts --field-manager=substrate-bootstrap -f - >/dev/null
  log "~ $TRUST_NAMESPACE/substrate-servicedns-ca published ($(grep -c 'BEGIN CERTIFICATE' "$WORK/servicedns-ca.crt") root(s))"
fi

log "done"
