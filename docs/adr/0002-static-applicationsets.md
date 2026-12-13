# 0002. Deliver products with static ApplicationSets

* **Status:** Accepted (retroactive)
* **Date:** recorded 2026-12-13
* **Roadmap step:** 0.5

## Context
The platform first used Argo CD **app-of-apps**: one `Application` manifest per component under `releases/`, grouped
under root Applications, with AppProjects in `projects/`. As the product count grew (17 tiers and 141 Applications
on kind today), that tree became hard to review. Ordering across components was implicit, namespaces and controller
RBAC were created by imperative scripts, and turning a product off meant editing several files and roots.

The options were to keep app-of-apps, to use generated ApplicationSets (git or cluster generators that discover
products), or to use **static** ApplicationSets with explicit `list` generators.

## Decision
Deliver every product through **static ApplicationSets** (an app-of-applicationsets):
* One plain-YAML `ApplicationSet` per product tier in `environments/<env>/applicationsets/<env>-<product>.yaml`. Its
  `list` generator names each component explicitly. A `templatePatch` builds each Application's sources (a vendored
  chart plus `$values`, or a `manifests/` path).
* Ordering is explicit: a `RollingSync` strategy steps through sync waves. Each product ships a `manifests/prereq/`
  bundle (namespaces at wave `-3`, per-namespace controller RBAC at `-2`), and secrets come before workloads.
* The `infrastructure/bootstrap/` umbrella chart is the **one manual step**. It installs Argo CD, the AppProject, the
  single cluster-level controller grant, and a self-managed `<env>-applicationsets` root. The root reconciles the
  files matched by `applicationSets.include`/`exclude` in `environments/<env>/bootstrap/values.yaml`.
* App-of-apps is retired. The old tree stays under `deprecated/` for reference only.

## Consequences
* Turning a product on or off is a one-file diff (or one `include` entry). The PR shows the exact operational change.
* Namespaces and RBAC are GitOps, not script side effects, so a rebuild converges from Git alone. The only
  out-of-band inputs are real secrets and host configuration.
* No discovery magic: a new component is added to the list by hand. We accept that for reviewability.
* The include list comes from the bootstrap Helm release, so changing it needs a `deploy-argo-cd.sh` run, not just a
  merge.
* Progressive Syncs and Application health checks must stay enabled in the Argo CD config, because `RollingSync`
  depends on them.

## References
* [infrastructure/bootstrap/README.md](../../infrastructure/bootstrap/README.md): the chart and the ApplicationSet model.
* [infrastructure/ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md): onboarding a product on the ApplicationSet path.
* [scripts/bootstrap/deploy-argo-cd.sh](../../scripts/bootstrap/deploy-argo-cd.sh) and
  [scripts/argocd/deploy-applicationsets.sh](../../scripts/argocd/deploy-applicationsets.sh).
