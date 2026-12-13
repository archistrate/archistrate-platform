# AGENTS.md: guide for coding agents

Archistrate Platform is a GitOps-managed Kubernetes platform for autonomous agents: identity, data, messaging,
observability and agent runtimes. Argo CD delivers it from this repo to `kind` (local), `dev` and `prod` (EKS).
Read [README.md](README.md) for the overview. This file is the operating manual.

## Where things are

| Path | What |
|---|---|
| `infrastructure/environments/<env>/<product>/` | Per-environment values and `manifests/` (incl. `prereq/`) |
| `infrastructure/environments/<env>/applicationsets/` | One static ApplicationSet per product tier ([ADR 0002](docs/adr/0002-static-applicationsets.md)) |
| `infrastructure/bootstrap/` | The Argo CD bootstrap chart, the one manual step |
| `infrastructure/charts/`, `chart-patches/`, `registry.yaml` | Vendored charts, their local patches, and version pins ([ADR 0005](docs/adr/0005-vendored-charts-and-patch-policy.md)) |
| `infrastructure/images/<component>/images.yaml` | Image tags/digests; a `Dockerfile` beside it if the platform builds it |
| `infrastructure/products/` | Environment-agnostic raw manifests and kustomize bases |
| `infrastructure/terraform/` | AWS substrate for `dev`/`prod`; never applied to kind |
| `platforms/<product>/README.md` | Product design docs, decisions, runbooks |
| `scripts/` | `bootstrap/` (deploy), `staging/` (mirror, build, validate), `prereqs/` (CLI installers), `local/` |
| `kind/` | kind cluster config and scripts |
| `docs/adr/` | Architecture decision records |
| `docs/roadmap/PLAN.md` | The roadmap, with its step protocol and status tracker |
| `deprecated/` | Retired material, kept for reference. Don't build on it. |

## Rules

1. **Never commit, push or merge unless the user asks.** Work on a branch named `se3/<step-or-topic>-<slug>`. `main`
   only changes through a PR, and must pass the `ci-ok` check ([.github/rulesets/](.github/rulesets/README.md)).
2. **Never write a secret into the repo**, including TLS keys, tokens or kubeconfigs. Real secrets come from ESO or
   gitignored local vaults. Generated keys live outside the clone (`${XDG_STATE_HOME:-~/.local/state}/archistrate/`).
3. **Environment-first.** A change for one environment goes under that environment only
   ([ADR 0001](docs/adr/0001-environment-first-layout.md)). Say so explicitly when a change should be mirrored to
   `dev`/`prod`.
4. **Never hand-edit `infrastructure/charts/`.** Bump `registry.yaml`, run `scripts/staging/mirror-charts.sh <chart>`,
   and put local fixes in `chart-patches/<chart>/*.patch`.
5. **Images:** the tag in `images.yaml` and the image ref in the consuming values file move together.
6. **Identity:** a product owns its Keycloak client in its own manifests
   ([ADR 0004](docs/adr/0004-product-owned-keycloak-clients.md)). Agents reach MCP tools with actor JWTs
   ([ADR 0003](docs/adr/0003-actor-jwt-mcp-auth.md)). Any auth change updates
   [AUTH.md](infrastructure/AUTH.md), [IDENTITIES.md](infrastructure/IDENTITIES.md) and
   [platforms/keycloak/README.md](platforms/keycloak/README.md) in the same PR.
7. **Docs travel with the change.** Update the product's `platforms/<product>/README.md` and any playbook the change
   affects. A new architectural decision gets an ADR in `docs/adr/`.

## Playbooks (read the one that matches the task)

* Adding a product: [infrastructure/ADDING-A-PRODUCT.md](infrastructure/ADDING-A-PRODUCT.md)
* Upgrading a chart or image: [infrastructure/UPGRADING.md](infrastructure/UPGRADING.md)
* Auth patterns: [infrastructure/AUTH.md](infrastructure/AUTH.md). Users, clients and agents:
  [infrastructure/IDENTITIES.md](infrastructure/IDENTITIES.md)
* Layout rationale: [infrastructure/FOLDERS.md](infrastructure/FOLDERS.md)
* Roadmap work: run one step per session and follow [§0 of the plan](docs/roadmap/PLAN.md#0-how-to-use-this-plan-token-efficient-execution).
  Update its §8 tracker, and write `docs/roadmap/handoffs/<step>.md` for M/L steps.

## Validate before you hand back

```bash
scripts/staging/validate-helm.sh kind dev prod             # charts, values, environment manifests
terraform fmt -check -recursive infrastructure/terraform   # terraform changes (then `terraform validate` per root)
DRY_RUN=1 scripts/staging/build-images.sh <component>      # platform-built image changes
```

CI runs the same checks through [.github/workflows/ci.yml](.github/workflows/ci.yml).

## Live clusters

* `kind/scripts/use-cluster.sh local|remote|status` picks the kind cluster that `kubectl` targets. The remote kind host
  is an arm64 Mac mini, so images must be multi-arch.
* The live cluster auto-syncs `main`. Anything merged is deployed, so check a branch against a cluster first
  ([UPGRADING.md §E](infrastructure/UPGRADING.md#e-point-argo-cd-at-the-branch-kind)).
* Read-only inspection (`kubectl get/describe/logs`) is fine. Ask before you mutate cluster state, delete a cluster or
  run a deploy script.
