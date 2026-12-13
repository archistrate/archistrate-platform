# 0001. Environment-first repository layout

* **Status:** Accepted (retroactive)
* **Date:** recorded 2026-12-13
* **Roadmap step:** 0.5

## Context
The platform deploys the same set of products (Postgres, Kafka, Keycloak, kagent, OpenSearch, …) to several
clusters: `kind` (local), `dev` and `prod` (EKS). Each cluster differs in ways that cut across every product: storage
classes, secret backends (local vaults vs. AWS Secrets Manager), registries (GHCR vs. ECR), networking, sizing and
identity. Argo CD reconciles a cluster, not a product.

Two layouts were possible:
* **Product-first** (`postgres/{kind,dev,prod}`): groups one product's variants together, but scatters a cluster's
  configuration across every product directory and makes a cross-environment mistake easy to miss in review.
* **Environment-first** (`environments/<env>/<product>`): one directory is one cluster's desired state.

## Decision
Use the environment-first layout under `infrastructure/`:
* `environments/<env>/` holds everything specific to one cluster: per-product values, raw manifests, prereq bundles
  and that environment's ApplicationSets.
* Environment-agnostic artifacts are centralized and shared: vendored `charts/`, `chart-patches/`, `images/`
  (`images.yaml` + Dockerfiles), chart-less `products/` bases, `registry.yaml` pins and the `bootstrap/` chart.
* `terraform/` owns the cloud substrate (VPC, EKS, IAM, ECR) and is never applied to kind. Argo CD owns everything
  inside the cluster, and the bootstrap chart is the handover point.

## Consequences
* A PR touching `environments/prod/` is visibly a prod change. Cross-environment contamination (prod storage in dev,
  dev secrets in prod) is hard to do by accident.
* Products repeat inside each environment, so a change that applies everywhere is edited once per environment.
  We accept that duplication for the explicit per-cluster diff.
* Adding an environment is adding a directory (copy `kind` or `dev`, then adjust). Adding a product is a directory
  per environment, plus its ApplicationSet ([0002](0002-static-applicationsets.md)).
* `prod` still has the legacy placeholder shape and has to be migrated to match `dev` before first use.

## References
* [infrastructure/FOLDERS.md](../../infrastructure/FOLDERS.md): the layout and its rationale.
* [infrastructure/ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md): how a product is laid out per environment.
* [infrastructure/terraform/README.md](../../infrastructure/terraform/README.md): the Terraform/Argo CD boundary.
