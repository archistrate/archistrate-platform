#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Switch Cruise Control on or off on the kind Kafka cluster, at runtime
# (platform P9). It is off by default and after a cluster rebuild; Git never
# lists it.
#
#   cruise-control.sh on  [--yes]   deploy Cruise Control, wait until it can take a KafkaRebalance
#   cruise-control.sh off [--yes]   remove it and the topics it created
#   cruise-control.sh status        prints on | off | changing, and the details; exit status 0
#
# BOTH DIRECTIONS ROLL ALL THREE BROKERS ONCE: Strimzi adds or removes the
# Cruise Control metrics reporter in their configuration. With RF 3 and
# min.insync.replicas 2 the topics stay available, but every client reconnects
# and leadership moves. That takes about 3-6 minutes. Without --yes it asks first.
# Safe to run again: it continues where an interrupted run stopped.
#
# How. The switch lists the kustomize component components/cruise-control on the
# generated Application kind-kafka-cluster; the ApplicationSet ignores that field
# (applicationsets/kind-kafka.yaml). It then starts the sync itself: RollingSync
# never re-syncs an Application that changes after its step (argoproj/argo-cd#30556).
# Pointing the Application at another targetRevision drops the component again.
#
# Uses the current kube context (KUBECONFIG). kind only.
#   KAFKA_SWITCH_TIMEOUT   seconds to wait for the brokers (900)
# ---------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP=kind-kafka-cluster
NS=kafka
CLUSTER=kafka
COMPONENT=components/cruise-control
TOPICS='strimzi\.cruisecontrol\..*'
TIMEOUT="${KAFKA_SWITCH_TIMEOUT:-900}"

die() { echo "Error: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

app() { kubectl -n argocd get application "$APP" -o json; }
listed() { app | jq -e --arg c "$COMPONENT" 'any(.spec.sources[0].kustomize.components[]?; . == $c)' >/dev/null; }
kafka() { kubectl -n "$NS" get kafka "$CLUSTER" -o json; }

# What the cluster really runs: {spec, settled, pod, brokers}
observe() {
  local pods deploy
  pods="$(kubectl -n "$NS" get pods -l "strimzi.io/cluster=$CLUSTER,strimzi.io/broker-role=true" -o json)"
  deploy="$(kubectl -n "$NS" get deployment "$CLUSTER-cruise-control" --ignore-not-found -o json)"
  kafka | jq -c --argjson pods "$pods" --argjson deploy "${deploy:-null}" '{
    spec: (.spec.cruiseControl != null),
    settled: (.status.observedGeneration == .metadata.generation
      and any(.status.conditions[]?; .type == "Ready" and .status == "True")),
    pod: (if $deploy == null then "none" elif ($deploy.status.availableReplicas // 0) > 0 then "ready" else "starting" end),
    brokers_ready: ([$pods.items[] | select(.metadata.deletionTimestamp == null and any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length),
    brokers: ($pods.items | length)}'
}
reached() { # <true|false> : the cluster has settled in that state
  jq -e --argjson on "$1" '.spec == $on and .settled and .brokers_ready == 3 and .pod == (if $on then "ready" else "none" end)' >/dev/null
}

cmd_status() {
  local o state=changing want=off
  o="$(observe)"
  if listed; then want=on; fi
  if reached true <<<"$o" && [[ "$want" == on ]]; then state=on; fi
  if reached false <<<"$o" && [[ "$want" == off ]]; then state=off; fi
  echo "$state"
  jq -r --arg w "$want" '"  Application: \($w) · Kafka CR: \(if .spec then "on" else "off" end), \(if .settled then "Ready" else "not settled" end) · Cruise Control pod: \(.pod) · brokers Ready: \(.brokers_ready)/\(.brokers)"' <<<"$o"
}

operation_ends() { # <seconds>
  local deadline=$((SECONDS + $1))
  while [[ "$(app | jq -r '.status.operationState.phase // ""')" == Running || "$(app | jq -r '.operation != null')" == true ]]; do
    (( SECONDS < deadline )) || return 1
    sleep 3
  done
}

switch() { # <on|off> <true|false> <json patch>
  local word="$1" on="$2" patch="$3" o last="" deadline
  o="$(observe)"
  if reached "$on" <<<"$o" && { if [[ "$on" == true ]]; then listed; else ! listed; fi; }; then
    log "Cruise Control is already $word"
    return 0
  fi
  if { [[ "$on" == true ]] && ! listed; } || { [[ "$on" == false ]] && listed; }; then
    jq -e '.settled and .brokers_ready == 3' <<<"$o" >/dev/null \
      || die "the Kafka cluster isn't healthy, so it shouldn't be rolled now: $o"
    if [[ -z "$YES" ]]; then
      read -r -p "Switching Cruise Control $word restarts all three brokers, one after the other. Type $word to continue: " answer
      [[ "$answer" == "$word" ]] || die "aborted"
    fi
    kubectl -n argocd patch application "$APP" --type json -p "$patch" >/dev/null
  fi
  if ! jq -e --argjson on "$on" '.spec == $on' <<<"$(observe)" >/dev/null; then
    log "Syncing $APP"
    operation_ends 300 || die "an operation of $APP has been running for 5 minutes: see kubectl -n argocd get application $APP"
    kubectl -n argocd patch application "$APP" --type merge -p \
      '{"operation":{"initiatedBy":{"username":"cruise-control.sh"},"sync":{"prune":true,"syncOptions":["CreateNamespace=true","ServerSideApply=true"]}}}' >/dev/null
  fi
  log "Waiting for the Strimzi operator to roll the brokers (up to $((TIMEOUT / 60)) min)"
  deadline=$((SECONDS + TIMEOUT))
  while :; do
    o="$(observe 2>/dev/null)" || o='{}'
    if [[ "$o" != "$last" && "$o" != '{}' ]]; then
      jq -r '"    brokers Ready \(.brokers_ready)/3 · Kafka CR \(if .settled then "Ready" else "reconciling" end) · Cruise Control pod \(.pod)"' <<<"$o" >&2
      last="$o"
    fi
    reached "$on" <<<"$o" && break
    (( SECONDS < deadline )) || die "not $word after ${TIMEOUT}s. Look at: $0 status; kubectl -n $NS get pods,kafka; kubectl -n strimzi-system logs deploy/strimzi-cluster-operator. Running this again continues waiting."
    sleep 5
  done
  operation_ends 120 || true
}

cmd_on() {
  switch on true "[{\"op\":\"add\",\"path\":\"/spec/sources/0/kustomize\",\"value\":{\"components\":[\"$COMPONENT\"]}}]"
  log "Cruise Control is on. Its first proposals need about 5 minutes of metrics; until then a KafkaRebalance waits in PendingProposal."
}

cmd_off() {
  local rebalances
  rebalances="$(kubectl -n "$NS" get kafkarebalances -o name 2>/dev/null || true)"
  [[ -z "$rebalances" ]] || echo "Warning: nothing will handle these any more: $(tr '\n' ' ' <<<"$rebalances")" >&2
  switch off false '[{"op":"remove","path":"/spec/sources/0/kustomize"}]'
  # Cruise Control and its reporter created them; nobody else owns them.
  if grep -qE "^$TOPICS\$" <<<"$("$HERE/kafka-cli.sh" kafka-topics --list)"; then
    "$HERE/kafka-cli.sh" kafka-topics --delete --topic "$TOPICS" >/dev/null
    log "Deleted its topics (strimzi.cruisecontrol.*)"
  fi
  log "Cruise Control is off"
}

command -v kubectl >/dev/null 2>&1 || die "kubectl is required"
command -v jq >/dev/null 2>&1 || die "jq is required"
CMD="${1:-}"; YES=""
case "${2:-}" in "") ;; --yes|-y) YES=1 ;; *) die "unknown option $2" ;; esac
case "$CMD" in
  on|off|status)
    app >/dev/null 2>&1 || die "no Argo CD Application $APP in context '$(kubectl config current-context 2>/dev/null)': this switch is for the kind cluster."
    "cmd_$CMD" ;;
  ''|-h|--help) sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command '$CMD' (on, off, status)" ;;
esac
