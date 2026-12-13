# Copilot instructions

Follow [AGENTS.md](../AGENTS.md) at the repo root. It is the full guide: repo map, rules, playbooks and validation.
The rules you must never break:

* Don't commit, push or merge unless asked. Work on `se3/<step-or-topic>-<slug>` branches. `main` changes only through
  a PR that passes `ci-ok`.
* Never write secrets, keys or kubeconfigs into the repo.
* Keep changes environment-first (`infrastructure/environments/<env>/…`). Never hand-edit `infrastructure/charts/`;
  use `registry.yaml` + `mirror-charts.sh` + `chart-patches/`.
* Change an image tag in `images.yaml` and its values ref together.
* Update the affected docs (`platforms/<product>/README.md`, AUTH.md, IDENTITIES.md, playbooks) in the same change.
  Record new architectural decisions as ADRs in `docs/adr/`.
* Validate with `scripts/staging/validate-helm.sh kind dev prod` (plus `terraform fmt`/`validate` for Terraform).
* For roadmap steps, follow `docs/roadmap/PLAN.md` §0: one step per session; update the §8 tracker and the handoff.
