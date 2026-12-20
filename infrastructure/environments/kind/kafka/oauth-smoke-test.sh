#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# oauth-smoke-test.sh — end-to-end test of the Kafka OAUTHBEARER listener.
#
# Materialises the two runtime values client-oauth.properties needs — a PKCS12
# truststore trusting the Strimzi cluster CA (broker TLS) + the kgateway cert
# (token-endpoint TLS), and the kafka-app client secret — then produces and
# consumes against kafka-oauth.kind.archistrate.dev:9095 using the Strimzi Kafka image (it
# bundles the strimzi-kafka-oauth client callback handler on its classpath).
#
# Requires: kubectl (kind context), docker, openssl. Run from the host.
# Usage: ./oauth-smoke-test.sh
#        GATEWAY_IP=<kind host LAN IP> ./oauth-smoke-test.sh   # kind running on another machine
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config_kind}"
GATEWAY_IP="${GATEWAY_IP:-127.0.0.1}"
WORK="/tmp/kafka-oauth"
IMAGE="ghcr.io/archistrate/images/strimzi-kafka:1.1.0-kafka-4.3.0"
TOPIC="app-events"
GROUP="app-smoke-test"          # must match the kafka-app KafkaUser group ACL prefix `app-`
TRUST_PW="changeit"

command -v kubectl >/dev/null || { echo "kubectl required"; exit 1; }
command -v docker  >/dev/null || { echo "docker required";  exit 1; }
kubectl cluster-info >/dev/null 2>&1 || { echo "cluster unreachable (KUBECONFIG=$KUBECONFIG)"; exit 1; }

mkdir -p "$WORK"

echo "==> Extracting Strimzi cluster CA (broker TLS)..."
kubectl get secret kafka-cluster-ca-cert -n kafka -o jsonpath='{.data.ca\.crt}' | base64 -d > "$WORK/kafka-ca.crt"

echo "==> Fetching kgateway cert for iam.kind.archistrate.dev (token-endpoint TLS)..."
openssl s_client -connect "$GATEWAY_IP:443" -servername iam.kind.archistrate.dev </dev/null 2>/dev/null \
  | openssl x509 > "$WORK/gateway.crt"

echo "==> Building PKCS12 truststore ($WORK/truststore.p12) via the Kafka image's keytool..."
rm -f "$WORK/truststore.p12"
# keytool isn't required on the host — reuse the JRE inside the Kafka image.
# -u runs as the host user so the file is writable in the mounted dir.
kt() { docker run --rm -u "$(id -u):$(id -g)" -v "$WORK:/work" --entrypoint keytool "$IMAGE" "$@"; }
kt -importcert -noprompt -alias kafka-cluster-ca -file /work/kafka-ca.crt \
  -keystore /work/truststore.p12 -storetype PKCS12 -storepass "$TRUST_PW"
kt -importcert -noprompt -alias kgateway -file /work/gateway.crt \
  -keystore /work/truststore.p12 -storetype PKCS12 -storepass "$TRUST_PW"

echo "==> Reading kafka-app client secret..."
CLIENT_SECRET="$(kubectl get secret kafka-app-oidc-client -n keycloak -o jsonpath='{.data.client-secret}' | base64 -d)"
[[ -n "$CLIENT_SECRET" ]] || { echo "kafka-app-oidc-client secret empty/not found"; exit 1; }

echo "==> Rendering $WORK/client-oauth.properties..."
sed -e "s|REPLACE_WITH_kafka-app_CLIENT_SECRET|${CLIENT_SECRET}|" \
    -e "s|/tmp/kafka-oauth/truststore.p12|/work/truststore.p12|g" \
    "$SCRIPT_DIR/client-oauth.properties" > "$WORK/client-oauth.properties"

# --add-host maps the gateway hostnames to GATEWAY_IP inside the container (with
# --network host, 127.0.0.1 is the host's loopback where kgateway publishes the
# :9095 and :443 hostPorts).
HOSTS=(--add-host "iam.kind.archistrate.dev:$GATEWAY_IP"
       --add-host "kafka-oauth.kind.archistrate.dev:$GATEWAY_IP"
       --add-host "kafka-oauth-broker-0.kind.archistrate.dev:$GATEWAY_IP"
       --add-host "kafka-oauth-broker-1.kind.archistrate.dev:$GATEWAY_IP"
       --add-host "kafka-oauth-broker-2.kind.archistrate.dev:$GATEWAY_IP")

echo "==> Producing 3 messages to '$TOPIC'..."
printf 'oauth-msg-1\noauth-msg-2\noauth-msg-3\n' | \
  docker run --rm -i --network host "${HOSTS[@]}" -v "$WORK:/work" \
    --entrypoint /opt/kafka/bin/kafka-console-producer.sh "$IMAGE" \
    --bootstrap-server kafka-oauth.kind.archistrate.dev:9095 --topic "$TOPIC" \
    --producer.config /work/client-oauth.properties

echo "==> Consuming from '$TOPIC' (group '$GROUP')..."
docker run --rm -i --network host "${HOSTS[@]}" -v "$WORK:/work" \
  --entrypoint /opt/kafka/bin/kafka-console-consumer.sh "$IMAGE" \
  --bootstrap-server kafka-oauth.kind.archistrate.dev:9095 --topic "$TOPIC" --group "$GROUP" \
  --from-beginning --max-messages 3 --timeout-ms 20000 \
  --consumer.config /work/client-oauth.properties

echo "==> OAuth smoke test complete."
