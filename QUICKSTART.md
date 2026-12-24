# Quick start: Archistrate on your own kind cluster

`kind/scripts/quickstart.sh` builds the whole platform on a local [kind](https://kind.sigs.k8s.io/) cluster: Argo CD,
Keycloak SSO, and every product tier, reconciled from this repository. It needs no accounts or tokens of the
project owner. It runs on macOS (Docker Desktop) and Linux, on arm64 and amd64.

## What you need

* **Docker** with enough memory for the tiers you choose (run `kind/scripts/quickstart.sh tiers`):

  | Tiers | In use | Docker memory (minimum / recommended) | CPUs |
  | --- | --- | --- | --- |
  | all (default) | ~24 GiB | 31 / 42 GiB | 12+ |
  | `--without kafka,opensearch` | ~13 GiB | 17 / 24 GiB | 8+ |

  Plus 200+ GB of free disk for images and data (less with fewer tiers). On Docker Desktop: *Settings → Resources*.
* The CLIs `kind`, `kubectl`, `helm`, [`yq` v4 (mikefarah)](https://github.com/mikefarah/yq), `jq`, `openssl`,
  `curl`, `git` (see [scripts/prereqs/](scripts/prereqs/README.md)).
* `sudo`, once at the end: for the `/etc/hosts` block and for trusting the local CA. On Linux, the script may also
  raise two kernel limits (`vm.max_map_count`, inotify) with `sudo` before it creates the cluster.
* Until the repository and its images are public, a read token for each:
  `ARGOCD_REPO_TOKEN` (fine-grained, *Contents: read*) and `GHCR_USER`/`GHCR_TOKEN` (`read:packages`).

## Run it

```bash
git clone https://github.com/archistrate/archistrate-platform.git
cd archistrate-platform
export OPENAI_API_KEY=<key>      # optional: kagent's OpenAI models stay unavailable without it
kind/scripts/quickstart.sh up    # 30–60 min; deletes an existing cluster named archistrate (asks first)
```

At the end it prints the URLs and the password of **`platform-admin`**, a kind-only test user that is an admin in every
product (see [IDENTITIES.md](infrastructure/IDENTITIES.md)). The password is generated for your cluster. To read it later:

```bash
kubectl -n keycloak get secret keycloak-local-vault -o jsonpath='{.data.platform-admin-password}' | base64 -d; echo
```

## Choosing what to install

Everything is installed by default, and **you can opt out of any tier that isn't core**. `--without` also drops
every tier that needs the ones you removed, and the script tells you which:

```bash
kind/scripts/quickstart.sh tiers                          # list tiers, memory, dependencies
kind/scripts/quickstart.sh up --without kafka,opensearch  # also drops spark, clickhouse, jaeger and integrations
kind/scripts/quickstart.sh up --without monitoring        # leaves only the core
```

| Tier | What you get | Needs |
| --- | --- | --- |
| core (always) | Argo CD, Keycloak, cert-manager, External Secrets, CloudNativePG, RustFS (S3) | |
| `agentgateway` | AI/MCP gateway and its UI | |
| `kafka` | Strimzi Kafka with Keycloak OAuth | |
| `monitoring` | Prometheus, Alertmanager, Grafana | |
| `argo-workflows` | Argo Workflows and Events | monitoring |
| `polaris` | Apache Polaris (Iceberg REST catalog) | monitoring |
| `substrate` | Agent Substrate, which runs kagent's agents | monitoring, agentgateway |
| `kagent` | kagent: agents and UI | substrate, agentgateway |
| `spark` | Spark operator and History Server | polaris, argo-workflows, kafka |
| `clickhouse` | ClickHouse: a shared 2-replica analytics database (alpha operator), also in Grafana and for desktop SQL clients; reads the lakehouse | kafka, monitoring, polaris |
| `opensearch` | OpenSearch and Dashboards (RAG, traces) | kafka, kagent, agentgateway, substrate |
| `jaeger` | Jaeger tracing UI | opensearch, agentgateway |
| `agentregistry` | Agent Registry | kagent, agentgateway, substrate |
| `integrations` | RustFS console SSO, LLM egress keys | kagent, opensearch |

The opt-outs are saved to `~/.local/state/archistrate/quickstart-values.yaml` and layered onto the bootstrap chart
(`BOOTSTRAP_VALUES_EXTRA`). To add a tier back, run the quick start again without it in `--without`.

## How it works

* **Hostnames.** The platform always uses `*.kind.archistrate.dev`. Public DNS points those names at the project
  owner's LAN, so the script adds a managed block to your `/etc/hosts` (`# BEGIN archistrate` … `# END archistrate`)
  that maps them to `127.0.0.1`, and checks that they resolve before it prints the URLs. Inside the cluster, CoreDNS
  sends `iam.kind.archistrate.dev` to the gateway.
* **TLS.** `.dev` is HSTS-preloaded, so browsers won't let you click through a bad certificate. A CA generated on
  your machine (`~/.local/state/archistrate/tls/ca.crt`, name-constrained to `kind.archistrate.dev`) signs the
  gateway certificate. The script adds it to your OS trust store, and every SSO client in the cluster trusts it too.
* **Data.** Databases start empty. Persistent volumes live in `local_mount/` in your clone. Every database archives
  to the in-cluster RustFS (`local_mount/rustfs-data`), so a rebuild restores them; `teardown --purge` starts over.
* **GitOps.** Argo CD deploys `main` from GitHub, not your working tree. To test your own changes, push a branch
  and set `ARGOCD_TARGET_REVISION=<branch>`.

## Troubleshooting

* **The browser still warns about the certificate.** Restart it. Firefox has its own store: import
  `~/.local/state/archistrate/tls/ca.crt` (*Settings → Privacy & Security → Certificates*), or set
  `security.enterprise_roots.enabled` to `true` on macOS/Windows. Chrome on Linux reads `~/.pki/nssdb`: install
  `certutil` (`libnss3-tools`) and run `kind/scripts/use-cluster.sh trust-ca`.
* **A name doesn't resolve to 127.0.0.1.** A VPN or DNS proxy may bypass `/etc/hosts`. Check with
  `kind/scripts/quickstart.sh hosts`. On WSL, `/etc/hosts` is regenerated at startup unless `/etc/wsl.conf` sets
  `[network] generateHosts = false`; Windows browsers need `kind/scripts/use-cluster.sh local`.
* **Apps stay Progressing.** A first sync takes 30–60 min while images download. Watch with
  `KUBECONFIG=~/.kube/config_kind kubectl -n argocd get applications`. Pods in `ImagePullBackOff` usually mean
  missing GHCR credentials. Evictions or `OOMKilled` mean Docker needs more memory, or fewer tiers.
* **An app stays OutOfSync/Missing** (a RollingSync step finished without syncing it and left auto-sync off): the
  quick start syncs such apps once progress stalls for 5 min; otherwise sync it once in the Argo CD UI.
* **Signing in to an app fails right after the bootstrap.** Re-run `scripts/bootstrap/sync-keycloak-realm.sh kind`.
* **kagent has no models.** Export `OPENAI_API_KEY` and run `scripts/bootstrap/deploy-kagent.sh kind`.
* **Argo CD is down.** Use the break-glass `admin` account; the script prints how to read its password.

## Teardown

```bash
kind/scripts/quickstart.sh teardown           # delete the cluster and the /etc/hosts block; keep data and the CA
kind/scripts/quickstart.sh teardown --purge   # also delete local_mount/ data and the local CA (and untrust it)
```
