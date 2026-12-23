#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Check that Spark still reaches Polaris after its token has expired. Keycloak
# access tokens live 5 minutes, so a broken renewal shows only in jobs that run
# longer: spark-platform-smoke doesn't see it. Run it after a change to the
# catalog settings or an upgrade of Spark, Iceberg, Polaris or Keycloak.
#
# One driver commits to the Iceberg table platform_smoke.token_renewal, and again
# after 6 and 11 minutes (two renewals). The paths run one after the other, about
# 12 minutes each:
#   submit   an Argo Workflow through the WorkflowTemplate spark-submit, with the
#            platform defaults of the cluster (defaults.json)
#   connect  a client on this machine through the Spark Connect server, over a
#            port-forward (this skips the gateway and its JWT check). If the
#            cluster runs no server (kind), it starts one from this checkout's
#            spark-connect/server.yaml, under a name of its own, and removes it.
#
# Usage:
#   scripts/spark/check-token-renewal.sh [submit|connect]     default: both
# Env:
#   KUBECONFIG         honoured (default: kubectl's own)
#   ENVIRONMENT        whose server.yaml to start when no server runs (kind)
#   COMMIT_OFFSETS     seconds of the later commits (360,660)
#   CONNECT_PORT       local port of the port-forward (25002)
# Requires: kubectl, jq, yq; python3 with venv and PyPI access for `connect` (it
# installs pyspark-client under ~/.cache/archistrate). Exit code 1 if a path fails.
# ---------------------------------------------------------------------------
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JOB="$HERE/token_renewal_job.py"
SERVER="$HERE/../../infrastructure/environments/${ENVIRONMENT:-kind}/spark/manifests/spark-connect/server.yaml"
OFFSETS="${COMMIT_OFFSETS:-360,660}"
PORT="${CONNECT_PORT:-25002}"
WF_NS=argo-workflows-system
NAME="token-renewal-$(date +%s)"
CONNECT_APP=spark-connect
TMP="$(mktemp -d)"
PF_PID="" SUBMITTED=0 STARTED_SERVER=0 FAILED=0

usage() { sed -n '/^# Usage:/,/^# installs/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
case "$#:${1:-}" in
  0:) PATHS=(submit connect) ;;
  1:submit | 1:connect) PATHS=("$1") ;;
  *) usage ;;
esac
for cmd in kubectl jq yq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required." >&2; exit 2; }
done
[[ "$OFFSETS" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "Error: COMMIT_OFFSETS must be seconds, comma-separated." >&2; exit 2; }

log() { echo "==> $*"; }
fail() { echo "  FAIL $*"; FAILED=1; }

stop_submit() {
  [[ "$SUBMITTED" == 1 ]] || return 0
  kubectl -n "$WF_NS" delete workflow "$NAME" --ignore-not-found >/dev/null
  kubectl -n spark delete sparkapplication "$NAME" --ignore-not-found --timeout=120s >/dev/null
  kubectl -n spark delete configmap "$NAME" --ignore-not-found >/dev/null
  SUBMITTED=0
}
stop_connect() {
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" 2>/dev/null
    wait "$PF_PID" 2>/dev/null
    PF_PID=""
  fi
  [[ "$STARTED_SERVER" == 1 ]] || return 0
  log "Remove the Spark Connect server this check started"
  kubectl -n spark delete sparkapplication "$CONNECT_APP" --ignore-not-found --timeout=180s >/dev/null
  kubectl -n spark wait pod -l "spark-role=driver,spark-app-name=$CONNECT_APP" --for=delete --timeout=120s >/dev/null 2>&1
  STARTED_SERVER=0
}
cleanup() { stop_submit; stop_connect; rm -rf "$TMP"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# A pass means nothing if the token outlives the waits: the nth later commit has to
# come after n lifetimes, so that it needs the nth renewal.
check_lifetime() { # <driver pod> <sparkapplication>
  local uri seconds offset n=0
  uri="$(kubectl -n spark get sparkapplication "$2" -o json \
    | jq -r '.spec.sparkConf["spark.sql.catalog.lakehouse.oauth2-server-uri"]')"
  seconds="$(kubectl -n spark exec -i "$1" -c spark-kubernetes-driver -- python3 - lifetime "$uri" <"$JOB")"
  [[ "$seconds" =~ ^[0-9]+$ ]] || { fail "can't read the lifetime of the Polaris token"; return 1; }
  for offset in ${OFFSETS//,/ }; do
    n=$((n + 1))
    if (( offset <= n * seconds )); then
      fail "the token lives $seconds s: the commits at $OFFSETS s don't need a renewal each (set COMMIT_OFFSETS)"
      return 1
    fi
  done
  log "The Polaris token lives $seconds s; commits at 0,$OFFSETS s"
}

wait_driver() { # <label selector> : prints the pod once it runs
  local pod i
  for ((i = 0; i < 100; i++)); do
    pod="$(kubectl -n spark get pods -l "$1" --field-selector=status.phase=Running -o name 2>/dev/null | head -1)"
    [[ -n "$pod" ]] && { echo "${pod#pod/}"; return 0; }
    sleep 3
  done
  return 1
}

check_submit() {
  local overrides pod phase=""
  log "submit: Workflow $WF_NS/$NAME"
  SUBMITTED=1
  kubectl -n spark create configmap "$NAME" --from-file=job.py="$JOB" >/dev/null || { fail "submit: ConfigMap"; return; }
  # A list in specOverrides replaces the default one, so extend the cluster's own.
  overrides="$(kubectl -n "$WF_NS" get configmap spark-platform-defaults -o json | jq -c --arg name "$NAME" '
    .data["defaults.json"] | fromjson | .spec.driverSpec.podTemplateSpec.spec
    | {spec: {driverSpec: {podTemplateSpec: {spec: {
        containers: (.containers | map(if .name == "spark-kubernetes-driver"
          then .volumeMounts += [{name: "job", mountPath: "/opt/token-renewal", readOnly: true}] else . end)),
        volumes: (.volumes + [{name: "job", configMap: {name: $name}}])}}}}}')"
  jq -n --arg name "$NAME" --arg offsets "$OFFSETS" --arg overrides "$overrides" '{
    apiVersion: "argoproj.io/v1alpha1", kind: "Workflow", metadata: {name: $name},
    spec: {entrypoint: "check", templates: [{name: "check", steps: [[{
      name: "submit", templateRef: {name: "spark-submit", template: "spark-submit"},
      arguments: {parameters: [
        {name: "appName", value: $name},
        {name: "mainApplicationFile", value: "local:///opt/token-renewal/job.py"},
        {name: "arguments", value: (["commit", $offsets] | tojson)},
        {name: "specOverrides", value: $overrides}]}}]]}]}}' \
    | kubectl -n "$WF_NS" create -f - >/dev/null || { fail "submit: Workflow"; return; }

  pod="$(wait_driver "spark-role=driver,spark-app-name=$NAME")" || { fail "submit: no driver after 5 minutes"; return; }
  check_lifetime "$pod" "$NAME" || return
  while phase="$(kubectl -n "$WF_NS" get workflow "$NAME" -o jsonpath='{.status.phase}')"; do
    # The driver pod disappears after a success: keep its log while it runs.
    kubectl -n spark logs "$pod" -c spark-kubernetes-driver >"$TMP/log" 2>/dev/null && [[ -s "$TMP/log" ]] && mv "$TMP/log" "$TMP/submit.log"
    [[ "$phase" == Succeeded || "$phase" == Failed || "$phase" == Error ]] && break
    sleep 5
  done
  report submit "$TMP/submit.log" "$([[ "$phase" == Succeeded ]]; echo $?)"
}

check_connect() {
  local pod version venv rc
  if ! kubectl -n spark get sparkapplication spark-connect >/dev/null 2>&1; then
    log "connect: no server runs, start one from ${SERVER#"$HERE/../../"}"
    # Not `spark-connect`: Spark refuses to start when the event log of an earlier
    # application with the same name and attempt exists.
    CONNECT_APP="$NAME-connect"
    STARTED_SERVER=1
    NAME="$CONNECT_APP" yq 'select(.kind == "SparkApplication") | .metadata.name = strenv(NAME)' "$SERVER" \
      | kubectl apply -f - >/dev/null || { fail "connect: server"; return; }
  fi
  pod="$(wait_driver "spark-role=driver,spark-app-name=$CONNECT_APP")" || { fail "connect: no driver after 5 minutes"; return; }
  check_lifetime "$pod" "$CONNECT_APP" || return

  version="$(kubectl -n spark get sparkapplication "$CONNECT_APP" -o jsonpath='{.spec.runtimeVersions.sparkVersion}')"
  venv="${XDG_CACHE_HOME:-$HOME/.cache}/archistrate/pyspark-client-$version"
  if ! "$venv/bin/python" -c 'import pyspark.sql.connect.session' 2>/dev/null; then
    log "connect: install pyspark-client $version in $venv"
    { python3 -m venv --clear "$venv" && "$venv/bin/pip" install -q "pyspark-client==$version"; } \
      || { fail "connect: pyspark-client"; return; }
  fi

  # A port-forward can drop during the waits; the client reconnects to its session.
  (
    trap 'kill "$child" 2>/dev/null; exit' TERM
    while true; do
      kubectl -n spark port-forward "pod/$pod" "$PORT:15002" >/dev/null 2>&1 &
      child=$!
      wait "$child"
      sleep 1
    done
  ) &
  PF_PID=$!
  log "connect: client session on $pod"
  SPARK_REMOTE="sc://localhost:$PORT" "$venv/bin/python" "$JOB" commit "$OFFSETS" >"$TMP/connect.log" 2>&1
  rc=$?
  kubectl -n spark logs "$pod" -c spark-kubernetes-driver >>"$TMP/connect.log" 2>/dev/null
  report connect "$TMP/connect.log" "$rc"
}

report() { # <path> <log> <exit status>
  local kept
  grep -F '[token-renewal]' "$2" | sed 's/^/  /'
  if [[ "$3" == 0 ]] && grep -q '^\[token-renewal\] .* OK$' "$2"; then
    echo "  ok   $1"
    return
  fi
  kept="${TMPDIR:-/tmp}/$NAME-$1.log"
  cp "$2" "$kept" 2>/dev/null
  fail "$1 (log: $kept)"
}

for path in "${PATHS[@]}"; do
  "check_$path"
  "stop_$path"
done
if [[ "$FAILED" == 0 ]]; then echo "TOKEN RENEWAL OK"; else echo "TOKEN RENEWAL FAILED"; fi
exit "$FAILED"
