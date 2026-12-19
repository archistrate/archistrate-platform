#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Step 0.7: Cloudflare Tunnel connector (cloudflared) in the kind cluster.
#
# The tunnel is remotely managed: its public hostnames are "Published application"
# routes on the tunnel's Routes tab in Cloudflare (e.g.
# github-webhooks.archistrate.dev -> http://distributed-gateway.kgateway-system.svc.cluster.local:80).
# Only hostnames routed there are public; *.kind.archistrate.dev stays LAN-only.
#
# The token is read from a mounted file (--token-file): passed as an environment
# variable, cloudflared prints it in its startup log.
#
# Usage:
#   CLOUDFLARE_TUNNEL_TOKEN=... kind/scripts/deploy-cloudflare-tunnel.sh   # create or rotate
#   kind/scripts/deploy-cloudflare-tunnel.sh                               # reuse the stored token
#   CLOUDFLARED_IMAGE   connector image [cloudflare/cloudflared:2026.12.2]
# ---------------------------------------------------------------------------
set -euo pipefail

NAMESPACE="cloudflare-tunnel"
SECRET="cloudflare-tunnel-token"
IMAGE="${CLOUDFLARED_IMAGE:-cloudflare/cloudflared:2026.12.2}"

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]]; then
    printf '%s' "$CLOUDFLARE_TUNNEL_TOKEN" | kubectl create secret generic "$SECRET" \
        --namespace "$NAMESPACE" --from-file=token=/dev/stdin \
        --dry-run=client -o yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
    echo "Stored Secret $NAMESPACE/$SECRET"
elif ! kubectl get secret "$SECRET" -n "$NAMESPACE" >/dev/null 2>&1; then
    echo "Error: CLOUDFLARE_TUNNEL_TOKEN is not set and Secret $NAMESPACE/$SECRET does not exist." >&2
    echo "Copy the token from Cloudflare (Networks > Tunnels > your tunnel > the install command's --token value)." >&2
    exit 1
fi

kubectl apply -n "$NAMESPACE" -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cloudflared
  labels:
    app: cloudflared
spec:
  replicas: 1
  selector:
    matchLabels:
      app: cloudflared
  template:
    metadata:
      labels:
        app: cloudflared
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: cloudflared
          image: ${IMAGE}
          args:
            - tunnel
            - --no-autoupdate
            - --metrics
            - 0.0.0.0:20241
            - run
            - --token-file
            - /etc/cloudflared/token
          ports:
            - name: metrics
              containerPort: 20241
          readinessProbe:
            httpGet:
              path: /ready
              port: metrics
            periodSeconds: 10
          livenessProbe:
            httpGet:
              path: /ready
              port: metrics
            initialDelaySeconds: 30
            periodSeconds: 30
            failureThreshold: 5
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: tunnel-token
              mountPath: /etc/cloudflared
              readOnly: true
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 128Mi
      volumes:
        - name: tunnel-token
          secret:
            secretName: ${SECRET}
            items:
              - key: token
                path: token
EOF

# A changed token Secret does not restart the pod by itself.
kubectl rollout restart deployment/cloudflared -n "$NAMESPACE" >/dev/null
kubectl rollout status deployment/cloudflared -n "$NAMESPACE" --timeout=180s
