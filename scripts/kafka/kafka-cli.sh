#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Run one of Kafka's own CLI tools against the kind Kafka cluster, as a super user.
#
# The tool runs inside a broker pod with that broker's certificate, on the
# replication listener. Client applications can't do this: their principals have
# prefixed ACLs only (KafkaUser). For an administrator with kubectl access.
#
# Usage:
#   scripts/kafka/kafka-cli.sh <tool> [arguments]
#   scripts/kafka/kafka-cli.sh kafka-topics --list
#   scripts/kafka/kafka-cli.sh kafka-leader-election --election-type preferred --all-topic-partitions
#   scripts/kafka/kafka-cli.sh kafka-metadata-quorum describe --status
#
# --bootstrap-server and the credentials are added. A tool starts a JVM in the
# broker's container: expect 3-6 seconds.
#
#   KAFKA_NAMESPACE / KAFKA_CLUSTER   kafka / kafka
#   KAFKA_CLI_BROKER                  the pod to run in (default: the first Ready broker)
# ---------------------------------------------------------------------------
set -euo pipefail

NS="${KAFKA_NAMESPACE:-kafka}"
CLUSTER="${KAFKA_CLUSTER:-kafka}"

die() { echo "Error: $*" >&2; exit 1; }
case "${1:-}" in ''|-h|--help) sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
TOOL="${1%.sh}"; shift
[[ "$TOOL" =~ ^kafka-[a-z-]+$ ]] || die "$TOOL is not a Kafka tool (kafka-topics, kafka-leader-election, ...)"
command -v jq >/dev/null 2>&1 || die "jq is required"

pod="${KAFKA_CLI_BROKER:-}"
[[ -n "$pod" ]] || pod="$(kubectl -n "$NS" get pods -l "strimzi.io/cluster=$CLUSTER,strimzi.io/broker-role=true" -o json \
  | jq -r 'first(.items[] | select(.metadata.deletionTimestamp == null and any(.status.containerStatuses[]?; .name == "kafka" and .ready))
      | .metadata.name) // empty')"
[[ -n "$pod" ]] || die "no Ready broker in namespace $NS"

# shellcheck disable=SC2016 # runs in the pod
kubectl -n "$NS" exec "$pod" -c kafka -- bash -c '
set -euo pipefail
tool="$1" ns="$2" cluster="$3"; shift 3
config="$(mktemp /tmp/kafka-cli.XXXXXX)"; trap "rm -f $config" EXIT
cat >"$config" <<CONF
security.protocol=SSL
config.providers=strimzisecrets
config.providers.strimzisecrets.class=io.strimzi.kafka.KubernetesSecretConfigProvider
ssl.keystore.type=PEM
ssl.keystore.certificate.chain=\${strimzisecrets:$ns/$HOSTNAME:$HOSTNAME.crt}
ssl.keystore.key=\${strimzisecrets:$ns/$HOSTNAME:$HOSTNAME.key}
ssl.truststore.type=PEM
ssl.truststore.certificates=\${strimzisecrets:$ns/$cluster-trustbundle:cluster-ca.crt}
CONF
export KAFKA_HEAP_OPTS="-Xmx128m" KAFKA_JMX_OPTS=" " LOG_DIR=/tmp
"/opt/kafka/bin/$tool.sh" --bootstrap-server "$cluster-kafka-brokers.$ns.svc:9091" --command-config "$config" "$@"
' _ "$TOOL" "$NS" "$CLUSTER" "$@"
