#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Load documents into the RAG knowledge base (rag-platform) through Kafka.
#
#   files ──chunk──▶ JSON lines ──▶ Kafka topic rag-documents (OAUTHBEARER via
#   kafka-oauth.kind.archistrate.dev) ──▶ Data Prepper ──▶ OpenSearch rag-platform (the index's
#   ingest pipeline adds the `embedding`)
#
# Each file becomes one document: document_id = slug of its path, title = its
# first Markdown `# ` heading (else the file name), split into chunks of about
# CHUNK_SIZE characters on paragraph boundaries with CHUNK_OVERLAP characters of
# overlap. Data Prepper sets chunk_id = <document_id>-<chunk_index>, so loading
# the same file again overwrites its chunks (delete the document first if it
# shrank: scripts/opensearch/rag-delete.sh --document-id <id>).
#
# Usage:
#   scripts/opensearch/rag-load.sh [options] <file|dir>...
#     -s, --source NAME       `source` field for every chunk     (SOURCE, default local-docs)
#     -u, --uri-prefix URL    uri = URL + path relative to its argument (URI_PREFIX,
#                             default file://<absolute path>)
#     -c, --chunk-size N      characters per chunk               (CHUNK_SIZE, default 1500)
#     -o, --overlap N         characters of overlap              (CHUNK_OVERLAP, default 200)
#     -t, --tags a,b          optional `tags` array              (TAGS)
#     -e, --ext md,txt        file extensions taken from dirs    (EXTENSIONS, default md,txt)
#     -n, --dry-run           print the JSON lines, publish nothing
#     -v, --verify            wait until the chunks are searchable in INDEX
#
# Env (Kafka):
#   KAFKA_TOPIC=rag-documents
#   KAFKA_BOOTSTRAP=kafka-oauth.kind.archistrate.dev:9095   KAFKA_BROKER_HOSTS="kafka-oauth-broker-0.kind.archistrate.dev ..."
#   GATEWAY_IP=127.0.0.1        where kgateway publishes :443/:9095 (another host's IP for a remote kind)
#   KAFKA_CLIENT_ID=kafka-app   Keycloak client used as the Kafka principal (needs Write on the topic:
#                               KafkaUser ACLs, or scripts/local/identities.sh kafka_user)
#   KAFKA_CLIENT_SECRET         default: Secret keycloak/<client>-oidc-client, key client-secret
#   TOKEN_ENDPOINT=https://iam.kind.archistrate.dev/realms/platform/protocol/openid-connect/token
#   IAM_HOST=iam.kind.archistrate.dev          TLS name of the token endpoint (its cert is trusted for the token call)
#   KAFKA_NAMESPACE=kafka  KAFKA_CLUSTER=kafka   (broker CA: Secret <cluster>-cluster-ca-cert)
#   KAFKA_IMAGE=ghcr.io/archistrate/images/strimzi-kafka:1.1.0-kafka-4.3.0
# Env (verify):
#   INDEX=rag-platform  OS_NAMESPACE=opensearch  OS_POD=opensearch-nodes-0
#   OS_ADMIN_SECRET=opensearch-admin-credentials (break-glass admin; read-only use here)
#   VERIFY_TIMEOUT=180
#   KUBECONFIG honoured (e.g. ~/.kube/config-remote)
# Requires: docker, kubectl, openssl, python3, jq.
# ---------------------------------------------------------------------------
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^# Requires:/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

SOURCE="${SOURCE:-local-docs}"; URI_PREFIX="${URI_PREFIX:-}"; CHUNK_SIZE="${CHUNK_SIZE:-1500}"
CHUNK_OVERLAP="${CHUNK_OVERLAP:-200}"; TAGS="${TAGS:-}"; EXTENSIONS="${EXTENSIONS:-md,txt}"
DRY_RUN=0; VERIFY=0; PATHS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--source) SOURCE="$2"; shift 2 ;;
    -u|--uri-prefix) URI_PREFIX="$2"; shift 2 ;;
    -c|--chunk-size) CHUNK_SIZE="$2"; shift 2 ;;
    -o|--overlap) CHUNK_OVERLAP="$2"; shift 2 ;;
    -t|--tags) TAGS="$2"; shift 2 ;;
    -e|--ext) EXTENSIONS="$2"; shift 2 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -v|--verify) VERIFY=1; shift ;;
    -h|--help) usage 0 ;;
    -*) echo "Unknown option: $1"; usage ;;
    *) PATHS+=("$1"); shift ;;
  esac
done
(( ${#PATHS[@]} > 0 )) || usage
(( CHUNK_OVERLAP < CHUNK_SIZE )) || { echo "Error: --overlap must be smaller than --chunk-size"; exit 2; }

KAFKA_TOPIC="${KAFKA_TOPIC:-rag-documents}"
KAFKA_BOOTSTRAP="${KAFKA_BOOTSTRAP:-kafka-oauth.kind.archistrate.dev:9095}"
KAFKA_BROKER_HOSTS="${KAFKA_BROKER_HOSTS:-kafka-oauth-broker-0.kind.archistrate.dev kafka-oauth-broker-1.kind.archistrate.dev kafka-oauth-broker-2.kind.archistrate.dev}"
GATEWAY_IP="${GATEWAY_IP:-127.0.0.1}"
KAFKA_CLIENT_ID="${KAFKA_CLIENT_ID:-kafka-app}"
TOKEN_ENDPOINT="${TOKEN_ENDPOINT:-https://iam.kind.archistrate.dev/realms/platform/protocol/openid-connect/token}"
IAM_HOST="${IAM_HOST:-iam.kind.archistrate.dev}"
KAFKA_NAMESPACE="${KAFKA_NAMESPACE:-kafka}"; KAFKA_CLUSTER="${KAFKA_CLUSTER:-kafka}"
KAFKA_IMAGE="${KAFKA_IMAGE:-ghcr.io/archistrate/images/strimzi-kafka:1.1.0-kafka-4.3.0}"
INDEX="${INDEX:-rag-platform}"; OS_NAMESPACE="${OS_NAMESPACE:-opensearch}"; OS_POD="${OS_POD:-opensearch-nodes-0}"
OS_ADMIN_SECRET="${OS_ADMIN_SECRET:-opensearch-admin-credentials}"; VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-180}"
if [[ -z "${KUBECONFIG:-}" && -f "$HOME/.kube/config_kind" ]]; then export KUBECONFIG="$HOME/.kube/config_kind"; fi
log() { echo "==> $*" >&2; }

command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required."; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required."; exit 1; }
TMP="$(mktemp -d)"; chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# --- 1. chunk the files into JSON lines -----------------------------------------
python3 - "$SOURCE" "$URI_PREFIX" "$CHUNK_SIZE" "$CHUNK_OVERLAP" "$TAGS" "$EXTENSIONS" "${PATHS[@]}" > "$TMP/chunks.jsonl" <<'PY'
import json, os, re, sys
source, uri_prefix, size, overlap, tags, exts, *paths = sys.argv[1:]
size, overlap = int(size), int(overlap)
exts = {"." + e.strip().lstrip(".") for e in exts.split(",") if e.strip()}
tags = [t.strip() for t in tags.split(",") if t.strip()]

def files(arg):
    if os.path.isdir(arg):
        for root, _, names in os.walk(arg):
            for n in sorted(names):
                if os.path.splitext(n)[1] in exts:
                    p = os.path.join(root, n)
                    yield p, os.path.relpath(p, arg)
    elif os.path.isfile(arg):
        yield arg, os.path.basename(arg)
    else:
        sys.exit(f"Error: {arg} is not a file or directory")

def chunks(text):
    paras = [p.strip() for p in re.split(r"\n\s*\n", text) if p.strip()]
    out, cur = [], ""
    for p in paras:
        while len(p) > size:                      # hard-split oversized paragraphs
            if cur:
                out.append(cur); cur = ""
            out.append(p[:size]); p = p[size - overlap:]
        if cur and len(cur) + 2 + len(p) > size:
            out.append(cur)
            tail = cur[-overlap:] if overlap else ""
            cur = f"{tail}\n\n{p}" if tail and len(tail) + 2 + len(p) <= size else p
        else:
            cur = f"{cur}\n\n{p}" if cur else p
    if cur:
        out.append(cur)
    return out

for arg in paths:
    for path, rel in files(arg):
        text = open(path, encoding="utf-8", errors="replace").read()
        m = re.search(r"^#\s+(.+)$", text, re.M)
        title = m.group(1).strip() if m else os.path.basename(path)
        doc_id = re.sub(r"[^a-z0-9]+", "-", os.path.splitext(rel)[0].lower()).strip("-")
        uri = (uri_prefix.rstrip("/") + "/" + rel) if uri_prefix else "file://" + os.path.abspath(path)
        for i, c in enumerate(chunks(text)):
            doc = {"document_id": doc_id, "chunk_index": i, "title": title,
                   "content": c, "uri": uri, "source": source}
            if tags:
                doc["tags"] = tags
            print(json.dumps(doc, ensure_ascii=False))
PY
CHUNKS="$(wc -l < "$TMP/chunks.jsonl" | tr -d ' ')"
DOCS="$(jq -r '.document_id' "$TMP/chunks.jsonl" | sort -u | wc -l | tr -d ' ')"
(( CHUNKS > 0 )) || { echo "Error: no chunks (no matching files or empty files)"; exit 1; }
log "$DOCS document(s), $CHUNKS chunk(s); source=$SOURCE, chunk size $CHUNK_SIZE, overlap $CHUNK_OVERLAP"
if (( DRY_RUN )); then cat "$TMP/chunks.jsonl"; exit 0; fi

# --- 2. Kafka client config (truststore + OAuth client) -------------------------
for c in docker kubectl openssl; do command -v "$c" >/dev/null 2>&1 || { echo "Error: $c is required."; exit 1; }; done
if [[ -z "${KAFKA_CLIENT_SECRET:-}" ]]; then
  KAFKA_CLIENT_SECRET="$(kubectl -n keycloak get secret "$KAFKA_CLIENT_ID-oidc-client" -o jsonpath='{.data.client-secret}' | base64 -d)"
fi
[[ -n "$KAFKA_CLIENT_SECRET" ]] || { echo "Error: no secret for client $KAFKA_CLIENT_ID (set KAFKA_CLIENT_SECRET)"; exit 1; }

log "Building the truststore (Strimzi cluster CA + $IAM_HOST certificate via $GATEWAY_IP)"
kubectl -n "$KAFKA_NAMESPACE" get secret "$KAFKA_CLUSTER-cluster-ca-cert" -o jsonpath='{.data.ca\.crt}' | base64 -d > "$TMP/kafka-ca.crt"
openssl s_client -connect "$GATEWAY_IP:443" -servername "$IAM_HOST" </dev/null 2>/dev/null | openssl x509 > "$TMP/gateway.crt"
kt() { docker run --rm -u "$(id -u):$(id -g)" -v "$TMP:/work" --entrypoint keytool "$KAFKA_IMAGE" "$@" >/dev/null 2>&1; }
kt -importcert -noprompt -alias kafka-ca -file /work/kafka-ca.crt -keystore /work/truststore.p12 -storetype PKCS12 -storepass changeit
kt -importcert -noprompt -alias gateway -file /work/gateway.crt -keystore /work/truststore.p12 -storetype PKCS12 -storepass changeit
cat > "$TMP/client.properties" <<EOF
security.protocol=SASL_SSL
sasl.mechanism=OAUTHBEARER
ssl.truststore.location=/work/truststore.p12
ssl.truststore.password=changeit
ssl.truststore.type=PKCS12
ssl.endpoint.identification.algorithm=
sasl.login.callback.handler.class=io.strimzi.kafka.oauth.client.JaasClientOauthLoginCallbackHandler
sasl.jaas.config=org.apache.kafka.common.security.oauthbearer.OAuthBearerLoginModule required \\
  oauth.token.endpoint.uri="$TOKEN_ENDPOINT" \\
  oauth.client.id="$KAFKA_CLIENT_ID" \\
  oauth.client.secret="$KAFKA_CLIENT_SECRET" \\
  oauth.ssl.truststore.location="/work/truststore.p12" \\
  oauth.ssl.truststore.password="changeit" \\
  oauth.ssl.truststore.type="PKCS12" \\
  oauth.ssl.endpoint.identification.algorithm="" ;
enable.idempotence=false
acks=all
EOF

# --- 3. publish -------------------------------------------------------------------
HOSTS=(--add-host "$IAM_HOST:$GATEWAY_IP" --add-host "${KAFKA_BOOTSTRAP%%:*}:$GATEWAY_IP")
for h in $KAFKA_BROKER_HOSTS; do HOSTS+=(--add-host "$h:$GATEWAY_IP"); done
log "Publishing to $KAFKA_TOPIC as $KAFKA_CLIENT_ID via $KAFKA_BOOTSTRAP"
docker run --rm -i -u "$(id -u):$(id -g)" --network host "${HOSTS[@]}" -v "$TMP:/work" \
  --entrypoint /opt/kafka/bin/kafka-console-producer.sh "$KAFKA_IMAGE" \
  --bootstrap-server "$KAFKA_BOOTSTRAP" --topic "$KAFKA_TOPIC" --command-config /work/client.properties \
  < "$TMP/chunks.jsonl" 2> >(grep -v -i "warn" >&2)
log "Published $CHUNKS chunk(s)"

# --- 4. optional: wait until searchable --------------------------------------------
if (( VERIFY )); then
  U="$(kubectl -n "$OS_NAMESPACE" get secret "$OS_ADMIN_SECRET" -o jsonpath='{.data.username}' | base64 -d)"
  P="$(kubectl -n "$OS_NAMESPACE" get secret "$OS_ADMIN_SECRET" -o jsonpath='{.data.password}' | base64 -d)"
  QUERY="$(jq -cn --arg s "$SOURCE" --argjson ids "$(jq -s '[.[].document_id] | unique' "$TMP/chunks.jsonl")" \
    '{query:{bool:{filter:[{term:{source:$s}},{terms:{document_id:$ids}}]}}}')"
  log "Waiting until $CHUNKS chunk(s) are searchable in $INDEX (up to ${VERIFY_TIMEOUT}s)"
  deadline=$((SECONDS + VERIFY_TIMEOUT)); n=0
  while (( SECONDS < deadline )); do
    n="$(kubectl -n "$OS_NAMESPACE" exec -i "$OS_POD" -c opensearch -- curl -sk -u "$U:$P" -H 'Content-Type: application/json' \
      "https://localhost:9200/$INDEX/_count" -d "$QUERY" 2>/dev/null | jq -r '.count // 0')"
    (( n >= CHUNKS )) && break
    sleep 5
  done
  if (( n >= CHUNKS )); then log "Indexed: $n chunk(s) of source=$SOURCE in $INDEX"
  else echo "Error: only $n of $CHUNKS chunk(s) in $INDEX after ${VERIFY_TIMEOUT}s; check: kubectl -n $OS_NAMESPACE logs deploy/data-prepper"; exit 1; fi
fi
