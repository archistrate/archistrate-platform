# ArgoCD vs Helm: Pick one but not both

## The two delivery paths

**Imperative scripts (`scripts/manual/*.sh`, `kind/scripts/*.sh`, `scripts/argocd/*.sh`)** — best for kind/local:
- Direct `helm upgrade --install` + `kubectl apply`. Fast, no ArgoCD needed.
- Great for iterating locally and for the **one-time bootstrap** of things ArgoCD can't do for itself.
- Stateless: they don't watch anything. You re-run them to push a change.

**ArgoCD (GitOps)** — the continuous reconciler:
- Apply the root once (`kubectl apply -f infrastructure/releases/kind.yaml`, or `argocd-sync.sh kind`), and it keeps everything matching git:
  - `automated.selfHeal: true` → reverts manual drift back to git.
  - `automated.prune: true` → deletes resources you removed from git.
  - auto-sync → new git commits roll out automatically.

So: **script to stand it up / bootstrap → ArgoCD to keep it synced.**

## Important nuances for this repo

1. **They overlap — don't run both against the same resource.** Both the script and ArgoCD can install the operator + cluster charts. If you go GitOps, let ArgoCD own the operator/migrations/cluster; use the script mainly for the pieces ArgoCD doesn't manage. Otherwise they can fight (helm-owned vs ArgoCD-owned).

2. **Some things are still bootstrap-only (not in ArgoCD):**
   - ArgoCD apps currently manage: operator chart, `postgres-migrations` ConfigMap (kustomize), cluster chart, and the AppProjects.
   - **Not** managed by ArgoCD (the script/manual does these): the External Secrets **Operator** install, the GHCR **pull secret**, the raw `namespace`/`external-secrets`/`storage`/`networking` manifests, and (kind) the `docker exec … mkdir` for local PV dirs.
   - So even in full GitOps, you still bootstrap ESO + pull secret + those raw manifests once (or add them as more ArgoCD apps later).

3. **ArgoCD itself is bootstrapped imperatively.** deploy-argo-cd.sh installs ArgoCD, then applies the kind AppProject + root app-of-apps. From that point ArgoCD takes over.

4. **Migrations are a one-time bootstrap, not continuous.** ArgoCD keeps the `postgres-migrations` ConfigMap synced, but `postInitApplicationSQLRefs` only runs at **first `initdb`**. Editing the SQL later won't re-run it — ArgoCD just updates the ConfigMap. Ongoing schema changes need a migration runner (see MIGRATIONS.md), not ArgoCD.

## Net answer
For kind: run the scripts to bootstrap (ArgoCD + ESO + pull secret + raw manifests), then — if you want GitOps — apply the root app once and ArgoCD continuously keeps the operator/migrations/cluster synced to git. If you're just hacking locally, you can skip ArgoCD entirely and use deploy-postgres.sh alone, re-running it to apply changes.

If you want, I can close the gap by adding ArgoCD apps for the ESO wiring + raw manifests so kind is **fully** GitOps-managed (only ESO operator + pull secret remain as true bootstrap).