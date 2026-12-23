#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# ClickHouse backups by hand: list, back up now, restore, and the restore drill.
# (Scheduled backups: CronJob clickhouse-backup. Runbook:
# platforms/clickhouse/README.md §10.)
#
# Each command runs as a Job in the cluster, made from that CronJob, so the S3
# key and the name of the collection never reach this machine.
#
# Usage:
#   scripts/clickhouse/restore.sh list [database]
#   scripts/clickhouse/restore.sh backup [database ...]      # now; default: all
#   scripts/clickhouse/restore.sh drill <database> [--fresh]
#       Restore into a scratch database, compare the row counts on every replica,
#       and drop it. --fresh makes a new backup first. The scratch copy needs as
#       much disk as the database.
#   scripts/clickhouse/restore.sh restore <database> [--backup NAME] [--as NEW_NAME]
#       Default: the newest backup, in place. In place works only while the
#       database is empty or doesn't exist; it never overwrites a table.
#   scripts/clickhouse/restore.sh restore --all              # after a lost cluster
#   scripts/clickhouse/restore.sh delete <database>
#       Delete the backups of a database that no longer exists.
# Env:
#   KUBECONFIG     honoured (default: kubectl's own)
#   JOB_TIMEOUT    seconds to wait for the Job (default 21600)
# Requires: kubectl, jq.
# ---------------------------------------------------------------------------
set -euo pipefail

NS=clickhouse
usage() { sed -n '/^# Usage:/,/^# Requires:/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
case "${1:-}" in
  list | backup) USER_SECRET=clickhouse-backup-user ;;
  # These need more than platform_backup may do.
  restore | drill | delete) USER_SECRET=clickhouse-platform-admin ;;
  *) usage ;;
esac
for cmd in kubectl jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Error: $cmd is required."; exit 2; }
done

JOB="clickhouse-$1-$(date +%s)"
kubectl -n "$NS" get cronjob clickhouse-backup -o json \
  | jq --arg job "$JOB" --arg secret "$USER_SECRET" '{
      apiVersion: "batch/v1", kind: "Job",
      metadata: {name: $job, namespace: .metadata.namespace, labels: .spec.jobTemplate.metadata.labels},
      spec: (.spec.jobTemplate.spec
        | .backoffLimit = 0 | .ttlSecondsAfterFinished = 86400
        | .template.spec.containers[0].args = $ARGS.positional
        | (.template.spec.containers[0].env[]
           | select(.name == "CLICKHOUSE_USER" or .name == "CLICKHOUSE_PASSWORD")
           | .valueFrom.secretKeyRef.name) = $secret)}' --args -- "$@" \
  | kubectl create -f - >/dev/null

echo "==> Job $NS/$JOB"
deadline=$((SECONDS + ${JOB_TIMEOUT:-21600}))
state() { kubectl -n "$NS" get job "$JOB" -o json | jq -r '[.status.conditions[]? | select(.status == "True") | .type] | join(" ")'; }
until kubectl -n "$NS" logs -f --request-timeout="$((deadline > SECONDS ? deadline - SECONDS : 1))s" "job/$JOB" 2>/dev/null; do
  # The pod hasn't started yet, or never will.
  [[ "$(state)" == *Failed* ]] && break
  ((SECONDS < deadline)) || break
  sleep 1
done
# The log stream can end early, so the Job's own condition decides. It comes a moment
# after the last log line.
grace=$((SECONDS + 30))
while ((SECONDS < deadline || SECONDS < grace)); do
  case "$(state)" in
    *Complete*) exit 0 ;;
    *Failed*) echo "Error: the Job failed."; exit 1 ;;
  esac
  sleep 2
done
echo "Error: the Job is still running after ${JOB_TIMEOUT:-21600}s: kubectl -n $NS logs -f job/$JOB"
exit 1
