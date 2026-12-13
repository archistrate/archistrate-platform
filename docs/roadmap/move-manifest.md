# Move manifest (Step 0.1)

Produced 2026-12-12 from `main` @ `d70ae53`. Source of the verdicts: [PLAN.md §1.3](PLAN.md). Consumed by Steps
0.2–0.4. "Platform" = `archistrate/archistrate-platform` (this repo after transfer + rename); "devenv" = the new
personal `senglehardt/devenv` repo.

## Path → destination

| Source path (tracked files) | Destination | Notes |
|---|---|---|
| `docker/` (5 files: `Dockerfile.{amd64,arm64,ubuntu22}`, `README.md`, `build-dev-container.sh`) | devenv `docker/` | No `build-images.yml` path filter exists any more (§1.3 note is stale), so no CI edit is needed. |
| `docs/README.md`, `docs/kagent.md`, `docs/omo.md` | devenv `docs/` | `docs/roadmap/`, `docs/adr/` stay. |
| `dotfiles/` (7 files: `.zshrc`, `README.md`, `.vscode/{keybindings,launch,settings,tasks}.json`, `.vscode/steve.code-workspace`) | devenv `dotfiles/` | |
| `helm/` (519 files: `README.md`, `charts/{argo-cd,argo-events,argo-workflows,kagent,kagent-crds,kmcp,kmcp-crds}` + 22 `*.tgz`) | devenv `helm/` (D39) | Zero inbound references. |
| `python/requirements.txt` | devenv `python/` | Untracked `python/.venv` moves with the clone (re-create it). |
| `scripts/configure-debian.sh`, `scripts/configure-mac.sh` | devenv `scripts/` | |
| `scripts/local_installs/` workstation installs: `install-homebrew.sh`, `install-python{311,312,314}.sh`, `venv-py{311,312,314}.sh`, `install-rust.sh`, `install-go.sh`, `install-k9s.sh`, `install-ohmyopenagent.sh` | devenv `scripts/local_installs/` | |
| `scripts/local_installs/` operator CLIs: `install-kind.sh`, `install-kubectl.sh`, `install-helm.sh`, `install_yq.sh`, `install-argocd-cli.sh`, `install-kubectl-ate.sh`, `install-psql.sh`, `install-mcp-inspector.sh`, `install-docker.sh` | **stays**, renamed to platform `scripts/prereqs/` | `README.md` is split: a copy goes to each side, trimmed. |
| `deprecated/` (45 files) | **stays** (D40) | Step 0.4 re-checks it. |
| `kind/`, `infrastructure/`, `platforms/`, `scripts/*` (rest), `.github/`, `docs/roadmap/` | **stays** | |
| `local_mount/` (gitignored) | **stays** | Backed up (see below). |
| `tls.crt`, `tls.key` (gitignored) | **out of tree** (deferred) | `kind/scripts/deploy-kgateway.sh:26-30` writes/reads them at the repo root and regenerates them if missing, so deleting them now only forces a new self-signed cert. Fix it in Step 0.3 by pointing `TLS_KEY`/`TLS_CERT` at an out-of-tree path (e.g. `${XDG_STATE_HOME:-~/.local/state}/archistrate/tls/`), then delete the in-tree copies. Docs that use `$PWD/tls.crt`: `platforms/agentregistry/README.md:137`, `platforms/spark/README.md:220`. |

## `git filter-repo` path list for Step 0.4 (tested 2026-12-12)

Most moved files used to live elsewhere: `devenv/` (2024–25 layout), `devenv/sh/`, `.vscode/`, `scripts/installs/`,
`scripts/build/`, `scripts/venv-*`. A `--path` list of the current locations alone would cut that history. The old
`devenv/` also held platform history (`devenv/kind/`, `devenv/sh/build-{kind,kagent,argo-cd,git,nginx}.sh`), so its
personal files are listed one by one. Save the list as `devenv-paths.txt` and run:
`git clone --no-local <platform> devenv && cd devenv && git filter-repo --refs main --paths-from-file ../devenv-paths.txt`.

The dry run on `main` @ `a86bf48` gave 42 commits from the 2024-12-23 initial commit. The tip tree is exactly this
manifest's devenv set: 18 files, 11 workstation installers plus the `local_installs/README.md` copy, and 519 `helm/`
files. `git log --follow` reaches the old paths (e.g. `dotfiles/.zshrc` ← `devenv/.zshrc`), and no platform path
appears anywhere in the history.

```text
docker/
docs/README.md
docs/kagent.md
docs/omo.md
dotfiles/
helm/
python/
scripts/configure-debian.sh
scripts/configure-mac.sh
scripts/local_installs/README.md
regex:^scripts/local_installs/(install-(homebrew|python3[0-9]+|rust|go|k9s|ohmyopenagent|ohmyopencode)|venv-py3[0-9]+)\.sh$
.vscode/
scripts/build/build-dev-container.sh
regex:^scripts/venv-py3[0-9]+\.sh$
regex:^scripts/installs/install-(homebrew|python3[0-9]+|rust|go|k9s|ohmyopencode)\.sh$
regex:^devenv/(\.zshrc|Dockerfile|README\.md|build-docker\.sh|configure(-debian|-mac)?\.sh|requirements\.txt)$
devenv/docker/
devenv/helm/
devenv/python/
regex:^devenv/sh/(build-docker|configure-debian|configure-mac|venv-py3[0-9]+)\.sh$
regex:^devenv/sh/installs/install-(homebrew|python3[0-9]+|rust|go|k9s)\.sh$
```

## Inbound references to fix when moving

Every tracked reference to a moved path, excluding self-references inside the moved path, `docs/roadmap/` and `helm/`.

| Moved path | Referenced from | Action |
|---|---|---|
| `docker/` | none | — |
| `docs/{README,kagent,omo}.md` | none (only hits are unrelated `platforms/postgres/docs/README.md` and upstream chart links) | — |
| `dotfiles/` | `scripts/configure-mac.sh:31-34` (`~/repos/dotfiles/python/...`, which is already wrong) | Fix in devenv after the move. |
| `helm/` | none | — |
| `python/requirements.txt` | `docker/build-dev-container.sh:38` (`../python/requirements.txt`); `scripts/local_installs/venv-py{311,312}.sh:10`, `venv-py314.sh:6` (`../python` / `../../python`); `scripts/configure-mac.sh:34` | All move together to devenv; the relative paths stay valid if devenv keeps the same layout. `venv-py311/312.sh` use `../python` (resolves to `scripts/python`, a pre-existing bug). |
| `scripts/configure-*.sh` | `dotfiles/README.md:29` | Moves together. |
| `scripts/local_installs/install-kubectl-ate.sh` → `scripts/prereqs/` | `infrastructure/IDENTITIES.md:399`, `platforms/substrate/README.md:210`, `scripts/local/identities.example.sh:41`, `scripts/substrate/grant-access.sh:21,40` | Rewrite to `scripts/prereqs/install-kubectl-ate.sh`. |
| `scripts/local_installs/install_yq.sh` → `scripts/prereqs/` | `scripts/local_installs/install-kubectl-ate.sh:22` | Rewrite path. |
| `scripts/local_installs/install-homebrew.sh` (→ devenv) | `install-mcp-inspector.sh:16` (stays; message only), `install-ohmyopenagent.sh:37` (moves together) | Reword the mcp-inspector hint to "install Homebrew". |
| `install-python314.sh` | `venv-py314.sh:25-26` | Moves together. |

## Backups (taken 2026-12-12)

Location: `~/backups/devenv-preflight-2026-12-12/` (mode 700, `SHA256SUMS` verified):
* `local_mount.tar.gz`: 206 MB, 45,313 entries, archived with `sudo tar --numeric-owner -p` so the Postgres data
  directories keep their container UIDs. Restore: `sudo tar -C <repo> -xzpf local_mount.tar.gz`.
* `tls.crt`, `tls.key`: copies. The originals were deleted from the workstation on 2026-12-12; the script path fix is in Step 0.3a.
* `stash-0.patch`, `stash-1.patch`, `git-stash-list.txt`: the two old stashes (2026-08). They're still in `git stash`
  and are not dropped.

**`local_mount/rustfs-data`: nothing to back up.** It doesn't exist on the workstation, and the RustFS tier has never
been deployed on the remote kind host (confirmed 2026-12-12), so it doesn't exist there either. It's first created by
Step 0.1b.

## Branch hygiene (done)

* `se3/fix_remove_patches_to_charts`: landed as #106; the branch no longer exists locally or on the remote.
* `git fetch --prune`: no merged `se3/*` remote branches are left (the earlier ~90 are already gone, via
  `.github/workflows/delete-merged-branch.yml`). Remaining remote branches: `origin/main` and the bot branches
  `origin/automation/{build-images,mirror-images}` (unmerged digest bumps from 2026-12-07; their workflows recreate
  them, so leave them).
* Local branches: `main` (= `origin/main`) and the step branch `se3/autonomous_0_1`. The working tree is clean.
