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

1. **They overlap — don't run both against the same resource.** Both the script and ArgoCD can install the operator chart. If you go GitOps, let ArgoCD own the operator; use the script mainly for the pieces ArgoCD doesn't manage. Otherwise they can fight (helm-owned vs ArgoCD-owned).

2. **Some things are still bootstrap-only (not in ArgoCD):**
   - ArgoCD apps currently manage: the CloudNativePG operator chart and the AppProjects. (App-owned Postgres clusters are managed by each consuming app's own Application.)
   - **Not** managed by ArgoCD (the script/manual does these): the External Secrets **Operator** install, the GHCR **pull secret**, and the operator prereq (namespace + Argo CD RBAC).
   - So even in full GitOps, you still bootstrap ESO + pull secret + the operator prereq once (or add them as more ArgoCD apps later).

3. **ArgoCD itself is bootstrapped imperatively.** deploy-argo-cd.sh installs ArgoCD, then applies the kind AppProject + root app-of-apps. From that point ArgoCD takes over.

## Net answer
For kind: run the scripts to bootstrap (ArgoCD + ESO + pull secret + operator prereq), then — if you want GitOps — apply the root app once and ArgoCD continuously keeps the operator synced to git. If you're just hacking locally, you can skip ArgoCD entirely and use deploy-postgres.sh alone, re-running it to apply changes.

If you want, I can close the gap by adding ArgoCD apps for the ESO wiring + raw manifests so kind is **fully** GitOps-managed (only ESO operator + pull secret remain as true bootstrap).