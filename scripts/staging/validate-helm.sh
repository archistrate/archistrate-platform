#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Validate the vendored charts and every environment values file.
#
# For each postgres chart it runs:
#   - helm lint  <chart> -f <env values>
#   - helm template <chart> -f <env values>   (render must succeed)
# and validates that every *-values.yaml under infrastructure/environments/ is
# syntactically valid YAML. The custom resources rendered by operator companion
# charts (CR_CHARTS) are then checked against the CRDs of the operator chart
# vendored next to them, with unknown fields rejected (needs kubeconform + jq;
# skipped with a notice when they are missing, an error in CI). Last, every Iceberg
# REST catalog has to renew its token in a way Keycloak accepts.
#
# This is the same check the helm-validate GitHub workflow runs, so you can
# reproduce CI locally.
#
# Usage:
#   scripts/staging/validate-helm.sh [env ...]      # default: kind dev prod
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CHARTS="$REPO_ROOT/infrastructure/charts"
ENVS="$REPO_ROOT/infrastructure/environments"

command -v helm >/dev/null 2>&1 || { echo "Error: helm is required."; exit 1; }
command -v yq   >/dev/null 2>&1 || { echo "Error: yq is required.";   exit 1; }

environments=("$@"); [[ ${#environments[@]} -eq 0 ]] && environments=(kind dev prod)

# chart dir : one or more values paths (space-separated, relative to
# infrastructure/environments/<env>/). A chart may be rendered with several
# per-product values files (e.g. cloudnative-pg-cluster backs the app-owned
# databases such as the dedicated keycloak database).
declare -A CHART_VALUES=(
  ["cloudnative-pg-operator"]="postgres/operator-values.yaml"
  ["plugin-barman-cloud"]="postgres/barman-cloud-values.yaml"
  ["cloudnative-pg-cluster"]="keycloak/db-cluster-values.yaml polaris/db-cluster-values.yaml kagent/db-cluster-values.yaml substrate/db-cluster-values.yaml monitoring/db-cluster-values.yaml agentregistry/db-cluster-values.yaml"
  ["external-secrets"]="external-secrets/operator-values.yaml"
  ["argo-cd"]="argo-cd/server-values.yaml"
  ["strimzi-kafka-operator"]="kafka/values.yaml"
  ["kagent"]="kagent/values.yaml"
  ["argo-workflows"]="argo-workflows/argo-workflows-values.yaml"
  ["argo-events"]="argo-workflows/argo-events-values.yaml"
  ["agentgateway"]="agentgateway/values.yaml"
  ["cert-manager"]="cert-manager/cert-manager-values.yaml"
  ["trust-manager"]="cert-manager/trust-manager-values.yaml"
  ["opensearch-operator"]="opensearch/operator-values.yaml"
  ["opensearch-cluster"]="opensearch/cluster-values.yaml"
  ["spark-kubernetes-operator"]="spark/operator-values.yaml"
  ["clickhouse-operator"]="clickhouse/operator-values.yaml"
  ["clickhouse-cluster"]="clickhouse/keeper-values.yaml clickhouse/cluster-values.yaml"
  ["polaris"]="polaris/polaris-values.yaml"
  ["substrate-podcert"]="substrate/podcert-values.yaml"
  ["substrate-atelet"]="substrate/atelet-values.yaml"
  ["substrate"]="substrate/substrate-values.yaml"
  ["kube-prometheus-stack"]="monitoring/operator-values.yaml monitoring/stack-values.yaml"
  ["jaeger"]="jaeger/collector-values.yaml jaeger/query-values.yaml"
  ["rustfs"]="rustfs/rustfs-values.yaml"
  ["agentregistry"]="agentregistry/agentregistry-values.yaml"
)

# Companion chart that renders only custom resources -> the operator chart with
# their CRDs. Values come from CHART_VALUES; until an environment has values,
# the chart's own defaults are checked (they catch charts of two versions).
declare -A CR_CHARTS=(
  ["clickhouse-cluster"]="clickhouse-operator"
)

rc=0

echo "=== 1) YAML validity of all environment values files ==="
while IFS= read -r f; do
  if yq -e '.' "$f" >/dev/null 2>&1; then
    echo "  ok   ${f#$REPO_ROOT/}"
  else
    echo "  FAIL ${f#$REPO_ROOT/}"; rc=1
  fi
done < <(find "$ENVS" -name '*values.yaml' | sort)

echo
echo "=== 2) helm lint + template per chart/env ==="
for chart in "${!CHART_VALUES[@]}"; do
  cdir="$CHARTS/$chart"
  [[ -f "$cdir/Chart.yaml" ]] || { echo "  skip $chart (not vendored)"; continue; }
  for env in "${environments[@]}"; do
    for vrel in ${CHART_VALUES[$chart]}; do
    vfile="$ENVS/$env/${vrel}"
    [[ -f "$vfile" ]] || { echo "  skip $chart/$env (no values: $vrel)"; continue; }

    echo "--- $chart [$env] ($vrel) ---"
    if helm lint "$cdir" -f "$vfile" >/tmp/lint.$$ 2>&1; then
      echo "  lint     ok"
    else
      echo "  lint     FAIL"; sed 's/^/    /' /tmp/lint.$$; rc=1
    fi
    if helm template rel "$cdir" -f "$vfile" >/tmp/tmpl.$$ 2>&1; then
      echo "  template ok ($(grep -c '^kind:' /tmp/tmpl.$$) objects)"
    else
      echo "  template FAIL"; sed 's/^/    /' /tmp/tmpl.$$; rc=1
    fi
    rm -f /tmp/lint.$$ /tmp/tmpl.$$
    done
  done
done

echo
echo "=== 3) custom resources vs the vendored CRD schemas ==="
# A CRD prunes or rejects unknown fields only on a cluster; closing every object
# (additionalProperties: false) finds a misspelled field offline.
crd_schemas() { # <operator chart dir> <out dir>
  local crds name schema
  crds="$(helm template rel "$1" --include-crds | yq -o=json -I=0 'select(.kind == "CustomResourceDefinition")')"
  while IFS=$'\t' read -r name schema; do
    printf '%s' "$schema" >"$2/$name.json"
  done < <(jq -r '
    .spec as $s | $s.versions[]
    | [($s.group + "_" + ($s.names.kind | ascii_downcase) + "_" + .name),
       (.schema.openAPIV3Schema
        | walk(if type == "object" and (.properties | type) == "object"
                  and (has("additionalProperties") | not)
                  and .["x-kubernetes-preserve-unknown-fields"] != true
               then .additionalProperties = false else . end)
        | tojson)]
    | join("\t")' <<<"$crds")
}
if ! command -v kubeconform >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  if [[ -n "${CI:-}" ]]; then echo "  FAIL kubeconform and jq are required in CI"; rc=1
  else echo "  skip (install kubeconform and jq to run this check)"; fi
else
  for chart in "${!CR_CHARTS[@]}"; do
    schemas="$(mktemp -d)"
    crd_schemas "$CHARTS/${CR_CHARTS[$chart]}" "$schemas"
    for env in "${environments[@]}"; do
      vfiles=()
      for vrel in ${CHART_VALUES[$chart]:-}; do
        [[ -f "$ENVS/$env/$vrel" ]] && vfiles+=("$ENVS/$env/$vrel")
      done
      [[ ${#vfiles[@]} -gt 0 ]] || vfiles=("$CHARTS/$chart/values.yaml")
      for vfile in "${vfiles[@]}"; do
        if out="$(helm template rel "$CHARTS/$chart" -f "$vfile" \
            | kubeconform -strict -summary -schema-location \
              "$schemas/{{.Group}}_{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" 2>&1)"; then
          echo "  ok   $chart [$env] (${vfile#$REPO_ROOT/infrastructure/})"
        else
          echo "  FAIL $chart [$env] (${vfile#$REPO_ROOT/infrastructure/})"; sed 's/^/    /' <<<"$out"; rc=1
        fi
      done
    done
    rm -rf "$schemas"
  done
fi

echo
echo "=== 4) Iceberg REST catalogs: how they renew their token ==="
# token-refresh-enabled alone renews by token exchange, which Keycloak refuses:
# jobs die once their first token expires (platforms/spark/README.md). Each catalog
# that sets it also needs token-exchange-enabled=false, in the same file.
catalogs_with() { # <property> <value regex> <file>
  { grep -oE "^[[:space:]]*\"?spark\.sql\.catalog\.[^.\"[:space:]]+\.$1\"?:[[:space:]]*\"?($2)\"?[[:space:],]*(#.*)?$" "$3" || true; } \
    | sed -E 's/.*spark\.sql\.catalog\.([^.]+)\..*/\1/' | sort -u
}
for env in "${environments[@]}"; do
  while IFS= read -r f; do
    refresh="$(catalogs_with token-refresh-enabled '.*' "$f")"
    no_exchange="$(catalogs_with token-exchange-enabled false "$f")"
    if [[ "$refresh" == "$no_exchange" ]]; then
      echo "  ok   ${f#$REPO_ROOT/}"
    else
      echo "  FAIL ${f#$REPO_ROOT/}: set token-refresh-enabled and token-exchange-enabled=false together"; rc=1
    fi
  done < <(grep -rlE '^[^#]*token-(refresh|exchange)-enabled' "$ENVS/$env" | sort)
done

echo
if [[ "$rc" -eq 0 ]]; then echo "ALL CHECKS PASSED"; else echo "VALIDATION FAILURES (see above)"; fi
exit "$rc"
