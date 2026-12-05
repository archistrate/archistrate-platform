#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Validate the vendored charts and every environment values file.
#
# For each postgres chart it runs:
#   - helm lint  <chart> -f <env values>
#   - helm template <chart> -f <env values>   (render must succeed)
# and validates that every *-values.yaml under infrastructure/environments/ is
# syntactically valid YAML.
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
  ["polaris"]="polaris/polaris-values.yaml"
  ["substrate-podcert"]="substrate/podcert-values.yaml"
  ["substrate-atelet"]="substrate/atelet-values.yaml"
  ["substrate"]="substrate/substrate-values.yaml"
  ["kube-prometheus-stack"]="monitoring/operator-values.yaml monitoring/stack-values.yaml"
  ["jaeger"]="jaeger/collector-values.yaml jaeger/query-values.yaml"
  ["rustfs"]="rustfs/rustfs-values.yaml"
  ["agentregistry"]="agentregistry/agentregistry-values.yaml"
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
if [[ "$rc" -eq 0 ]]; then echo "ALL CHECKS PASSED"; else echo "VALIDATION FAILURES (see above)"; fi
exit "$rc"
