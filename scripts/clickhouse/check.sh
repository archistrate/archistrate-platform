#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Check the shared ClickHouse cluster: ports, TLS, NetworkPolicies, users,
# limits and replication. Run it after every upgrade of the operator, Keeper or
# the servers: the platform overrides what the alpha operator generates (ADR 0009
# "Consequences"), and an upgrade can silently undo an override.
#
# It creates three small probe pods (two in `clickhouse`, one in `default`) and
# one table in the database platform_smoke, and removes them when it ends.
# --failover also deletes one server pod and then the Keeper leader while
# inserts run.
# --kafka runs the smoke pipeline: topic clickhouse.smoke -> Kafka engine ->
# materialized view -> replicated table, and tries to redirect the credentials.
# It needs the kafka tier.
# --grant gives a scratch application (namespace ch-check-app, database
# ch_check_app) the grant of ADR 0010, made from 20-platform-smoke.sql, and checks
# what it can and can't do. It needs External Secrets.
# --backup makes a backup of platform_smoke, restores it into a scratch database
# (restore.sh drill), and checks who can't reach the backups. It needs the bucket.
# --grafana queries through Grafana's organization `ClickHouse`. It needs the
# monitoring tier. The sign-in with Keycloak isn't covered (README §7).
# --lake reads an Iceberg table through Polaris and Parquet files with s3(), and
# tries to write and to read more than is granted. It needs the polaris and rustfs
# tiers and the tables of the Spark workflow spark-platform-smoke.
# --routes signs in through kgateway, as DBeaver (HTTPS) and clickhouse-client
# (native TLS) do. The names of the routes are pinned to the gateway's Service, so
# DNS and /etc/hosts aren't covered.
#
# Usage:
#   scripts/clickhouse/check.sh [--failover] [--kafka] [--grant] [--backup] [--grafana] [--lake] [--routes]
# Env:
#   KUBECONFIG  honoured (default: kubectl's own)
#   FAILOVER_INSERTS  rows inserted during each failover (default 100)
# Requires: kubectl, jq, openssl; curl for --grafana. Exit code 1 if any check fails.
# ---------------------------------------------------------------------------
set -uo pipefail

FAILOVER=0 KAFKA=0 GRANT=0 BACKUP=0 GRAFANA=0 LAKE=0 ROUTES=0
for arg in "$@"; do
  case "$arg" in
    --failover) FAILOVER=1 ;;
    --kafka) KAFKA=1 ;;
    --grant) GRANT=1 ;;
    --backup) BACKUP=1 ;;
    --grafana) GRAFANA=1 ;;
    --lake) LAKE=1 ;;
    --routes) ROUTES=1 ;;
    *) sed -n '/^# Usage:/,/^# Requires:/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
for cmd in kubectl jq openssl; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required."; exit 2; }
done

NS=clickhouse
SVC=clickhouse.clickhouse.svc.cluster.local
S0=clickhouse-clickhouse-0-0-0
S1=clickhouse-clickhouse-0-1-0
HEADLESS=clickhouse-clickhouse-headless.clickhouse.svc.cluster.local
RUN="$(date +%s)"
TABLE="platform_smoke.check_$RUN"
KTABLE="platform_smoke.check_kafka_$RUN" # with _queue, _mv and _events
APP=ch_check_app
APP_NS=ch-check-app
ACCESS_SQL="$(dirname "${BASH_SOURCE[0]}")/../../infrastructure/environments/kind/clickhouse/manifests/access/files/20-platform-smoke.sql"
TMP="$(mktemp -d)"
FAILED=0
PF_PID=""

ok()   { echo "  ok    $*"; }
# The names of the collections (Kafka smoke test, lake) are secrets.
COLLECTION="" LAKE_COLLECTION=""
fail() {
  local text="$*"
  [[ -n "$COLLECTION" ]] && text="${text//$COLLECTION/kafka_platform_smoke_***}"
  [[ -n "$LAKE_COLLECTION" ]] && text="${text//$LAKE_COLLECTION/lake_***}"
  echo "  FAIL  $text"; FAILED=$((FAILED + 1))
}
expect() { # <what> <expected> <actual>
  if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (expected '$2', got '${3:0:300}')"; fi
}
expect_error() { # <what> <pattern> <output>
  if grep -qE "$2" <<<"$3"; then ok "$1"; else fail "$1 (expected /$2/, got '${3:0:300}')"; fi
}

# kubectl's websocket exec can lose the output ("Unknown stream id"), so use SPDY,
# and let no check pass on empty output alone.
export KUBECTL_REMOTE_COMMAND_WEBSOCKETS=false
k() { kubectl -n "$NS" "$@"; }
# SQL inside a server pod, as `default` (its client config has the password).
local_sql() { k exec "$1" -c clickhouse-server -- clickhouse-client -q "$2" 2>&1; }
# SQL from the allowed client pod over native TLS: <user> <password variable in the pod> <host> <sql>
client_sql() {
  k exec ch-check-client -- sh -c 'clickhouse-client --config-file /tmp/client.yaml --secure --port 9440 \
    --host "$1" --user "$2" --password "$(printenv "$3")" -q "$4"' _ "$3" "$1" "$2" "$4" 2>&1
}
smoke_sql() { client_sql platform_smoke SMOKE_PASSWORD "$SVC" "$1"; }

admin_sql() { client_sql platform_admin ADMIN_PASSWORD "$SVC" "$1"; }
remove_grant() {
  admin_sql "DROP DATABASE IF EXISTS $APP ON CLUSTER default SYNC" >/dev/null
  admin_sql "DROP USER IF EXISTS $APP" >/dev/null
  admin_sql "DROP ROLE IF EXISTS ${APP}_owner" >/dev/null
  k delete networkpolicy/ch-check-app role/ch-check-app rolebinding/ch-check-app secret/clickhouse-user-ch-check-app \
    --ignore-not-found >/dev/null 2>&1
  kubectl delete namespace "$APP_NS" --ignore-not-found --wait=false >/dev/null 2>&1
}

cleanup() {
  [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null
  if k get pod ch-check-client >/dev/null 2>&1; then
    smoke_sql "DROP TABLE IF EXISTS $TABLE SYNC" >/dev/null
    if ((KAFKA)); then
      for t in _mv _queue _events; do smoke_sql "DROP TABLE IF EXISTS $KTABLE$t SYNC" >/dev/null; done
    fi
    ((GRANT)) && remove_grant
  fi
  k delete pod ch-check-client ch-check-stranger --ignore-not-found --now --wait=false >/dev/null 2>&1
  kubectl -n default delete pod ch-check-spoof --ignore-not-found --now --wait=false >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "== Resources"
for r in keepercluster clickhousecluster; do
  expect "$r clickhouse is Ready" True \
    "$(k get "$r" clickhouse -o json 2>/dev/null | jq -r '.status.conditions[]? | select(.type == "Ready").status')"
done
expect "access Job completed" True \
  "$(k get job clickhouse-access -o json 2>/dev/null | jq -r '.status.conditions[]? | select(.type == "Complete").status')"
IMAGE="$(k get pod "$S0" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null)"
[[ -n "$IMAGE" ]] || { echo "Error: no server pod $S0."; exit 1; }

# The routes for desktop SQL clients, pinned to the gateway in the client pod.
HTTPS_HOST="$(k get httproute clickhouse -o jsonpath='{.spec.hostnames[0]}' 2>/dev/null)"
NATIVE_HOST="$(k get tlsroute clickhouse-native -o jsonpath='{.spec.hostnames[0]}' 2>/dev/null)"
GATEWAY_IP="$(kubectl -n kgateway-system get service archistrate-gateway -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
HOST_ALIASES='[]'
((ROUTES)) && [[ -n "$HTTPS_HOST" && -n "$NATIVE_HOST" && -n "$GATEWAY_IP" ]] \
  && HOST_ALIASES="$(jq -n --arg ip "$GATEWAY_IP" --arg a "$HTTPS_HOST" --arg b "$NATIVE_HOST" '[{ip: $ip, hostnames: [$a, $b]}]')"

probe_pod() { # <namespace> <name> <labels as JSON> <env as JSON> <volumes as JSON> <mounts as JSON> [host aliases as JSON]
  jq -n --arg ns "$1" --arg name "$2" --arg image "$IMAGE" --argjson labels "$3" --argjson env "$4" \
    --argjson volumes "$5" --argjson mounts "$6" --argjson aliases "${7:-[]}" '{
      apiVersion: "v1", kind: "Pod", metadata: {name: $name, namespace: $ns, labels: $labels},
      spec: {restartPolicy: "Never", automountServiceAccountToken: false, activeDeadlineSeconds: 1800,
        securityContext: {runAsNonRoot: true, runAsUser: 101, runAsGroup: 101, fsGroup: 101,
                          seccompProfile: {type: "RuntimeDefault"}},
        volumes: $volumes, hostAliases: $aliases,
        containers: [{name: "probe", image: $image, command: ["sleep", "1800"], env: $env, volumeMounts: $mounts,
          resources: {requests: {cpu: "10m", memory: "64Mi"}, limits: {memory: "512Mi"}},
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}}]}}' \
    | kubectl apply -f - >/dev/null
}
secret_env() { jq -n --arg n "$1" --arg s "$2" --arg k "$3" '{name: $n, valueFrom: {secretKeyRef: {name: $s, key: $k}}}'; }
ALLOW='{"platform.archistrate.dev/clickhouse-client": "true"}'
# The labels that ours and the operator's policies look for, in the wrong namespace.
SPOOF='{"platform.archistrate.dev/clickhouse-client": "true", "clickhouse.com/role": "operator"}'
probe_pod "$NS" ch-check-client "$ALLOW" \
  "$(jq -s . <(secret_env SMOKE_PASSWORD clickhouse-access-passwords platform-smoke) \
             <(secret_env DEFAULT_PASSWORD clickhouse-server-users default-password) \
             <(secret_env ADMIN_PASSWORD clickhouse-platform-admin password) \
             <(secret_env BACKUP_PASSWORD clickhouse-access-passwords platform-backup) \
             <(secret_env READER_PASSWORD clickhouse-access-passwords grafana) \
             <(echo '{"name": "WRONG_PASSWORD", "value": "wrong"}'))" \
  '[{"name": "ca", "secret": {"secretName": "clickhouse-server-tls", "items": [{"key": "ca.crt", "path": "ca.crt"}]}},
    {"name": "gateway-ca", "configMap": {"name": "kind-gateway-ca", "optional": true}}]' \
  '[{"name": "ca", "mountPath": "/ca", "readOnly": true}, {"name": "gateway-ca", "mountPath": "/gateway-ca", "readOnly": true}]' \
  "$HOST_ALIASES" \
  && probe_pod "$NS" ch-check-stranger '{}' '[]' '[]' '[]' \
  && probe_pod default ch-check-spoof "$SPOOF" '[]' '[]' '[]' \
  && k wait pod/ch-check-client pod/ch-check-stranger --for=condition=Ready --timeout=180s >/dev/null \
  && kubectl -n default wait pod/ch-check-spoof --for=condition=Ready --timeout=180s >/dev/null \
  || { echo "Error: the probe pods didn't start."; exit 1; }
k exec ch-check-client -- sh -c \
  'printf "openSSL:\n  client:\n    caConfig: /ca/ca.crt\n    loadDefaultCAFile: false\n    verificationMode: strict\n" > /tmp/client.yaml'

echo "== Listeners"
listener() { k exec "$S0" -c clickhouse-server -- bash -c "timeout 2 bash -c '</dev/tcp/127.0.0.1/$1' 2>/dev/null && echo open || echo closed"; }
for port in 8123 9000; do expect "plaintext $port is closed" closed "$(listener "$port")"; done
expect "9009 (interserver) answers over HTTPS" "Ok." "$(k exec "$S0" -c clickhouse-server -- \
  wget -qO- --ca-certificate=/etc/clickhouse-server/tls/custom-ca.crt https://localhost:9009/ping 2>&1)"
expect "9009 refuses plaintext HTTP" refused "$(k exec "$S0" -c clickhouse-server -- \
  sh -c 'wget -qO- -T 5 -t 1 http://localhost:9009/ping >/dev/null 2>&1 && echo answered || echo refused')"

echo "== TLS (certificate from the platform CA, TLS 1.2 or newer)"
# A port-forward enters the pod's own network namespace, so it also reaches the
# ports that the NetworkPolicies close.
k get secret clickhouse-server-tls -o jsonpath='{.data.ca\.crt}' | base64 -d >"$TMP/ca.crt"
tls_check() { # <pod> <port> <name in the certificate> <Secret>
  local lport="" want got
  : >"$TMP/pf" # before the fork: the loop below must not read the previous port
  kubectl -n "$NS" port-forward "pod/$1" ":$2" >"$TMP/pf" 2>&1 &
  PF_PID=$!
  for _ in $(seq 50); do
    lport="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+).*/\1/p' "$TMP/pf" | head -1)"
    [[ -n "$lport" ]] && break
    sleep 0.2
  done
  out="$(openssl s_client -connect "127.0.0.1:$lport" -CAfile "$TMP/ca.crt" -verify_return_error \
    -verify_hostname "$3" </dev/null 2>&1)"
  expect_error "$1:$2 is verified as $3" 'Verify return code: 0 \(ok\)|Verification: OK' "$out"
  want="$(k get secret "$4" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial)"
  got="$(openssl x509 -noout -serial <<<"$out" 2>/dev/null)"
  expect "$1:$2 serves the current certificate of $4" "$want" "$got"
  out="$(openssl s_client -connect "127.0.0.1:$lport" -tls1_1 -cipher 'ALL:@SECLEVEL=0' </dev/null 2>&1)"
  if grep -qE 'no protocols available|[Uu]nknown option' <<<"$out"; then
    echo "  skip  $1:$2 refuses TLS 1.1 (this openssl can't speak it)"
  else
    expect_error "$1:$2 refuses TLS 1.1" 'alert (protocol version|handshake failure)' "$out"
  fi
  kill "$PF_PID" 2>/dev/null; wait "$PF_PID" 2>/dev/null; PF_PID=""
}
KEEPERS="$(k get pod -l app=clickhouse-keeper,clickhouse.com/role=clickhouse-keeper -o jsonpath='{.items[*].metadata.name}')"
for pod in "$S0" "$S1"; do
  tls_check "$pod" 8443 "$SVC" clickhouse-server-tls
  tls_check "$pod" 9440 "$SVC" clickhouse-server-tls
done
tls_check "$S0" 9009 "$S0.$HEADLESS" clickhouse-server-tls
for pod in $KEEPERS; do
  tls_check "$pod" 2281 "$pod.clickhouse-keeper-headless.clickhouse.svc.cluster.local" clickhouse-keeper-tls
done
tls_check "${KEEPERS%% *}" 9234 "${KEEPERS%% *}.clickhouse-keeper-headless.clickhouse.svc.cluster.local" clickhouse-keeper-tls

echo "== NetworkPolicies"
SIP="$(k get pod "$S0" -o jsonpath='{.status.podIP}')"
KIP="$(k get pod "${KEEPERS%% *}" -o jsonpath='{.status.podIP}')"
reachable() { # <namespace> <pod> -> the ports that accept a connection, or "none"
  kubectl -n "$1" exec "$2" -- bash -c '
    open=""
    for t in server:'"$SIP"':{8443,9440,8123,9000,9001,9002,9009,9363} keeper:'"$KIP"':{2181,2281,9123,9234,9090}; do
      IFS=: read -r what ip port <<<"$t"
      timeout 2 bash -c "</dev/tcp/$ip/$port" 2>/dev/null && open="$open $what:$port"
    done
    open="${open# }"; echo "${open:-none}"'
}
expect "an allowed client reaches 8443 and 9440 only" "server:8443 server:9440" "$(reachable "$NS" ch-check-client)"
expect "another pod in the namespace reaches nothing" none "$(reachable "$NS" ch-check-stranger)"
expect "a pod in 'default' with both labels copied reaches nothing" none "$(reachable default ch-check-spoof)"

echo "== Users"
expect "users in the server configuration" "default,operator,platform_admin" "$(local_sql "$S0" \
  "SELECT arrayStringConcat(arraySort(groupArray(name)), ',') FROM system.users WHERE storage = 'users_xml'")"
expect "no user without a password" 0 "$(local_sql "$S0" \
  "SELECT count() FROM system.users WHERE empty(auth_type) OR has(auth_type, 'no_password')")"
expect "platform_smoke signs in" platform_smoke "$(smoke_sql 'SELECT currentUser()')"
expect_error "a wrong password is refused" AUTHENTICATION_FAILED \
  "$(client_sql platform_smoke WRONG_PASSWORD "$SVC" 'SELECT 1')"
expect_error "default is refused from another pod, with the right password" AUTHENTICATION_FAILED \
  "$(client_sql default DEFAULT_PASSWORD "$SVC" 'SELECT 1')"
expect "default works inside the pod" default "$(local_sql "$S0" 'SELECT currentUser()')"
for sql in "SELECT count() FROM system.query_log" "SELECT count() FROM system.users" \
           "CREATE TABLE default.t (a Int8) ENGINE = MergeTree ORDER BY a" "CREATE DATABASE other" \
           "DROP DATABASE platform_smoke" "CREATE USER other IDENTIFIED BY 'x'" \
           "GRANT SELECT ON *.* TO platform_smoke" "SELECT * FROM url('http://example.com/', 'RawBLOB')"; do
  expect_error "without a grant: ${sql%% (*}" ACCESS_DENIED "$(smoke_sql "$sql")"
done
expect_error "a user can't use the servers' cloud identity" SETTING_CONSTRAINT_VIOLATION \
  "$(smoke_sql 'SET s3_allow_server_credentials_in_user_queries = 1')"
expect_error "a user can't lift its memory limit" SETTING_CONSTRAINT_VIOLATION "$(smoke_sql 'SET max_memory_usage = 0')"

echo "== Replication"
out="$(smoke_sql "CREATE TABLE $TABLE (id UInt64, ts DateTime64(3) DEFAULT now64(3))
  ENGINE = ReplicatedMergeTree PARTITION BY toYYYYMM(ts) ORDER BY id FORMAT Null")"
expect "create a replicated table" "" "$out" # the insert and the read prove it
expect "insert on replica 0" "" "$(client_sql platform_smoke SMOKE_PASSWORD "$S0.$HEADLESS" "INSERT INTO $TABLE (id) VALUES (1)")"
count_until() { # <replica pod> <rows>: waits up to 30 s
  local n=""
  for _ in $(seq 30); do
    n="$(client_sql platform_smoke SMOKE_PASSWORD "$1.$HEADLESS" "SELECT count() FROM $TABLE")"
    [[ "$n" == "$2" ]] && break
    sleep 1
  done
  echo "$n"
}
expect "read it on replica 1" 1 "$(count_until "$S1" 1)"

wait_ready() { # <resource>: Ready for the current spec, with every replica back
  for _ in $(seq 100); do
    k get "$1" clickhouse -o json | jq -e '(.status.conditions[] | select(.type == "Ready").status == "True")
      and .status.readyReplicas == .spec.replicas * (.spec.shards // 1)' >/dev/null && return 0
    sleep 3
  done
  return 1
}
ROWS=1
failover() { # <what> <pod to delete> <resource>
  local n="${FAILOVER_INSERTS:-100}" from=$((ROWS + 1)) result
  # One insert per row through the Service, as an ordinary client: a failed
  # insert is retried, and an identical retry is dropped, so the counts stay exact.
  k exec ch-check-client -- bash -c '
    retries=0; lost=0; slowest=0
    for ((i = $1; i < $1 + $2; i++)); do
      t0=$(date +%s%3N); done=0
      for try in 1 2 3 4 5; do
        if clickhouse-client --config-file /tmp/client.yaml --secure --port 9440 --connect_timeout 3 --host "$3" \
          --user platform_smoke --password "$SMOKE_PASSWORD" -q "INSERT INTO $4 (id) VALUES ($i)" >/dev/null 2>&1; then done=1; break; fi
        retries=$((retries + 1)); sleep 0.5
      done
      ((done)) || lost=$((lost + 1))
      t=$(($(date +%s%3N) - t0)); ((t > slowest)) && slowest=$t
      sleep 0.1
    done
    echo "lost=$lost retries=$retries slowest=${slowest}ms"' _ "$from" "$n" "$SVC" "$TABLE" >"$TMP/inserts" 2>&1 &
  local loop=$!
  sleep 3
  k delete pod "$2" --wait=false >/dev/null
  wait "$loop"
  result="$(cat "$TMP/inserts")"
  if [[ "$result" == lost=0\ * ]]; then ok "$1: $n of $n inserts accepted ($result)"; else fail "$1: $result"; fi
  ROWS=$((ROWS + n))
  if wait_ready "$3"; then ok "$2 is back"; else fail "$2 didn't come back"; fi
  expect "$1: replica 0 has $ROWS rows" "$ROWS" "$(count_until "$S0" "$ROWS")"
  expect "$1: replica 1 has $ROWS rows" "$ROWS" "$(count_until "$S1" "$ROWS")"
}
if ((FAILOVER)); then
  echo "== Failover"
  failover "server pod deleted" "$S1" clickhousecluster
  leader=""
  for pod in $KEEPERS; do
    [[ "$(k exec "$pod" -- wget -qO- http://127.0.0.1:9123/ready 2>/dev/null | jq -r .details.role)" == leader ]] && leader="$pod"
  done
  if [[ -n "$leader" ]]; then
    failover "Keeper leader deleted" "$leader" keepercluster
  else
    fail "no Keeper leader found"
  fi
fi

smoke_collection() { local_sql "$S0" "SELECT name FROM system.named_collections WHERE name LIKE 'kafka\_platform\_smoke\_%'"; }
until_equal() { # <expected> <seconds> <command...>: the last output
  local want="$1" n="$2" got=""
  shift 2
  while ((n-- > 0)); do
    got="$("$@")"
    [[ "$got" == "$want" ]] && break
    sleep 1
  done
  echo "$got"
}
if ((KAFKA)); then
  echo "== Kafka ingestion"
  expect "the server configuration for Kafka is written (ExternalSecret)" True "$(k get externalsecret clickhouse-kafka-config \
    -o json 2>/dev/null | jq -r '.status.conditions[]? | select(.type == "Ready").status')"
  for pod in "$S0" "$S1"; do
    # A new Secret reaches the pod with the kubelet's next sync.
    expect "$pod has loaded the collection kafka_platform_smoke_*" 1 "$(until_equal 1 150 local_sql "$pod" \
      "SELECT count() FROM system.named_collections WHERE name LIKE 'kafka\_platform\_smoke\_%'")"
  done
  COLLECTION="$(smoke_collection)"
  queue() { echo "CREATE TABLE $1 (run String, id UInt64) ENGINE = Kafka($COLLECTION, kafka_format = 'JSONEachRow'$2)$3 FORMAT Null"; }
  expect "platform_smoke creates the pipeline" "" "$(
    smoke_sql "CREATE TABLE ${KTABLE}_events (id UInt64, consumer String) ENGINE = ReplicatedMergeTree ORDER BY id FORMAT Null"
    smoke_sql "$(queue "${KTABLE}_queue" "" "")"
    smoke_sql "CREATE MATERIALIZED VIEW ${KTABLE}_mv TO ${KTABLE}_events AS
      SELECT id, hostName() AS consumer FROM ${KTABLE}_queue WHERE run = '$RUN' FORMAT Null")"
  for pod in "$S0" "$S1"; do
    expect "$pod signed in and consumes 2 of the 4 partitions" 2 "$(until_equal 2 60 local_sql "$pod" \
      "SELECT sum(length(assignments.partition_id)) FROM system.kafka_consumers WHERE table = '${KTABLE#*.}_queue'")"
  done
  # Each INSERT is one batch in one random partition, so 16 of them reach both replicas.
  sql=""
  for i in $(seq 0 15); do sql+="INSERT INTO ${KTABLE}_queue SELECT '$RUN', number + $((i * 25)) FROM numbers(25);"; done
  expect "400 events written to the topic" "" "$(smoke_sql "$sql")"
  for pod in "$S0" "$S1"; do
    expect "all 400 events are on $pod" 400 "$(until_equal 400 60 client_sql platform_smoke SMOKE_PASSWORD "$pod.$HEADLESS" \
      "SELECT uniqExact(id) FROM ${KTABLE}_events")"
    expect "$pod: no consumer error" 0 "$(local_sql "$pod" \
      "SELECT sum(length(exceptions.text)) FROM system.kafka_consumers WHERE table = '${KTABLE#*.}_queue'")"
  done
  expect "both replicas consumed" 2 "$(smoke_sql "SELECT uniqExact(consumer) FROM ${KTABLE}_events")"
  # Every table uses one Kafka identity: the collection must not be redirected.
  for change in "kafka_topic_list = 'app-events'" "kafka_broker_list = 'example.com:9092'" "kafka_group_name = 'x'" \
                "kafka_security_protocol = 'SASL_PLAINTEXT'" "kafka.sasl_oauthbearer_token_endpoint_url = 'https://example.com/'" \
                "kafka.bootstrap_servers = 'example.com:9092'" "kafka.enable_ssl_certificate_verification = 'false'"; do
    expect_error "refused: ${change%% =*} in the arguments" "Override not allowed" "$(smoke_sql "$(queue "${KTABLE}_bad" ", $change" "")")"
  done
  expect_error "refused: kafka_topic_list in SETTINGS" "Override not allowed" \
    "$(smoke_sql "$(queue "${KTABLE}_bad" "" " SETTINGS kafka_topic_list = 'app-events'")")"
  expect_error "platform_smoke can't list the collections" ACCESS_DENIED "$(smoke_sql "SELECT * FROM system.named_collections")"
fi

if ((GRANT)); then
  echo "== Grant for an application (ADR 0010)"
  remove_grant
  kubectl wait "namespace/$APP_NS" --for=delete --timeout=120s >/dev/null 2>&1
  password="$(openssl rand -hex 24)"
  # Database, role and user: 20-platform-smoke.sql with another name.
  out="$(sed -e "s/platform_smoke/$APP/g" -e "s/\${secret:platform-smoke}/$password/g" "$ACCESS_SQL" \
    | k exec -i ch-check-client -- sh -c 'clickhouse-client --config-file /tmp/client.yaml --secure --port 9440 --host "$1" \
        --user platform_admin --password "$ADMIN_PASSWORD" --distributed_ddl_output_mode throw' _ "$SVC" 2>&1 | grep -i exception)"
  expect "database, owner role and user from the template" "" "$out"
  # Credentials: one Secret per user, which only the application's ESO account reads.
  k create secret generic clickhouse-user-ch-check-app --from-literal=password="$password" >/dev/null
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $APP_NS, labels: {platform.archistrate.dev/trust-bundle: "true"}}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: external-secrets-clickhouse, namespace: $APP_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: ch-check-app, namespace: $NS}
rules:
  - {apiGroups: [""], resources: [secrets], verbs: [get, list, watch], resourceNames: [clickhouse-user-ch-check-app]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: ch-check-app, namespace: $NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ch-check-app}
subjects: [{kind: ServiceAccount, name: external-secrets-clickhouse, namespace: $APP_NS}]
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: clickhouse, namespace: $APP_NS}
spec:
  provider:
    kubernetes:
      remoteNamespace: $NS
      server: {url: "https://kubernetes.default.svc", caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt}}
      auth: {serviceAccount: {name: external-secrets-clickhouse}}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: clickhouse, namespace: $APP_NS}
spec:
  refreshInterval: 15m
  secretStoreRef: {name: clickhouse, kind: SecretStore}
  data: [{secretKey: password, remoteRef: {key: clickhouse-user-ch-check-app, property: password}}]
YAML
  probe_pod "$APP_NS" ch-check-app '{}' "$(jq -s . <(secret_env APP_PASSWORD clickhouse password))" \
    '[{"name": "ca", "configMap": {"name": "platform-ca-bundle"}}]' '[{"name": "ca", "mountPath": "/ca", "readOnly": true}]'
  if kubectl -n "$APP_NS" wait pod/ch-check-app --for=condition=Ready --timeout=120s >/dev/null 2>&1; then
    ok "the application has the password (ESO) and the platform CA"
  else
    fail "the application's pod didn't start"
  fi
  kubectl -n "$APP_NS" exec ch-check-app -- sh -c \
    'printf "openSSL:\n  client:\n    caConfig: /ca/ca.crt\n    loadDefaultCAFile: false\n    verificationMode: strict\n" > /tmp/client.yaml'
  app_sql() { # <host> <sql>
    kubectl -n "$APP_NS" exec ch-check-app -- sh -c 'clickhouse-client --config-file /tmp/client.yaml --secure --port 9440 \
      --connect_timeout 5 --host "$1" --user "$2" --password "$APP_PASSWORD" -q "$3"' _ "$1" "$APP" "$2" 2>&1
  }
  expect_error "without the network grant it can't connect" "SOCKET_TIMEOUT|NETWORK_ERROR" "$(app_sql "$SVC" "SELECT 1")"
  # What one more value in the policy clickhouse-clients does.
  k get networkpolicy clickhouse-clients -o json | jq --arg ns "$APP_NS" '{apiVersion, kind,
    metadata: {name: "ch-check-app", namespace: .metadata.namespace}, spec: (.spec | .ingress[0].from =
      [{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": $ns}}}])}' | kubectl apply -f - >/dev/null
  expect "with it, the application signs in" "$APP" "$(until_equal "$APP" 30 app_sql "$SVC" "SELECT currentUser()")"
  expect "it creates its own table and inserts" "" "$(
    app_sql "$SVC" "CREATE TABLE $APP.t (id UInt64) ENGINE = ReplicatedMergeTree ORDER BY id FORMAT Null"
    app_sql "$SVC" "INSERT INTO $APP.t VALUES (1), (2), (3)")"
  for pod in "$S0" "$S1"; do
    expect "its rows are on $pod" 3 "$(until_equal 3 30 app_sql "$pod.$HEADLESS" "SELECT count() FROM $APP.t")"
  done
  for sql in "INSERT INTO $TABLE (id) VALUES (999)" "SELECT count() FROM $TABLE" "DROP TABLE $TABLE" "DROP DATABASE $APP" \
             "CREATE TABLE platform_smoke.x (id UInt64) ENGINE = ReplicatedMergeTree ORDER BY id" \
             "CREATE TABLE $APP.u (id UInt64) ENGINE = URL('http://example.com/', 'RawBLOB')"; do
    expect_error "refused: ${sql%% (*}" ACCESS_DENIED "$(app_sql "$SVC" "$sql")"
  done
fi

if ((BACKUP)); then
  echo "== Backups"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for pod in "$S0" "$S1"; do
    expect "$pod has loaded the collection backups_*" 1 "$(until_equal 1 150 local_sql "$pod" \
      "SELECT count() FROM system.named_collections WHERE name LIKE 'backups\_%'")"
  done
  # Its output has no secret in it: the Job replaces the name.
  if out="$("$(dirname "${BASH_SOURCE[0]}")/restore.sh" drill platform_smoke --fresh 2>&1)"; then
    ok "a new backup restores with equal counts on both replicas"
  else
    fail "the restore drill failed"
  fi
  sed 's/^/        /' <<<"$out"
  expect "the drill left no database behind" 0 "$(local_sql "$S0" "SELECT count() FROM system.databases WHERE name LIKE 'restore\_drill\_%'")"
  expect_error "platform_backup can't read a table" ACCESS_DENIED \
    "$(client_sql platform_backup BACKUP_PASSWORD "$SVC" "SELECT count() FROM $TABLE")"
  expect_error "an application can't make a backup" ACCESS_DENIED "$(smoke_sql "BACKUP TABLE $TABLE TO S3(backups, 'x')")"
  name="$(k get secret clickhouse-backup-job -o jsonpath='{.data.collection}' | base64 -d)"
  for pod in "$S0" "$S1"; do
    expect "$pod: the name isn't in the server log" 0 "$(k logs "$pod" -c clickhouse-server --since-time="$since" | grep -cF "${name:-empty}")"
  done
fi

if ((GRAFANA)); then
  echo "== Grafana"
  expect "the Job clickhouse-grafana completed" True "$(kubectl -n monitoring get job clickhouse-grafana -o json 2>/dev/null \
    | jq -r '.status.conditions[]? | select(.type == "Complete").status')"
  : >"$TMP/pf"
  kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana :80 >"$TMP/pf" 2>&1 &
  PF_PID=$!
  for _ in $(seq 50); do
    lport="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+).*/\1/p' "$TMP/pf" | head -1)"
    [[ -n "$lport" ]] && break
    sleep 0.2
  done
  admin="$(kubectl -n monitoring get secret grafana-admin-credentials -o json | jq -r '.data | (."admin-user" | @base64d) + ":" + (."admin-password" | @base64d)')"
  grafana() { # <organization id> <path> [body]
    curl -sS -m 30 -K <(printf 'user = "%s"' "$admin") -H "X-Grafana-Org-Id: $1" -H 'Content-Type: application/json' \
      ${3:+-d "$3"} "http://127.0.0.1:$lport$2" 2>&1
  }
  org="$(grafana 1 /api/orgs/name/ClickHouse | jq -r '.id // empty')"
  query() { jq -nc --arg q "$1" '{from: "now-1h", to: "now", queries: [{refId: "A", datasource: {uid: "clickhouse"}, editorType: "sql", format: 1, rawSql: $q}]}'; }
  value() { jq -r '.results.A | .frames[0].data.values[0][0]? // .error // "nothing"' 2>/dev/null; }
  expect "a query in the organization ClickHouse runs as the SQL user grafana" grafana \
    "$(grafana "${org:-0}" /api/ds/query "$(query 'SELECT currentUser()')" | value)"
  expect_error "it can't write" ACCESS_DENIED\|"Not enough privileges" \
    "$(grafana "${org:-0}" /api/ds/query "$(query "INSERT INTO $TABLE (id) VALUES (1)")" | value)"
  expect "the main organization has no ClickHouse data source" 0 \
    "$(grafana 1 /api/datasources | jq '[.[] | select(.type == "grafana-clickhouse-datasource")] | length')"
  kill "$PF_PID" 2>/dev/null; wait "$PF_PID" 2>/dev/null; PF_PID=""
fi

if ((LAKE)); then
  echo "== Data lake"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  lake_sql() { client_sql grafana READER_PASSWORD "$1.$HEADLESS" "$2"; } # a user with the role clickhouse_reader
  ICEBERG='lakehouse.`platform_smoke.iceberg_events`'
  expect "the Job clickhouse-access-lake completed" True "$(k get job clickhouse-access-lake -o json 2>/dev/null \
    | jq -r '.status.conditions[]? | select(.type == "Complete").status')"
  for pod in "$S0" "$S1"; do
    # A new Secret reaches the pod with the kubelet's next sync.
    expect "$pod: a reader finds the collection lake_*, and no other" 1 "$(until_equal 1 150 lake_sql "$pod" \
      "SELECT if(count() = countIf(name LIKE 'lake\_%'), count(), -1) FROM system.named_collections")"
  done
  LAKE_COLLECTION="$(lake_sql "$S0" "SELECT name FROM system.named_collections WHERE name LIKE 'lake\_%'")"
  s3() { echo "s3($LAKE_COLLECTION, filename = '$1'${2:-})"; }
  expect "the Iceberg table of the Spark smoke job is listed" 1 "$(lake_sql "$S0" "SHOW TABLES FROM lakehouse" \
    | grep -cx 'platform_smoke.iceberg_events')"
  for what in "Iceberg table|$ICEBERG" "Parquet files|$(s3 'delta/platform_smoke/delta_events/*.parquet')"; do
    a="$(lake_sql "$S0" "SELECT count() FROM ${what#*|}")" b="$(lake_sql "$S1" "SELECT count() FROM ${what#*|}")"
    expect_error "${what%%|*}: $S0 reads rows${a:+ ($(head -c 20 <<<"$a"))}" '^[1-9][0-9]*$' "$a"
    expect "${what%%|*}: the same count on $S1" "$a" "$b"
  done
  echo "  info  Spark has to count the same: SELECT count(*) FROM lakehouse.platform_smoke.iceberg_events"
  other="$(admin_sql "SELECT name FROM system.tables WHERE database = 'lakehouse' AND name NOT LIKE 'platform\_smoke.%'
    LIMIT 1 SETTINGS show_data_lake_catalogs_in_system_tables = 1")"
  if [[ -n "$other" ]]; then
    expect_error "a reader can't read an Iceberg namespace without a grant (${other:0:80})" ACCESS_DENIED \
      "$(lake_sql "$S0" "SELECT count() FROM lakehouse.\`$other\`")"
  else
    echo "  skip  a reader can't read an Iceberg namespace without a grant (Polaris has only platform_smoke)"
  fi
  expect_error "an application without a grant can't read the lake" ACCESS_DENIED "$(smoke_sql "SELECT count() FROM $ICEBERG")"
  expect_error "s3() can't read the files of Iceberg tables" "AccessDenied|Access Denied" \
    "$(lake_sql "$S0" "SELECT count() FROM $(s3 'warehouse/platform_smoke/iceberg_events/data/*.parquet')")"
  expect_error "s3() can't be pointed at another bucket" "Override not allowed" \
    "$(lake_sql "$S0" "SELECT count() FROM $(s3 x ", url = 'https://example.com/other/'")")"
  # The strongest user, so that the refusal comes from the storage and not from a missing grant.
  expect_error "a write to an Iceberg table is refused" "AccessDenied|Access Denied" "$(admin_sql \
    "INSERT INTO $ICEBERG SETTINGS allow_insert_into_iceberg = 1, async_insert = 0 SELECT 1, 'check', now()")"
  expect_error "a write with s3() is refused" "AccessDenied|Access Denied" \
    "$(admin_sql "INSERT INTO FUNCTION $(s3 'delta/check.parquet') SELECT 1")"
  expect_error "the servers don't connect to another host" UNACCEPTABLE_URL "$(admin_sql "SELECT * FROM url('https://example.com/', 'RawBLOB')")"
  expect_error "nor to another bucket" UNACCEPTABLE_URL "$(admin_sql \
    "SELECT * FROM s3('https://s3.us-east-1.amazonaws.com/other-bucket/x', NOSIGN, 'RawBLOB')")"
  for pod in "$S0" "$S1"; do
    expect "$pod: the name isn't in the server log" 0 "$(k logs "$pod" -c clickhouse-server --since-time="$since" | grep -cF "${LAKE_COLLECTION:-empty}")"
  done
  expect "the client secret isn't in Keeper's DDL queue" 0 "$(admin_sql \
    "SELECT count() FROM system.zookeeper WHERE path = '/clickhouse/task_queue/ddl' AND value LIKE '%catalog_credential%'")"
fi

if ((ROUTES)); then
  echo "== Routes for desktop SQL clients"
  if [[ "$HOST_ALIASES" == '[]' ]]; then
    fail "the routes or the gateway are missing (manifests/routes.yaml)"
  else
    # HTTPS as DBeaver uses it: <user> <password variable> <path> [scheme]. Prints the body, or wget's error.
    https() {
      k exec ch-check-client -- sh -c 'cat /etc/ssl/certs/ca-certificates.crt /gateway-ca/ca.crt > /tmp/gateway.crt 2>/dev/null
        wget -qO- -T 20 -t 1 -S --ca-certificate=/tmp/gateway.crt --header "X-ClickHouse-User: $1" \
          --header "X-ClickHouse-Key: $(printenv "$2")" --post-data "SELECT currentUser() || (SELECT toString(sum(sleepEachRow(1))) FROM numbers(1))" \
          "$4://$5$3" 2>&1 | grep -vE "^  [A-Za-z-]+:"' _ "$1" "$2" "$3" "${4:-https}" "$HTTPS_HOST" 2>&1
    }
    native() { client_native "$1" "$2" --config-file /tmp/client.yaml --secure; }
    client_native() { # <user> <password variable> <options...>
      local user="$1" var="$2"; shift 2
      k exec ch-check-client -- sh -c 'host="$1" user="$2" var="$3"; shift 3
        clickhouse-client "$@" --host "$host" --port 443 --connect_timeout 5 --receive_timeout 10 --user "$user" \
          --password "$(printenv "$var")" -q "SELECT currentUser()"' _ "$NATIVE_HOST" "$user" "$var" "$@" 2>&1
    }
    expect "$HTTPS_HOST: signs in" grafana0 "$(https grafana READER_PASSWORD / | tail -1)"
    expect_error "$HTTPS_HOST: a wrong password is refused" "HTTP/1.1 (401|403|516)" "$(https grafana WRONG_PASSWORD /)"
    expect_error "$HTTPS_HOST: default is refused, with the right password" "HTTP/1.1 (401|403)" "$(https default DEFAULT_PASSWORD /)"
    for path in /play /dashboard; do
      expect_error "$HTTPS_HOST: $path doesn't exist" "HTTP/1.1 404" "$(https grafana READER_PASSWORD "$path")"
    done
    expect_error "$HTTPS_HOST: plain HTTP is refused, and not redirected" "HTTP/1.1 404" "$(https grafana READER_PASSWORD / http)"
    expect "$NATIVE_HOST: signs in, and the certificate is the server's own" grafana "$(native grafana READER_PASSWORD)"
    expect_error "$NATIVE_HOST: a wrong password is refused" AUTHENTICATION_FAILED "$(native grafana WRONG_PASSWORD)"
    expect_error "$NATIVE_HOST: plaintext is refused" "NetException|NETWORK_ERROR|UNEXPECTED_PACKET" "$(client_native grafana READER_PASSWORD)"
  fi
fi

for pod in "$S0" "$S1"; do
  # The tables of this run can still have an entry in the queue.
  expect "$pod: no read-only replica and no replication backlog" "0 0" "$(until_equal "0 0" 30 local_sql "$pod" \
    "SELECT concat(countIf(is_readonly OR active_replicas < total_replicas), ' ', sum(queue_size)) FROM system.replicas")"
done

echo "== Memory"
# "own" can't be reclaimed. The rest of the working set is page cache, mostly the
# mapped server binary (about 500 MiB), which the kernel drops under pressure.
for pod in "$S0" "$S1" $KEEPERS; do
  # shellcheck disable=SC2016
  echo "  $pod: $(k exec "$pod" -- sh -c 'awk -v c="$(cat /sys/fs/cgroup/memory.current)" -v m="$(cat /sys/fs/cgroup/memory.max)" \
    "{v[\$1] = \$2} END {printf \"%d MiB own, %d MiB working set, limit %d MiB\", (v[\"anon\"] + v[\"kernel\"]) / 1048576, (c - v[\"inactive_file\"]) / 1048576, m / 1048576}" \
    /sys/fs/cgroup/memory.stat')"
  expect "$pod wasn't OOM-killed" "" "$(k get pod "$pod" -o json \
    | jq -r '.status.containerStatuses[]?.lastState.terminated | select(.reason == "OOMKilled") | .finishedAt')"
done
# At 90 % of its memory limit a Keeper refuses writes, and every table turns
# read-only while the pods and both custom resources stay Ready.
for pod in $KEEPERS; do
  expect "$pod refused no request for lack of memory" "exceeded=0 refused=0" "$(k exec "$pod" -- \
    wget -qO- http://127.0.0.1:9090/metrics 2>/dev/null | awk '
      $1 == "ClickHouseAsyncMetrics_KeeperIsExceedingMemorySoftLimitHit" {e = $2}
      $1 == "ClickHouseProfileEvents_KeeperRequestRejectedDueToSoftMemoryLimitCount" {r = $2}
      END {printf "exceeded=%s refused=%s", e, r}')"
done

echo
if ((FAILED)); then echo "$FAILED check(s) FAILED"; exit 1; fi
echo "ALL CHECKS PASSED"
