# Step K.5c handoff: the platform's Spark renews its Polaris token (2026-12-23)

## What changed (platform `se3/K.5c-spark-token-renewal`)
* `token-exchange-enabled: "false"` for the `lakehouse` catalog in `spark-connect/server.yaml` and `argo-workflows/defaults.json`,
  for kind, dev and prod. Iceberg now renews with the client credentials instead of a token exchange.
* `scripts/spark/check-token-renewal.sh [submit|connect]`: one driver commits at 0, 6 and 11 minutes, on both paths (~25 min).
* `validate-helm.sh` section 4 fails if a file sets one property without the other. Docs: Spark README, UPGRADING.md.

## How it was verified (Mac)
* **Before** (config of `main`): the second commit failed at +6 min on both paths. Keycloak answered `Standard token exchange is
  not enabled for the requested client`; then the commit got `NotAuthorizedException`.
* **After:** commits at 0, +6 and +11 min succeed on both paths, each from one driver (token lifetime 300 s).
* `spark-platform-smoke` succeeds on the new defaults. Never more than one Spark application at a time; none left.
* `validate-helm.sh kind dev prod` passes. Its new section failed on exactly the six unfixed files.
* Every app is Synced/Healthy except the paused root, which is OutOfSync until the merge.

## Differences from the plan
* **Spark Connect isn't deployed on kind** (its element is commented out). The check starts a temporary server from the
  checkout's `server.yaml`, tests it over a port-forward, and removes it. The gateway in front of it isn't part of the check.
* Only `kind-spark-argo-workflows` had to track the branch: nothing else that kind deploys changed.

## Open issues
* **dev and prod aren't tested** (no cluster yet). Run the check after the first dev apply.
* **A deleted and recreated `spark-connect` loses its first attempts.** Spark refuses to start when the event log
  `eventlog_v2_spark-connect-<attempt>` exists. The operator restarts it with the next number after 30 s. Seen once; the cause is inferred (the driver's log was gone).

## Next action
**Owner:** merge the PR, then turn the root's sync back on. That moves `kind-spark-argo-workflows` to `main`. Expect every app
Synced/Healthy, and only then delete the branch:
`kubectl -n argocd patch app kind-applicationsets --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
