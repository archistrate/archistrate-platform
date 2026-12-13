# Embedded-identifier inventory (Step 0.1)

Produced 2026-12-12 from `main` @ `d70ae53` with `git grep` (tracked files, excluding `docs/roadmap/` and `helm/`).
Consumed by Step 0.3 (identifier migration). Counts are hits / files. Re-run the commands at the bottom
to refresh them.

## 1. Git repo URL: `github.com/senglehardt/devenv` (449 / 87)

| Where | Files | Kind |
|---|---|---|
| `infrastructure/environments/{kind,dev,prod}/applicationsets/` | 16 / 15 / 15 | Argo CD `repoURL` (live selectors) |
| `infrastructure/bootstrap/values.yaml` | 1 | bootstrap chart `repoURL` |
| `infrastructure/images/{opensearch,opensearch-mcp-server,spark,substrate}/Dockerfile` | 4 | OCI `image.source` label |
| `infrastructure/ADDING-A-PRODUCT.md`, `platforms/opensearch/` | 2 | docs |
| `scripts/configure-mac.sh` | 1 | clone URL (moves to devenv; keep pointing at devenv) |
| `deprecated/` (app_of_apps 29, projects 3, `kind/argo-cd/manifests` 1) | 33 | legacy, so a low-risk bulk rewrite |
| git remote `origin` | — | `git@github.com:senglehardt/devenv.git` |

The live cluster also has an Argo CD repository credential for this URL (`deprecated/kind/argo-cd/manifests/repo-credential-eso.yaml`
names it `repo-devenv` / `argocd-repo-devenv`; check the current secret name in the `argocd` namespace).

## 2. Container registry: `ghcr.io/senglehardt` (84 / 54) and split `repository: senglehardt/images…` (23 / 12)

* `infrastructure/registry.yaml` is the single mirror-target definition (build/mirror CI).
* kind values: `infrastructure/environments/kind/*`, covering agentgateway, agentregistry, argo-workflows, bootstrap,
  cert-manager, external-secrets, jaeger, kafka, kagent, keycloak, monitoring, opensearch, polaris, postgres,
  rustfs, spark and substrate. Some charts split `registry: ghcr.io` + `repository: senglehardt/images/...` (agentregistry,
  argo-workflows, jaeger, kafka, kagent oauth2-proxy, monitoring, postgres barman-cloud, substrate), so a grep for
  `ghcr.io/senglehardt` alone **misses 23 lines**. Grep for `senglehardt/images` too.
* Scripts: `scripts/bootstrap/cnpg-backups.sh`, `scripts/opensearch/rag-load.sh`, `scripts/staging/vendor-keycloak-operator.sh`.
* Docs: `infrastructure/{ADDING-A-PRODUCT,UPGRADING}.md`, `infrastructure/environments/{dev,prod}/README.md`,
  `infrastructure/products/keycloak/`, `platforms/{kagent,rustfs,substrate}/`.
* GHCR packages are owned by the user account and **don't move** with a repo transfer. The org needs its own
  packages (re-push or mirror) plus pull-secret / visibility settings before the values flip.

## 3. Label/annotation keys: `platform.devenv/*` (78 / 51)

| Key | Hits |
|---|---|
| `platform.devenv/trust-bundle` | 39 |
| `platform.devenv/substrate-trust-bundle` | 25 |
| `platform.devenv/service-account-realm-roles` | 13 |
| `platform.devenv/managed-by` | 2 |

These are live selectors: trust-manager Bundle namespace selectors and the Keycloak realm-role sync
(`scripts/bootstrap/sync-keycloak-realm.sh`, `scripts/local/identities.example.sh`). They span
`environments/{kind,dev,prod}/*` and `platforms/*` and `infrastructure/{ADDING-A-PRODUCT,AUTH,IDENTITIES}.md`.
They must be renamed atomically with a full kind rebuild (PLAN §7 risk, Step 0.3b).

## 4. Environment naming: `devenv-<env>` and `devenv` (514 / 184 for `devenv-(kind|dev|prod)`)

| Family | Examples | Where |
|---|---|---|
| Terraform roots | `name_prefix = "devenv-{dev,prod}"`, tag `Project = "devenv"`, state `devenv-terraform-state` / `devenv-terraform-locks` | `infrastructure/terraform/environments/{dev,prod}/{main,backend}.tf`, `global/remote-state/variables.tf` |
| ECR repos | `111122223333.dkr.ecr…/devenv-{dev,prod}/<image>`, `repository: "devenv-{dev,prod}[/…]"` | `environments/{dev,prod}/*` values |
| AWS Secrets Manager | `devenv-<env>/<product>` | dev/prod ExternalSecrets, `scripts/bootstrap/deploy-*.sh` (echo hints), AUTH/IDENTITIES/ADDING-A-PRODUCT, `terraform/TODO.md` |
| S3 / GCS buckets | `devenv-<env>-{spark-lakehouse,substrate-snapshots,opensearch-snapshots,argo-workflows-artifacts,substrate-assets,keycloak-wal-archive}` | dev/prod values; kind comments |
| IAM / SNS | `role/devenv-<env>-polaris-lakehouse-catalog`, `devenv-<env>-alerts`, `devenv-<env>-alertmanager`, `devenv-<env>-spark-history`, `devenv-dev-external-secrets` | dev/prod values, AUTH.md |
| EKS cluster | `devenv-<env>` | `terraform/TODO.md` |
| PKI | `commonName: devenv-{kind,dev,prod}-platform-internal-ca`, `organizations: ["devenv"]` | `environments/*/cert-manager/manifests/pki/platform-pki.yaml` |
| Metadata strings | `"managed_by": "opensearch-config Job (devenv GitOps)"`, Dockerfile descriptions `(devenv platform build)` | opensearch config files (×3 envs), `infrastructure/images/*/Dockerfile` |
| kind workstation | `devenv-kind` hosts block, `WIN_HOSTS_W.devenv.bak` | `kind/scripts/use-cluster.sh` |
| Prose | "lives in `devenv`" | `infrastructure/products/postgres/deprecated/migrations/MIGRATIONS.md:22-23`, `kind/scripts/deploy-kind{,-argocd}.sh` comments (`devenv/local_mount`) |

No dev/prod cloud resources exist yet (Phase D), so the cloud names are renamed in Git only. The kind names change
with the rebuild.

## 5. Local filesystem paths

| Reference | Where | Note |
|---|---|---|
| `~/repos/devenv` | `scripts/configure-mac.sh:28` | moves to devenv (still correct there) |
| `../../../devenv{,/dotfiles/.vscode,/python/.venv}` | `dotfiles/.vscode/steve.code-workspace:5,9,13` | moves to devenv; add the platform repo folder |
| `/home/steve/...` (rust-analyzer, KUBECONFIG, XDG) | `dotfiles/.vscode/steve.code-workspace:103-113` | personal, moves with dotfiles |
| `/Users/…/repos` | `docker/README.md:22` | personal, moves |
| Repo-relative `$DEVENV_DIR` / `../../local_mount` | `kind/scripts/deploy-kgateway.sh:27`, `deploy-kind{,-argocd}.sh:37-39` | relative, so it survives a rename; rename the variable `DEVENV_DIR` only for clarity |
| No hard-coded `/home/steve/repos/devenv` in tracked files | — | — |

## 6. Outside the repo

* **Copilot memories** are scoped to the repository `senglehardt/devenv`. Several cite paths such as
  `scripts/argocd/deploy-applicationsets.sh` and `infrastructure/environments/kind/...`. After the transfer they're
  keyed to the wrong repo: re-store the still-valid ones under `archistrate/archistrate-platform` (Step 0.2/0.3).
* VS Code: the workspace is opened from `dotfiles/.vscode`, and `steve.code-workspace` folder paths are relative to it.
* `~/.kube/config` → `config-remote` symlink (managed by `use-cluster.sh`); the remote server's clone path
  (`local_mount/rustfs-data` lives there).
* No `repos/devenv` / `senglehardt/devenv` references in `~/.zshrc`, `~/.bashrc`, `~/.profile`, `~/.gitconfig`,
  `~/.config/Code/User/settings.json`.
* GitHub side: Actions secrets/variables, GHCR package permissions, branch protection and the
  `delete-merged-branch` workflow move with the transfer. The packages don't (see §2).

## Refresh commands

```bash
X=(':!docs/roadmap/' ':!helm/')
for p in 'github\.com[:/]senglehardt/devenv' 'ghcr\.io/senglehardt' 'senglehardt/images' \
         'platform\.devenv/' 'devenv-(kind|dev|prod)\b' '"devenv"' '/home/steve|~/repos/devenv'; do
  echo "$p: $(git grep -I -c -E "$p" -- . "${X[@]}" | awk -F: '{s+=$2} END{print s+0}')"; done
```
