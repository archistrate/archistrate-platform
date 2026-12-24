# 0007. License the platform under Apache-2.0; keep the name and future product code under the owner's control

* **Status:** Accepted
* **Date:** 2026-12-19
* **Roadmap step:** 0.8a

## Context
The repository goes public in Step 0.8c. Its `LICENSE` (Apache-2.0) was inherited from the original `devenv` repo and
never chosen on purpose. Whatever license the first public commit carries stays attached to that code forever: a
later relicense applies only to new versions. The repository has been private so far, so nothing is locked in yet.

What the repository is: about 90% integration of other projects (vendored Helm charts, values, ApplicationSets,
bootstrap scripts, mirrored images) and about 10% original glue (scripts, the bootstrap chart, Spark jobs, docs). Its
value is as a portfolio piece and a reference platform, not as a product moat.

Goals, in priority order:
1. **Portfolio:** anyone can read, run and reuse it without legal friction.
2. **Upstream contributions** (Step 11.3): patches flow to kagent, agentgateway, Substrate and others, which are all
   Apache-2.0.
3. **Keep the product options of Step 11.4 open:** an open-source core plus a commercial edition, a SaaS, or a
   closed product. The product is not defined yet.

The options:

| License | Portfolio | Upstream fit | Product options | Notes |
|---|---|---|---|---|
| **Apache-2.0** | best: the CNCF default | same license as every upstream | open-core and SaaS stay open; anyone may also run it as a service | explicit patent grant; NOTICE mechanism |
| MIT | good | compatible | same as Apache-2.0 | no patent grant, no NOTICE handling |
| MPL-2.0 | good | compatible (file-level copyleft) | open-core works; changes to our files must be shared | rare in the Kubernetes ecosystem |
| AGPL-3.0 (+ CLA) | some companies ban it | upstreams cannot take our patches back | strong: deters SaaS clones; the owner can dual-license | needs a CLA for outside contributions to keep dual-licensing |
| BSL / ELv2 / FSL | "source available", not open source | upstreams cannot take our code | strongest control | weak portfolio signal; FSL turns into Apache-2.0 after 2 years |

Two facts shape the choice more than the table does:
* **Product freedom comes from owning the copyright, not from the license.** As the sole copyright holder the owner
  can license any *future* code differently (a commercial edition, a source-available product, a dual license). Only
  already-published versions stay Apache-2.0. Outside contributions are the only thing that can dilute that
  ownership.
* **A copyright license grants no trademark rights.** Apache-2.0 §6 says so explicitly. The "Archistrate" name, the
  `archistrate.*` domains and the GitHub org are protected by trademark use (and, if filed, registration), not by
  the code license. Public, dated use of the name in this repository strengthens the owner's priority evidence.

## Decision
* **`archistrate-platform`: Apache-2.0** for all code and configuration, including docs inside this repository.
  Copyright: Steven Englehardt. Kept as a single license so no file is ambiguous; a separate docs site may use
  CC-BY-4.0 later.
* **`archistrate-workloads` and future product repositories** (e.g. Archistrate workflows): **decided separately**,
  when each repository is created (E.0 for workloads: Apache-2.0 + DCO, decided 2026-12-19 in
  [archistrate-workloads ADR 0001](https://github.com/archistrate/archistrate-workloads/blob/main/docs/adr/0001-license.md)).
  This repository's license does not bind them. Differentiating
  product code is kept out of this repository until its license is chosen.
* **Contributions: DCO** (`Signed-off-by:`), inbound = outbound Apache-2.0. Because Apache-2.0 contributions may be
  included in closed or differently licensed products, no CLA is needed while this repository stays Apache-2.0. A
  CLA becomes necessary only for a repository under a copyleft or source-available license that the owner wants to
  dual-license.
* **Trademark policy** (withdrawn 2026-12-24, see "Amendment"): `TRADEMARKS.md` reserves "Archistrate" and the logo. Forks and redistributions keep the
  license but must not use the name for their own products or imply endorsement.
* **Third-party notices:** a top-level `NOTICE` and `THIRD_PARTY_NOTICES.md` list everything this repository
  redistributes (vendored charts, chart patches, vendored manifests, mirrored and platform-built images) and its
  license. Vendored chart directories keep their upstream `LICENSE`/`NOTICE` files unchanged.

## Consequences
* Anyone, including a competitor, may run, modify and sell services based on the published platform code. This is
  accepted: the moat is the name, the product code that is not in this repository, and execution.
* Upstream projects can take our chart patches and fixes without license friction.
* Chart patches (`infrastructure/chart-patches/`) are the "prominent notice" of modification that Apache-2.0 §4(b)
  requires for the vendored charts they change. Keep every local change as a patch (ADR 0005).
* Mirrored images are redistributed unmodified. Most are Apache-2.0 or MIT. **Grafana (AGPL-3.0)** and the GPL
  parts of base OS layers (BusyBox in Alpine, Debian packages) are conveyed unmodified, with the upstream source at
  the same tag as the corresponding source. If we ever patch or rebuild an AGPL/GPL component, we must publish
  its source ourselves.
* **`kagent/claude-harness` bundles the proprietary Claude Code CLI.** Its GHCR mirror stays private, and a public
  quickstart pulls it from upstream (`ghcr.io/kagent-dev`) instead. Any future image that contains non-open-source software gets the same treatment.
* Every new vendored chart, manifest or mirrored image adds a row to `THIRD_PARTY_NOTICES.md`. If it is not
  Apache-2.0/MIT/BSD-compatible, the change needs an explicit review.
* The owner should consider a USPTO trademark filing for "Archistrate" (class 9 downloadable software, class 42
  SaaS). This is outside the repository, and this ADR does not depend on it.

## Amendment (2026-12-24): no trademark policy for now
The owner makes the repositories public without a trademark filing. `TRADEMARKS.md` and the trademark lines in `NOTICE`
and the READMEs are removed, and an open PR keeps them for later. Apache-2.0 §6 still grants no rights to the name.

## References
* `LICENSE`, `NOTICE`, `THIRD_PARTY_NOTICES.md`, `CONTRIBUTING.md`, README "License"
* [ADR 0005](0005-vendored-charts-and-patch-policy.md) (vendored charts and the patch policy)
* Roadmap Step 0.8a/0.8c, D18, Step 11.4
