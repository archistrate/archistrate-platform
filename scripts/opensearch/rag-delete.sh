#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Delete documents (chunks) from the RAG knowledge base.
#
# Deletes with _delete_by_query, so the index, its mapping and its default
# ingest pipeline (embeddings) stay in place for the next load. Counts first,
# and asks for confirmation unless --yes.
#
# Kafka keeps the messages: Data Prepper has already committed their offsets, so
# deleted chunks are NOT re-ingested unless you reset its consumer group
# (data-prepper-rag) or load the files again (scripts/opensearch/rag-load.sh).
#
# Usage:
#   scripts/opensearch/rag-delete.sh [options] (--source NAME | --document-id ID | --all)
#     -s, --source NAME        chunks whose `source` is NAME (as given to rag-load.sh -s)
#     -d, --document-id ID     chunks of one document (repeatable)
#     -a, --all                every chunk in INDEX (the index itself is kept)
#     -i, --index NAME         INDEX (default rag-platform; a pattern such as rag-* works)
#     -n, --dry-run            only count and show a sample of what would be deleted
#     -y, --yes                do not ask for confirmation
#   --source and --document-id combine (AND).
#
# Env: INDEX, OS_NAMESPACE=opensearch, OS_POD=opensearch-nodes-0,
#      OS_ADMIN_SECRET=opensearch-admin-credentials (break-glass admin, via
#      kubectl exec: OpenSearch :9200 is in-cluster only), KUBECONFIG honoured.
# Requires: kubectl, jq.
# ---------------------------------------------------------------------------
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^# Requires:/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

INDEX="${INDEX:-rag-platform}"; OS_NAMESPACE="${OS_NAMESPACE:-opensearch}"; OS_POD="${OS_POD:-opensearch-nodes-0}"
OS_ADMIN_SECRET="${OS_ADMIN_SECRET:-opensearch-admin-credentials}"
SOURCE=""; DOC_IDS=(); ALL=0; DRY_RUN=0; YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--source) SOURCE="$2"; shift 2 ;;
    -d|--document-id) DOC_IDS+=("$2"); shift 2 ;;
    -a|--all) ALL=1; shift ;;
    -i|--index) INDEX="$2"; shift 2 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "Unknown argument: $1"; usage ;;
  esac
done
if (( ALL )) && [[ -n "$SOURCE" || ${#DOC_IDS[@]} -gt 0 ]]; then echo "Error: --all cannot be combined with filters"; exit 2; fi
if (( ! ALL )) && [[ -z "$SOURCE" && ${#DOC_IDS[@]} -eq 0 ]]; then echo "Error: give --source, --document-id or --all"; usage; fi

for c in kubectl jq; do command -v "$c" >/dev/null 2>&1 || { echo "Error: $c is required."; exit 1; }; done
if [[ -z "${KUBECONFIG:-}" && -f "$HOME/.kube/config_kind" ]]; then export KUBECONFIG="$HOME/.kube/config_kind"; fi
U="$(kubectl -n "$OS_NAMESPACE" get secret "$OS_ADMIN_SECRET" -o jsonpath='{.data.username}' | base64 -d)"
P="$(kubectl -n "$OS_NAMESPACE" get secret "$OS_ADMIN_SECRET" -o jsonpath='{.data.password}' | base64 -d)"
os() { kubectl -n "$OS_NAMESPACE" exec -i "$OS_POD" -c opensearch -- curl -sk -u "$U:$P" -H 'Content-Type: application/json' "$@"; }

if (( ALL )); then
  QUERY='{"match_all":{}}'; WHAT="ALL chunks"
else
  QUERY="$(jq -cn --arg s "$SOURCE" --args '[
      (if $s != "" then {term: {source: $s}} else empty end),
      (if ($ARGS.positional | length) > 0 then {terms: {document_id: $ARGS.positional}} else empty end)
    ] | {bool: {filter: .}}' "${DOC_IDS[@]}")"
  WHAT="chunks matching${SOURCE:+ source=$SOURCE}${DOC_IDS[*]:+ document_id=${DOC_IDS[*]}}"
fi

resp="$(os "https://localhost:9200/$INDEX/_search" -d "$(jq -cn --argjson q "$QUERY" \
  '{size: 0, track_total_hits: true, query: $q, aggs: {docs: {terms: {field: "document_id", size: 20}}}}')")"
[[ "$(jq -r '.error // empty' <<<"$resp")" == "" ]] || { echo "Error: $(jq -c '.error.root_cause // .error' <<<"$resp")"; exit 1; }
COUNT="$(jq -r '.hits.total.value' <<<"$resp")"
echo "==> $INDEX: $COUNT $WHAT"
jq -r '.aggregations.docs.buckets[]? | "    \(.key): \(.doc_count) chunk(s)"' <<<"$resp"
(( COUNT > 0 )) || { echo "Nothing to delete."; exit 0; }
(( DRY_RUN )) && { echo "(dry run: nothing deleted)"; exit 0; }

if (( ! YES )); then
  read -r -p "Delete $COUNT chunk(s) from $INDEX? [y/N] " answer
  [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]] || { echo "Aborted."; exit 1; }
fi
result="$(os -X POST "https://localhost:9200/$INDEX/_delete_by_query?refresh=true&conflicts=proceed" \
  -d "$(jq -cn --argjson q "$QUERY" '{query: $q}')")"
[[ "$(jq -r '.error // empty' <<<"$result")" == "" ]] || { echo "Error: $(jq -c '.error.root_cause // .error' <<<"$result")"; exit 1; }
echo "==> Deleted $(jq -r '.deleted' <<<"$result") chunk(s) from $INDEX ($(jq -r '.failures | length' <<<"$result") failure(s))"
