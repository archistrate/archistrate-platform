#!/usr/bin/env bash

set -euo pipefail

# --- Kubeconfig ---
PREFERRED_KUBECONFIG="$HOME/.kube/config_kind"
FALLBACK_KUBECONFIG="$HOME/.kube/config"

if [[ -f "$PREFERRED_KUBECONFIG" ]] && kubectl --kubeconfig "$PREFERRED_KUBECONFIG" config current-context >/dev/null 2>&1; then
    export KUBECONFIG="$PREFERRED_KUBECONFIG"
elif [[ -f "$FALLBACK_KUBECONFIG" ]] && kubectl --kubeconfig "$FALLBACK_KUBECONFIG" config current-context >/dev/null 2>&1; then
    echo "Warning: $PREFERRED_KUBECONFIG has no current context. Falling back to $FALLBACK_KUBECONFIG."
    export KUBECONFIG="$FALLBACK_KUBECONFIG"
else
    echo "Error: no valid kubeconfig with a current context was found."
    echo "Checked: $PREFERRED_KUBECONFIG and $FALLBACK_KUBECONFIG"
    exit 1
fi

# --- Helm / version env vars ---
KGATEWAY_VERSION="${KGATEWAY_VERSION:-v2.5.2}"
KGATEWAY_NAMESPACE="kgateway-system"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.4.1}"

# --- TLS Certificate ---
# The cert/key live OUT of the tree, so a private key is never written inside a
# clone. Override the directory with TLS_DIR.
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TLS_DIR="${TLS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls}"
mkdir -p "$TLS_DIR"
chmod 700 "$TLS_DIR"
TLS_KEY="$TLS_DIR/tls.key"
TLS_CERT="$TLS_DIR/tls.crt"
CA_KEY="$TLS_DIR/ca.key"
CA_CERT="$TLS_DIR/ca.crt"

# Every hostname the gateway serves. An existing cert missing ANY of them (e.g.
# a product added after it was generated) is regenerated.
KIND_DOMAIN="kind.archistrate.dev"
TLS_DNS_NAMES=(
    "archistrate.$KIND_DOMAIN" "kagent.$KIND_DOMAIN" "iam.$KIND_DOMAIN" "*.argo.$KIND_DOMAIN"
    "cd.argo.$KIND_DOMAIN" "workflows.argo.$KIND_DOMAIN" "events.argo.$KIND_DOMAIN"
    "agentgateway.$KIND_DOMAIN" "opensearch.$KIND_DOMAIN" "polaris.$KIND_DOMAIN" "spark.$KIND_DOMAIN"
    "spark-connect.$KIND_DOMAIN" "grafana.$KIND_DOMAIN" "jaeger.$KIND_DOMAIN" "rustfs.$KIND_DOMAIN"
    "agentregistry.$KIND_DOMAIN" "clickhouse.$KIND_DOMAIN"
    "ex-05-edge.$KIND_DOMAIN"
)
TLS_SAN="$(printf 'DNS:%s,' "${TLS_DNS_NAMES[@]}")"
TLS_SAN="${TLS_SAN%,}"

# .dev is HSTS-preloaded, so browsers refuse to click through an untrusted cert.
# A local CA, kept across rebuilds, signs the fallback gateway cert; trust ca.crt once per
# machine (kind/scripts/use-cluster.sh trust-ca). The name constraint limits the
# CA to *.kind.archistrate.dev. The bootstrap replaces it with the Let's Encrypt
# certificate (scripts/bootstrap/deploy-cert-manager.sh), or restores a saved one below.
if [[ ! -f "$CA_KEY" || ! -f "$CA_CERT" ]]; then
    echo "Creating the local kind CA (3650 days, constrained to .$KIND_DOMAIN)..."
    rm -f "$TLS_KEY" "$TLS_CERT"
    openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 \
        -keyout "$CA_KEY" -out "$CA_CERT" \
        -subj "/O=Archistrate/CN=Archistrate kind dev CA ($(hostname -s))" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "nameConstraints=critical,permitted;DNS:$KIND_DOMAIN"
    chmod 600 "$CA_KEY"
fi

tls_cert_is_current() {
    local text name
    # -text, not `-ext subjectAltName`: macOS's /usr/bin/openssl (LibreSSL) lacks -ext.
    text="$(openssl x509 -noout -text -in "$TLS_CERT" 2>/dev/null)" || return 1
    for name in "${TLS_DNS_NAMES[@]}"; do
        grep -qF "DNS:${name}" <<<"$text" || return 1
    done
    openssl verify -CAfile "$CA_CERT" "$TLS_CERT" >/dev/null 2>&1 || return 1
    openssl x509 -noout -checkend $((30 * 86400)) -in "$TLS_CERT" >/dev/null
}

if [[ -f "$TLS_KEY" && -f "$TLS_CERT" ]] && ! tls_cert_is_current; then
    echo "TLS certificate at $TLS_CERT is missing hostnames, not from the local CA, or expiring; regenerating..."
    rm -f "$TLS_KEY" "$TLS_CERT"
fi

if [[ ! -f "$TLS_KEY" ]] || [[ ! -f "$TLS_CERT" ]]; then
    # 397 days: Apple platforms reject server certs valid for over 825 days, even from a private CA.
    echo "Creating the gateway TLS certificate (397 days, signed by the local kind CA)..."
    TLS_EXT="$(mktemp)"
    printf '%s\n' \
        "basicConstraints=critical,CA:FALSE" \
        "keyUsage=critical,digitalSignature,keyEncipherment" \
        "extendedKeyUsage=serverAuth" \
        "subjectAltName=${TLS_SAN}" > "$TLS_EXT"
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -keyout "$TLS_KEY" -subj "/CN=archistrate.$KIND_DOMAIN" |
        openssl x509 -req -sha256 -days 397 \
            -CA "$CA_CERT" -CAkey "$CA_KEY" -set_serial "0x$(openssl rand -hex 16)" \
            -extfile "$TLS_EXT" -out "$TLS_CERT"
    rm -f "$TLS_EXT"
    chmod 600 "$TLS_KEY"
    echo "TLS cert: $TLS_CERT"
    echo "TLS key:  $TLS_KEY"
else
    echo "TLS certificate already exists at $TLS_CERT"
fi
echo "Local kind CA: $CA_CERT (trust it once per machine: kind/scripts/use-cluster.sh trust-ca)"

# --- Clean up nginx ingress ---
if kubectl get namespace ingress-nginx >/dev/null 2>&1; then
    echo "Removing ingress-nginx namespace..."
    kubectl delete namespace ingress-nginx --ignore-not-found
fi

# --- Clean up existing kgateway-system objects ---
if kubectl get namespace "$KGATEWAY_NAMESPACE" >/dev/null 2>&1; then
    echo "Cleaning up existing resources in $KGATEWAY_NAMESPACE..."
    kubectl delete all --all --namespace "$KGATEWAY_NAMESPACE" --ignore-not-found
fi

kubectl cluster-info >/dev/null

# --- Remove Gateway API ValidatingAdmissionPolicy if present (blocks CRD version downgrades) ---
#kubectl delete validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io --ignore-not-found
#kubectl delete validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io --ignore-not-found

# --- Delete existing Gateway API CRDs to allow clean reinstall at a different version ---
#kubectl delete crd \
#    gateways.gateway.networking.k8s.io \
#    gatewayclasses.gateway.networking.k8s.io \
#    httproutes.gateway.networking.k8s.io \
#    referencegrants.gateway.networking.k8s.io \
#    grpcroutes.gateway.networking.k8s.io \
#    tlsroutes.gateway.networking.k8s.io \
#    tcproutes.gateway.networking.k8s.io \
#    udproutes.gateway.networking.k8s.io \
#    --ignore-not-found

# --- Install Kubernetes Gateway API CRDs ---
echo "Installing Kubernetes Gateway API CRDs (${GATEWAY_API_VERSION})..."
kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/experimental-install.yaml"

# --- Install kgateway CRDs ---
echo "Installing kgateway CRDs (${KGATEWAY_VERSION})..."
helm upgrade --install kgateway-crds \
    oci://cr.kgateway.dev/kgateway-dev/charts/kgateway-crds \
    --version "$KGATEWAY_VERSION" \
    --namespace "$KGATEWAY_NAMESPACE" \
    --create-namespace \
    --wait

# --- Install kgateway controller ---
echo "Installing kgateway controller (${KGATEWAY_VERSION})..."
helm upgrade --install kgateway \
    oci://cr.kgateway.dev/kgateway-dev/charts/kgateway \
    --version "$KGATEWAY_VERSION" \
    --namespace "$KGATEWAY_NAMESPACE" \
    --create-namespace \
    --wait

# --- Create GatewayClass ---
# Server-side apply: the GatewayClass may already exist (created by the kgateway
# Helm chart) without the client-side last-applied-configuration annotation, so a
# plain `kubectl apply` warns. SSA reconciles by field ownership instead.
echo "Creating GatewayClass..."
kubectl apply --server-side --force-conflicts -f "$SCRIPT_DIR/gatewayclass-kgateway.yaml"

# --- Create, restore or preserve the TLS secret ---
# cert-manager owns archistrate-tls once the public certificate is issued
# (scripts/bootstrap/deploy-cert-manager.sh): keep it. On a rebuild, restore the
# copy deploy-cloudflare-dns-tls.sh saved, so SSO verifies from the start and
# cert-manager adopts it instead of ordering a new one. The local-CA cert is the
# last resort until the public one is issued.
PUBLIC_SNAPSHOT="$TLS_DIR/public-tls-secret.json"
public_snapshot_is_current() {
    [[ -s "$PUBLIC_SNAPSHOT" ]] || return 1
    jq -r '.data["tls.crt"]' "$PUBLIC_SNAPSHOT" | base64 -d 2>/dev/null \
        | openssl x509 -noout -checkend $((7 * 86400)) >/dev/null 2>&1
}
if [[ "$(kubectl get secret archistrate-tls -n "$KGATEWAY_NAMESPACE" \
    -o jsonpath='{.metadata.annotations.cert-manager\.io/certificate-name}' 2>/dev/null)" == "archistrate-tls" ]]; then
    echo "Preserving cert-manager TLS secret in $KGATEWAY_NAMESPACE..."
elif command -v jq >/dev/null 2>&1 && public_snapshot_is_current; then
    echo "Restoring the saved Let's Encrypt certificate ($PUBLIC_SNAPSHOT)..."
    # Name and certificate-name are forced so a snapshot saved before the 0.8b2
    # rename (Secret distributed-tls) is still adopted by Certificate archistrate-tls.
    jq '.metadata.namespace = "'"$KGATEWAY_NAMESPACE"'" | .metadata.name = "archistrate-tls"
        | .metadata.annotations["cert-manager.io/certificate-name"] = "archistrate-tls"' "$PUBLIC_SNAPSHOT" \
        | kubectl apply --server-side --force-conflicts -f -
else
    echo "Creating the local-CA TLS secret in $KGATEWAY_NAMESPACE (with CLOUDFLARE_API_TOKEN, Let's Encrypt replaces it)..."
    kubectl create secret tls archistrate-tls \
        --cert="$TLS_CERT" \
        --key="$TLS_KEY" \
        --namespace "$KGATEWAY_NAMESPACE" \
        --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -
fi

# --- Seed the local CA for in-cluster OIDC clients ---------------------------
# Certificate only (never ca.key). The trust-manager Bundle kind-gateway-ca
# (environments/kind/cert-manager/manifests/pki) copies it to every namespace, so
# OIDC clients verify a local-CA gateway certificate too. The namespace is
# created here, before the cert-manager tier, which adopts it.
echo "Seeding the local kind CA certificate (Secret cert-manager/kind-gateway-ca)..."
kubectl create namespace cert-manager --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n cert-manager create secret generic kind-gateway-ca \
    --from-file=ca.crt="$CA_CERT" \
    --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null

# --- Create Gateway ---
echo "Creating Gateway archistrate-gateway..."
kubectl apply -f "$SCRIPT_DIR/archistrate-gateway.yaml"

# --- Wait for proxy deployment to be created by kgateway controller ---
echo "Waiting for proxy deployment to be provisioned..."
until kubectl get deployment archistrate-gateway -n "$KGATEWAY_NAMESPACE" >/dev/null 2>&1; do
    echo "  waiting for archistrate-gateway deployment..."
    sleep 3
done

# --- Patch: Recreate strategy to avoid rolling update deadlock with hostPort on a single-node cluster ---
echo "Patching archistrate-gateway: setting Recreate rollout strategy..."
kubectl patch deployment archistrate-gateway \
    -n "$KGATEWAY_NAMESPACE" \
    --type=merge \
    --patch-file "$SCRIPT_DIR/archistrate-gateway-strategy.patch.yaml"

# --- Patch: nodeSelector + tolerations + hostPorts for Kind ---
# Schedules the proxy on the control-plane node (which owns the extraPortMappings 80/443)
# and binds host ports so traffic from the host reaches the proxy.
echo "Patching archistrate-gateway for Kind (nodeSelector, tolerations, hostPorts)..."
# Alternative nodeSelector for pinning to a specific node by name:
#   "kubernetes.io/hostname": "archistrate-control-plane"
kubectl patch deployment archistrate-gateway \
    -n "$KGATEWAY_NAMESPACE" \
    --type=strategic \
    --patch-file "$SCRIPT_DIR/archistrate-gateway-kind.patch.yaml"

# --- Rollout status ---
echo "Waiting for rollout to complete..."
kubectl rollout status deployment/archistrate-gateway -n "$KGATEWAY_NAMESPACE" --timeout=180s

# --- Shared mock OAuth JWKS endpoint (kgateway DirectResponse, no pod) ---
# Reusable across products: any consumer (Kafka type: oauth, app JWT middleware)
# points its jwksEndpointUri at http://archistrate-gateway.kgateway-system.svc/oauth/jwks.
# Applied here (with the gateway) so it is live BEFORE any product starts and
# fetches it — Strimzi fails fast if the JWKS endpoint is unreachable at boot.
echo "Applying shared mock-oauth JWKS endpoint (DirectResponse + HTTPRoute)..."
kubectl apply -k "$REPO_ROOT/infrastructure/environments/kind/mock-oauth/manifests"

# --- In-cluster DNS for iam.$KIND_DOMAIN (split-horizon fix for OIDC) ---------
# On the HOST, /etc/hosts maps iam.$KIND_DOMAIN to kgateway. IN-CLUSTER pods
# (argocd-server doing Keycloak OIDC discovery at https://iam.$KIND_DOMAIN/realms/platform)
# would otherwise get NXDOMAIN, or, once Step 0.7 publishes the public A record,
# 127.0.0.1 (the pod itself). A CoreDNS `rewrite` sends the name to the kgateway
# proxy Service so the OIDC handshake completes in-cluster. See
# platforms/keycloak/README.md "Known limitation — split-horizon DNS".
GATEWAY_FQDN="archistrate-gateway.${KGATEWAY_NAMESPACE}.svc.cluster.local"
REWRITE="rewrite name iam.$KIND_DOMAIN $GATEWAY_FQDN"
echo "Ensuring CoreDNS rewrite: iam.$KIND_DOMAIN -> ${GATEWAY_FQDN}..."
COREFILE="$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"
# Drop any other iam.* rewrite (the pre-0.6b iam.local one) and insert ours once.
NEW_COREFILE="$(awk -v rw="$REWRITE" '
    $1 == "rewrite" && $2 == "name" && $3 ~ /^iam\./ { next }
    /^\.:53 \{/ { print; print "    " rw; next }
    { print }
' <<<"$COREFILE")"
if [[ "$NEW_COREFILE" != "$COREFILE" ]]; then
    # SSA: the coredns ConfigMap is created by kubeadm/kind (no client-side
    # last-applied-configuration annotation), so a plain `kubectl apply` warns.
    kubectl -n kube-system create configmap coredns \
        --from-literal=Corefile="$NEW_COREFILE" \
        --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -
    kubectl -n kube-system rollout restart deployment coredns
    echo "  CoreDNS rewrite updated; CoreDNS restarting."
else
    echo "  CoreDNS rewrite already present; skipping."
fi


echo ""
echo "=== kgateway deployed successfully ==="
echo "Namespace:    $KGATEWAY_NAMESPACE"
echo "Version:      $KGATEWAY_VERSION"
echo "GatewayClass: kgateway  (controllerName: kgateway.dev/kgateway)"
echo "Gateway:      archistrate-gateway"
echo "TLS Cert:     $TLS_CERT"
echo "TLS Key:      $TLS_KEY"
echo ""
echo "=== GatewayClass ==="
kubectl get gatewayclass kgateway
echo ""
echo "=== Gateway ==="
kubectl get gateway archistrate-gateway -n "$KGATEWAY_NAMESPACE"
echo ""
echo "=== Pods ==="
kubectl get pods -n "$KGATEWAY_NAMESPACE"

