# Step C.0 handoff: ClickHouse product design (approved 2026-12-22)

## What changed (branch `se3/C.0-clickhouse-adr`)
* **[ADR 0009](../../adr/0009-clickhouse-product-design.md) (Accepted)**, plus its row in the ADR index.
* **Owner decisions:** the alpha operator is fine with Altinity as the fallback, and the product README must say so
  (C.1). The trailing slash is fine, and must be noted where it is set (C.4). The build follows ADDING-A-PRODUCT.md;
  decision 15 maps its checklist to C.1–C.4.
* **PLAN.md:** Phase C aligned with the ADR (watch list, ports, credentials, done-when checks), D51–D53, D56, D57, §8.

## What the plan had wrong
* Web identity can't work with RustFS: ClickHouse's SDK always calls `sts.<region>.amazonaws.com`. → static
  keys on kind.
* Polaris does vend credentials on kind.
* 26.8 LTS fails every Iceberg read through a catalog that returns `s3.endpoint` (ClickHouse/ClickHouse#136141; fixed
  only in 26.11+). → trailing slash on Polaris's `endpoint`, or `vended_credentials = 0`.
* `tls.required` leaves 9001, 9002 and 9009 in plaintext. → 9009 moves to HTTPS; NetworkPolicy for the other two.
* The kind host maps neither 8443 nor 9440. → both client routes on 443.
* Grafana OSS has no data source permissions. → a separate Grafana organization.

## How it was verified
* Operator v0.0.9 and ClickHouse 26.8.73.10 source, then a throwaway local kind cluster (deleted). The ADR's
  Verification table has the results, and its "Not tested yet" list assigns the rest to C.1–C.4.
* Mac cluster, read-only: 29.0 of 39.1 GiB used with the lab down; 143/143 Synced/Healthy.

## Open issues
* Watch ClickHouse/ClickHouse for a 26.8 backport of #136149 (none on 2026-12-22); then drop the workaround.
* The spike ran on amd64 with RustFS over HTTP and Polaris's own tokens, not Keycloak's.

## Next action
Merge the PR, then start C.1 in a new session, on a new branch from `main`.
