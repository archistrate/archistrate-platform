# Step K.5b handoff: the spread, and batch against stream (build + verify, 2026-12-22)

## What changed (workloads `se3/K.5b-spread-reconcile`; platform: this plan and handoff only)
* **Build** (`74c6cdf`): third query in `spark/bars_stream.py` → Iceberg `trade_spreads`, each trade with its latest
  quote at or before it (★ ≤ 120 simulated s), over sliding windows (DESIGN §7.3); a per-batch ledger on S3;
  `reconcile.py` + `bars_batch.py`, verdict `equal`/`explained`/`unexplained`/`incomplete`; console
  `/api/lab/spark-reconcile` + panel; `CONSOLE_SPARK_MAX_CONCURRENT` 1.
* **Verify** (`ed9bdf3`, pins `bc44561`; DESIGN §7.3 "Found in the verify"):
  * **Restart left the stream deleted and unaudited** when the driver took longer than Envoy's 15 s route timeout to
    stop: axum drops the handler with the connection. The BFF now runs a restart to its end; its route and
    oauth2-proxy allow 150 s.
  * verify.sh's `rec()` ignored its jq filter: 4 of the 16 K.5b checks failed and a fifth asserted nothing.

## How it was verified (Mac, images `bc44561`)
* Fresh deploy 65 s → verify **153/153** (20 min) → teardown 106 s, zero leftovers, 143/143 Synced/Healthy.
* Clean window: 2,119 bars all equal, difference 0. S1 (10% late events, up to 600 s): 10,369 bars, difference
  71 = dropped 71, 61 bars explained, 0 unexplained (69 = 69 and 70 = 70 in the two earlier runs).
* Spread: 55,405 trades = the bars' trades, 99.4% with a quote, oldest quote 119.8 s, none after its trade.
* From the Lab area in a browser: date + checkpoint → Reconcile → its report (71 = 71).
* The build's watch list: executor peak 1,090 Mi of ≈ 1.4 GiB, no OOM; a run ends in `ResourceReleased`; Polaris
  `overwritePartitions` and the `spark` grants on `raw/` and `reports/` work.

## Open issues
* **The Mac mini sleeps** (`pmset`: `sleep 1`, maintenance sleep about every 48 s): the cluster freezes, new
  connections fail, KRaft moves its controller, brokers refuse logins once their cached JWKS key expires. Likely the
  cause of K.4b's open churn, clock and `Authentication failure` issues. Verified with `caffeinate -i -s` over SSH.
  Owner: `sudo pmset -c sleep 0` on the Mac makes it permanent. **Do it before K.6** (its timings, and K.6b's quorum).

## Next action
Owner: review and merge the K.5b PRs (workloads and platform); set the Mac's sleep. Then K.6a in a new session.
