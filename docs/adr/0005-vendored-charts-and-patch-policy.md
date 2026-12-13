# 0005. Vendor Helm charts; local fixes only as patches

* **Status:** Accepted (retroactive)
* **Date:** recorded 2026-12-13
* **Roadmap step:** 0.5

## Context
Argo CD can install charts straight from upstream Helm or OCI repositories. That makes deployments depend on remote
availability and on upstream republishing a tag. It also hides the rendered change from review, because a version
bump is a one-line diff with no visible effect. Several upstream charts also need local fixes (kagent, the Spark
operator, Agent Substrate, Jaeger). Editing a vendored copy in place loses those fixes silently on the next upgrade.

## Decision
* **Vendor every chart**, unpacked, under `infrastructure/charts/<chart>/`. Pins (upstream repo and version) live
  in `infrastructure/registry.yaml`, the single source of truth for `scripts/staging/mirror-charts.sh` and its CI
  workflow. Argo CD renders from the vendored copy plus per-environment `$values`.
* **Never hand-edit a vendored chart.** Each required local fix is a patch in
  `infrastructure/chart-patches/<chart>/*.patch`. `mirror-charts.sh` re-applies the patches after every vendor run,
  and fails that chart if a patch no longer applies. You then rebase the patch, or drop it if upstream fixed the issue.
* Images follow the same idea: each one is tracked per product in `infrastructure/images/<component>/images.yaml`
  (tag plus digest) and mirrored to GHCR (or built there from a `Dockerfile` when it has a `build:` block). The tag
  in `images.yaml` and the image ref in the consuming values file always change together.
* Chart upgrades follow the canonical process in UPGRADING.md: bump the pin, vendor, review the diff (CRDs
  especially), validate with `scripts/staging/validate-helm.sh`, then ship.

## Consequences
* Deployments are deterministic and work without upstream access. Every chart upgrade is a reviewable diff.
* Local fixes are explicit, re-applied automatically, and break loudly when upstream drifts.
* The repo is larger, and upgrades produce big diffs. We accept that for reviewability.
* Some charts are pinned in two places (e.g. Argo CD in `registry.yaml` and the bootstrap chart's dependency). Both
  must move together.
* Operators with no Helm chart are vendored as raw manifests under `infrastructure/products/` under the same
  never-hand-edit rule.

## References
* [infrastructure/FOLDERS.md](../../infrastructure/FOLDERS.md) (`charts/`, `images/`, `registry.yaml`).
* [infrastructure/UPGRADING.md](../../infrastructure/UPGRADING.md): chart and image tracks, special cases.
* [scripts/staging/mirror-charts.sh](../../scripts/staging/mirror-charts.sh), [infrastructure/chart-patches/](../../infrastructure/chart-patches).
