# Repository Structure Overview

This repository follows an **environment‑first GitOps layout**, where each environment (`kind`, `dev`, `prod`, etc.) contains its own configuration for every platform component (Postgres, Kafka, External Secrets, KAgent, etc.). This structure is intentional and aligns with **canonical GitOps, Argo CD, and platform‑engineering best practices**.

---

## 📁 Top‑Level Layout

```
infrastructure/
  charts/
  images/
  environments/
    kind/
    dev/
    prod/
  releases/
```

Each directory serves a specific purpose in the GitOps workflow.

---

# 🌍 environments/  
### Environment‑First, Product‑Second

GitOps systems (Argo CD, Flux, Weave GitOps) deploy **clusters**, not individual products.  
Each cluster *is* an environment:

- `kind` → local development  
- `dev` → shared development cluster  
- `prod` → production cluster  

Every environment has its own:

- networking rules  
- storage classes  
- RBAC  
- secrets and secret backends  
- resource limits  
- image tags  
- cluster topology  
- compliance requirements  

These differences apply **across all products**, not inside a single product.  
Therefore, the environment must be the top‑level organizing unit.

---

## 📦 Why Products Repeat Inside Each Environment

Each product behaves differently depending on the environment.

Example: **Postgres**

- dev may use `local-path` storage  
- prod may use `gp3` or premium SSD  
- dev may allow open networking  
- prod may enforce strict NetworkPolicies  
- dev may use test databases  
- prod may use regulated databases  

Example: **External Secrets**

- dev may use a dev Vault backend  
- prod may use a production Vault namespace with different RBAC  

Example: **Kafka**

- dev may run a single broker  
- prod may run a multi‑broker HA cluster  

Because each environment needs its own configuration, **products must repeat inside each environment**.

This gives you:

- clean separation  
- safe upgrades  
- environment‑specific values  
- environment‑specific manifests  
- environment‑specific secrets  
- environment‑specific networking  
- environment‑specific storage  

---

## 📁 Example Environment Structure

```
infrastructure/
  environments/
    dev/
      postgres/
        operator-values.yaml
        cluster-values.yaml
        manifests/
          namespace.yaml
          networking.yaml
          storage.yaml
          external-secrets.yaml
      kafka/
        kafka-values.yaml
      kagent/
        kagent-values.yaml
      external-secrets/
        external-secrets-values.yaml
```

Each product folder contains:

- **values files** (Helm overrides for that environment)  
- **manifests** (raw Kubernetes resources that the chart does not own)  

---

# 🧩 charts/  
### Vendored Helm Charts

The `charts/` directory contains **full, unpacked Helm charts** for each product:

```
charts/
  cloudnative-pg-operator/
  cloudnative-pg-cluster/
  kafka/
  kagent/
  external-secrets/
```

Charts are vendored (not referenced remotely) to ensure:

- deterministic deployments  
- PR‑visible diffs  
- chart linting  
- chart validation  
- air‑gapped compatibility  
- reproducible GitOps workflows  

This is the canonical enterprise pattern.

---

# 🖼 images/  
### Image Metadata + Digest Tracking

Each product has its own folder under `images/`, containing an `images.yaml` file:

```
images/
  cloudnative-pg-operator/
    images.yaml
  cloudnative-pg-cluster/
    images.yaml
  kafka/
    images.yaml
  kagent/
    images.yaml
  external-secrets/
    images.yaml
```

Each `images.yaml` tracks:

- image name  
- role (operator, cluster, bootstrap, sidecar, etc.)  
- source registry  
- tag  
- digest (populated by CI after mirroring)  

This enables:

- deterministic GitOps deployments  
- safe upgrades  
- drift detection  
- air‑gapped compatibility  
- automated mirroring into GHCR  

---

# 🚀 releases/  
### Argo CD Application Manifests

The `releases/` directory contains Argo CD `Application` manifests for each environment/product pair:

```
releases/
  dev-postgres-operator.yaml
  dev-postgres-cluster.yaml
  kind-postgres-operator.yaml
  kind-postgres-cluster.yaml
  prod-postgres-operator.yaml
  prod-postgres-cluster.yaml
  registry.yaml
```

These files bind together:

- the vendored chart  
- the environment‑specific values  
- the environment‑specific manifests  
- the mirrored images  

This is the GitOps entry point for Argo CD.

---

# 🔐 Why Environment‑First Prevents Mistakes

Environment‑first structure prevents accidental cross‑environment contamination such as:

- applying prod StorageClass to dev  
- applying dev ExternalSecret to prod  
- applying dev NetworkPolicy to prod  
- applying prod RBAC to dev  

Each environment is isolated, and each product lives *inside* that isolation boundary.

---

# 📈 Scaling Cleanly

Adding a new product:

```
environments/dev/new-product/
```

Adding a new environment:

```
environments/perf/
```

No restructuring required.

This structure scales to:

- dozens of products  
- dozens of environments  
- multi‑cluster deployments  
- multi‑team ownership  

---

# ⭐ Summary

**Environment‑first structure is the canonical GitOps pattern.**  
It reflects how clusters are deployed, how configuration differs across environments, and how Argo CD reconciles state.

- Environments are the top‑level boundary.  
- Products repeat inside each environment.  
- Each environment has its own values, manifests, secrets, and overrides.  
- Charts and images are centralized and environment‑agnostic.  
- Releases bind everything together for Argo CD.

This structure is safe, scalable, and enterprise‑grade.

---
