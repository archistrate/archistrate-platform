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

# Every hostname the gateway serves. An existing cert missing ANY of them (e.g.
# a product added after it was generated) is regenerated.
TLS_DNS_NAMES=(
    distributed.local kagent.local iam.local '*.argo.local' cd.argo.local
    workflows.argo.local events.argo.local agentgateway.local opensearch.local
    polaris.local spark.local spark-connect.local grafana.local jaeger.local
    rustfs.local agentregistry.local
)
TLS_SAN="$(printf 'DNS:%s,' "${TLS_DNS_NAMES[@]}")"
TLS_SAN="${TLS_SAN%,}"

tls_cert_covers_all_names() {
    local sans name
    # -text, not `-ext subjectAltName`: macOS's /usr/bin/openssl (LibreSSL) lacks -ext.
    sans="$(openssl x509 -noout -text -in "$TLS_CERT" 2>/dev/null)" || return 1
    for name in "${TLS_DNS_NAMES[@]}"; do
        grep -qF "DNS:${name}" <<<"$sans" || return 1
    done
}

if [[ -f "$TLS_KEY" && -f "$TLS_CERT" ]] && ! tls_cert_covers_all_names; then
    echo "TLS certificate at $TLS_CERT is missing gateway hostnames; regenerating..."
    rm -f "$TLS_KEY" "$TLS_CERT"
fi

if [[ ! -f "$TLS_KEY" ]] || [[ ! -f "$TLS_CERT" ]]; then
    echo "Creating self-signed TLS certificate (3650 days)..."
    openssl req -x509 -newkey rsa:4096 \
        -keyout "$TLS_KEY" \
        -out "$TLS_CERT" \
        -days 3650 \
        -nodes \
        -sha256 \
        -subj "/CN=distributed.local" \
        -addext "subjectAltName=${TLS_SAN}"
    echo "TLS cert: $TLS_CERT"
    echo "TLS key:  $TLS_KEY"
else
    echo "TLS certificate already exists at $TLS_CERT"
fi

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

# --- Create TLS secret ---
echo "Creating TLS secret in $KGATEWAY_NAMESPACE..."
kubectl create secret tls distributed-tls \
    --cert="$TLS_CERT" \
    --key="$TLS_KEY" \
    --namespace "$KGATEWAY_NAMESPACE" \
    --dry-run=client -o yaml | kubectl apply -f -

# --- Create Gateway ---
echo "Creating Gateway distributed-gateway..."
kubectl apply -f "$SCRIPT_DIR/distributed-gateway.yaml"

# --- Wait for proxy deployment to be created by kgateway controller ---
echo "Waiting for proxy deployment to be provisioned..."
until kubectl get deployment distributed-gateway -n "$KGATEWAY_NAMESPACE" >/dev/null 2>&1; do
    echo "  waiting for distributed-gateway deployment..."
    sleep 3
done

# --- Patch: Recreate strategy to avoid rolling update deadlock with hostPort on a single-node cluster ---
echo "Patching distributed-gateway: setting Recreate rollout strategy..."
kubectl patch deployment distributed-gateway \
    -n "$KGATEWAY_NAMESPACE" \
    --type=merge \
    --patch-file "$SCRIPT_DIR/distributed-gateway-strategy.patch.yaml"

# --- Patch: nodeSelector + tolerations + hostPorts for Kind ---
# Schedules the proxy on the control-plane node (which owns the extraPortMappings 80/443)
# and binds host ports so traffic from the host reaches the proxy.
echo "Patching distributed-gateway for Kind (nodeSelector, tolerations, hostPorts)..."
# Alternative nodeSelector for pinning to a specific node by name:
#   "kubernetes.io/hostname": "distributed-cluster-control-plane"
kubectl patch deployment distributed-gateway \
    -n "$KGATEWAY_NAMESPACE" \
    --type=strategic \
    --patch-file "$SCRIPT_DIR/distributed-gateway-kind.patch.yaml"

# --- Rollout status ---
echo "Waiting for rollout to complete..."
kubectl rollout status deployment/distributed-gateway -n "$KGATEWAY_NAMESPACE" --timeout=180s

# --- Shared mock OAuth JWKS endpoint (kgateway DirectResponse, no pod) ---
# Reusable across products: any consumer (Kafka type: oauth, app JWT middleware)
# points its jwksEndpointUri at http://distributed-gateway.kgateway-system.svc/oauth/jwks.
# Applied here (with the gateway) so it is live BEFORE any product starts and
# fetches it — Strimzi fails fast if the JWKS endpoint is unreachable at boot.
echo "Applying shared mock-oauth JWKS endpoint (DirectResponse + HTTPRoute)..."
kubectl apply -k "$REPO_ROOT/infrastructure/environments/kind/mock-oauth/manifests"

# --- In-cluster DNS for iam.local (split-horizon fix for Argo CD OIDC) --------
# On the HOST, /etc/hosts maps iam.local -> 127.0.0.1 (kgateway). But IN-CLUSTER
# pods (argocd-server doing Keycloak OIDC discovery at
# https://iam.local/realms/platform) have no such mapping, so CoreDNS returns
# NXDOMAIN ("no such host"). Add a CoreDNS `rewrite` so iam.local resolves to the
# kgateway proxy Service, letting the OIDC handshake complete in-cluster. See
# platforms/keycloak/README.md "Known limitation — split-horizon DNS".
GATEWAY_FQDN="distributed-gateway.${KGATEWAY_NAMESPACE}.svc.cluster.local"
echo "Ensuring CoreDNS rewrite: iam.local -> ${GATEWAY_FQDN}..."
COREFILE="$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')"
if ! grep -q "rewrite name iam.local " <<<"$COREFILE"; then
    NEW_COREFILE="$(awk -v tgt="$GATEWAY_FQDN" '
        /^\.:53 \{/ { print; print "    rewrite name iam.local " tgt; next }
        { print }
    ' <<<"$COREFILE")"
    # SSA: the coredns ConfigMap is created by kubeadm/kind (no client-side
    # last-applied-configuration annotation), so a plain `kubectl apply` warns.
    kubectl -n kube-system create configmap coredns \
        --from-literal=Corefile="$NEW_COREFILE" \
        --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f -
    kubectl -n kube-system rollout restart deployment coredns
    echo "  CoreDNS rewrite added; CoreDNS restarting."
else
    echo "  CoreDNS rewrite already present; skipping."
fi


echo ""
echo "=== kgateway deployed successfully ==="
echo "Namespace:    $KGATEWAY_NAMESPACE"
echo "Version:      $KGATEWAY_VERSION"
echo "GatewayClass: kgateway  (controllerName: kgateway.dev/kgateway)"
echo "Gateway:      distributed-gateway"
echo "TLS Cert:     $TLS_CERT"
echo "TLS Key:      $TLS_KEY"
echo ""
echo "=== GatewayClass ==="
kubectl get gatewayclass kgateway
echo ""
echo "=== Gateway ==="
kubectl get gateway distributed-gateway -n "$KGATEWAY_NAMESPACE"
echo ""
echo "=== Pods ==="
kubectl get pods -n "$KGATEWAY_NAMESPACE"

