# Spark platform

Apache Spark is the platform's **batch and streaming compute engine** for the
lakehouse. It is delivered by the official **Apache Spark Kubernetes Operator**
(ASF, GA `1.0.0`, chart `1.8.0`) as the `<env>-spark` ApplicationSet
(`kind`, `dev`, `prod`). Its primary consumer is **Argo Workflows**: batch
pipelines run Spark jobs through the reusable `spark-submit` WorkflowTemplate,
which submits a `SparkApplication` and monitors it to completion. Tables live
in the **Polaris** Iceberg REST catalog `lakehouse`
([platforms/polaris](../polaris/README.md)) as **Iceberg** tables and **Delta**
generic tables, on a shared volume (kind) or S3 (EKS).

> **Come back here first.** Single source of truth for what Spark can do today,
> what was deferred, why each decision was made, and what still needs verifying.

> TL;DR of the decisions:
> - **Apache Spark Kubernetes Operator** (not the Kubeflow spark-operator): ASF
>   project, GA 1.0, Spark 4 first, native Gateway API support, SparkCluster CRD,
>   transition-history status. Requires Kubernetes **1.34+** (EKS bumped).
> - **Hybrid model**: one cluster-wide operator (`spark-system`) + the
>   platform-shared `spark` namespace; teams opt their own namespaces in.
> - **Polaris** (Iceberg REST) is the catalog for both Iceberg and Delta; it is
>   the PostgreSQL integration (app-owned CNPG DB) and the Keycloak-integrated
>   authorization point for tables.
> - **Platform-built image**: Spark **4.0.4** + Delta **4.2.0** + Iceberg 1.11
>   (inside the Polaris 1.8 client) + S3A + Kafka — no runtime downloads.
> - **Argo Workflows** submits and monitors jobs (`spark-submit`); GitOps runs
>   only the long-lived pieces (History Server, Spark Connect).
> - **Keycloak everywhere**: History Server SSO (oauth2-proxy), Spark Connect
>   (JWT + RBAC at kgateway), jobs → Polaris (client credentials), jobs → Kafka
>   (OAuth-over-PLAIN). No secret in any SparkApplication.

## 1. Capabilities matrix

| Capability | kind | dev / prod | Where |
| --- | --- | --- | --- |
| Operator (CRDs `SparkApplication`, `SparkCluster`) | 1 replica | 2 replicas, leader election | [operator-values.yaml](../../infrastructure/environments/kind/spark/operator-values.yaml) |
| Batch jobs from Argo Workflows (submit + monitor + cleanup) | ✅ verified | ✅ | [products/spark/argo-workflows](../../infrastructure/products/spark/argo-workflows) |
| Iceberg tables (Polaris catalog `lakehouse`) | ✅ verified | ✅ (Polaris-vended S3 creds) | `defaults.json` `spark.sql.catalog.lakehouse.*` |
| Delta tables (Polaris generic tables, explicit LOCATION) | ✅ verified | ✅ (S3A + Pod Identity) | same |
| Kafka structured streaming (read/write) | ✅ verified (produce + ingest) | ✅ | [kafka_to_lakehouse.py](../../infrastructure/images/spark/jobs/kafka_to_lakehouse.py) |
| Spark History Server + Keycloak SSO | ✅ verified (scripted login) | ✅ 2–3 replicas + PDB | [history-server.yaml](../../infrastructure/environments/kind/spark/manifests/history-server.yaml) |
| Spark Connect + Keycloak JWT/RBAC at kgateway | ✅ verified (element commented out by default) | ✅ enabled | [spark-connect/](../../infrastructure/environments/kind/spark/manifests/spark-connect) |
| Metrics: drivers, executors, streaming, operator | PodMonitors + Grafana dashboards ✅ (optional: needs the monitoring tier) | same (in-cluster monitoring tier) | [monitoring/](../../infrastructure/environments/kind/spark/manifests/monitoring) |
| Lakehouse storage | bucket `lakehouse` in the shared [RustFS](../rustfs/README.md) (S3A; web identity, Polaris-vended credentials for Iceberg) | S3 `archistrate-<env>-spark-lakehouse` (Pod Identity + vended credentials) | [rustfs iam.yaml](../../infrastructure/environments/kind/rustfs/manifests/iam.yaml), Terraform |
| Executor capacity | kind workers | dedicated **Spot** node group, scale from zero, decommissioning | Terraform `node_groups.spark` |
| Argo CD health for `SparkApplication` | Lua (transition-history aware) | same | [bootstrap/values.yaml](../../infrastructure/bootstrap/values.yaml) |

## 2. Deferred / not implemented (and how to add each later)

- **Batch scheduler / queues (Kueue, YuniKorn, Volcano)** for gang scheduling
  and per-team quotas — the operator supports all three (upstream
  `examples/*-on-kueue.yaml`). Add a Kueue product + a `ClusterQueue` per team
  when contention appears.
- **SparkCluster** (standalone master/workers) — not used; one SparkApplication
  per job is the platform default.
- **Per-user identity through Spark Connect** (OBO to Polaris/Kafka): the server
  acts as `spark`. Per-team isolation = a team namespace + its own
  client/principal.
- **History Server ACLs** (`spark.acls.enable`, per-app view ACLs) — every
  `spark-history-viewer` sees every app.
- **Driver UIs at the edge** — intentionally not routed (would bypass SSO).
- **Remote shuffle service** (Apache Celeborn) — consider for very large
  shuffles on Spot capacity.
- **Table maintenance** (Iceberg `expire_snapshots`/`rewrite_data_files`, Delta
  `OPTIMIZE`/`VACUUM`) — schedule as CronWorkflows using `spark-submit`.
- **Spark 4.1/4.2** — blocked on a Polaris Spark client for that line (see
  [UPGRADING.md "Spark"](../../infrastructure/UPGRADING.md)).
- **kind artifact repository** for Argo Workflows (log archiving is off on kind).

## 3. Decisions record

| Decision | Alternatives considered | Why |
| --- | --- | --- |
| Apache Spark K8s Operator 1.0 | Kubeflow spark-operator 2.5 | ASF governance, GA, Spark 4 native, Gateway API routes, `stateTransitionHistory` + a failure taxonomy (scheduling vs app failures), granular restart policies |
| Spark **4.0.4** | 4.1.3, 4.2.0 | The newest line supported by BOTH `polaris-spark-4.0` and `delta-spark_4.0` (no Polaris client for 4.1; no Iceberg runtime for 4.2) |
| Delta **4.2.0** | 4.4.1 | Polaris 1.8 builds its client against Delta 4.2.0; 4.4.1 NPEs on `CREATE TABLE` through Polaris (verified) |
| One AWS SDK (`iceberg-aws-bundle` 2.44.4 + `s3-transfer-manager`) | full SDK `bundle` 2.24.6 (558 MB) | Single SDK for S3A and S3FileIO, small image; S3A init verified |
| Polaris REST catalog | Hive Metastore, Iceberg JDBC catalog, none | Persistent names for Iceberg AND Delta, Keycloak-integrated RBAC, credential vending, multi-engine (Trino/Flink/DuckDB later) |
| Hybrid ownership | central (Kafka-like), app-owned (Postgres-like) | Jobs are ephemeral; the shared parts are the catalog, storage and History Server, but teams may need isolation |
| Python `spark-submit` runner | Argo `resource` template + `successCondition` | The operator moves finished apps to `ResourceReleased` within seconds — a condition cannot tell success from failure |
| Credentials via `SPARK_SUBMIT_OPTS` | secrets in sparkConf, `${env:}` substitution | Nothing secret in CRs; catalog options are not env-substituted; redacted in the UI |
| History Server as a Deployment | SparkApplication (upstream example) | Stable Service, probes, PDB, replicas; no operator dependency for the UI |
| Spark Connect behind kgateway JWT | Spark Connect token auth, open ClusterIP | Keycloak identity + role check at the edge; NetworkPolicy makes it the only path |

## 4. Architecture

### Namespaces and ownership

| Namespace | Holds |
| --- | --- |
| `spark-system` | operator Deployment (chart) + its NetworkPolicy |
| `spark` | SparkApplications (drivers/executors), History Server + oauth2-proxy, Spark Connect, `spark` SA + workload RBAC, secrets, lakehouse PVC (kind) |
| `argo-workflows-system` | (product-owned) WorkflowTemplates `spark-submit`, `spark-platform-smoke`, `spark-kafka-to-lakehouse`; ConfigMaps `spark-submit-script`, `spark-platform-defaults` |
| `keycloak` | (product-owned) KeycloakOIDCClients `spark`, `spark-history`, `spark-connect`; ReferenceGrant for the JWKS Service |

### Operator product decision (ADDING-A-PRODUCT)

| Question | Answer |
| --- | --- |
| CRDs / cluster RBAC? | Yes — `crds/` (v1 storage) + operator ClusterRole + Spark workload ClusterRole (patched: `deletecollection`) |
| Creates the workload? | No — Argo Workflows submits SparkApplications; GitOps ships Spark Connect |
| Wave 0 | operator (`spark-system`), Keycloak clients, secrets |
| Wave 1+ | Argo RBAC + History Server (1), Spark Connect (2), networking + Argo templates (3), monitoring + Kafka (4) |
| Images | operator (mirrored), `spark` runtime (BUILT), oauth2-proxy + python (reused) |

### ApplicationSet waves (`<env>-spark`)

```
w-2 prereq           namespaces, Argo CD RBAC, lakehouse PV/PVC (kind)
w0  operator         spark-kubernetes-operator chart
w0  keycloak-client  spark / spark-history / spark-connect clients (-> keycloak)
w0  secrets          ExternalSecrets (platform credentials, History Server SSO)
w1  argo-rbac        argo-workflows SA may manage SparkApplications in `spark`
w1  history-server   History Server + oauth2-proxy
w2  spark-connect    SparkApplication + gRPC edge (kind: commented out)
w3  networking       spark.<host> route + NetworkPolicies
w3  argo-workflows   WorkflowTemplates + platform defaults (-> argo-workflows-system)
w4  monitoring       PodMonitors + dashboards (kind; needs Prometheus Operator CRDs)
w4  kafka            Strimzi cluster-CA copy (needs the kafka tier)
```

### Job lifecycle (Argo Workflows → operator)

```mermaid
sequenceDiagram
  autonumber
  participant W as Argo step (python, SA argo-workflows)
  participant K as Kubernetes API (ns spark)
  participant O as Spark operator
  participant D as Driver (SA spark)
  W->>K: create SparkApplication (platform defaults + params, workflow label)
  O->>K: driver pod (pod template: secrets -> env, lakehouse, Kafka CA)
  D->>D: executors (dynamic allocation; Spot node group on EKS)
  O->>K: status Submitted -> DriverRequested -> ... -> Succeeded -> ResourceReleased
  W->>K: poll stateTransitionHistory until ResourceReleased
  W-->>W: success iff the last real state is Succeeded (else driver log tail)
  Note over W,K: exit hook deletes still-running apps (argo stop); SIGTERM deletes too
```

### Lakehouse layout

| Path (kind `s3[a]://lakehouse/…` in RustFS, EKS `s3[a]://archistrate-<env>-spark-lakehouse/…`) | Content |
| --- | --- |
| `warehouse/<ns>/<table>` | Iceberg tables (Polaris default base location) |
| `delta/<ns>/<table>` | Delta tables (explicit LOCATION — Polaris requires it) |
| `spark-events/` | rolling event logs (History Server; S3 lifecycle backstop) |
| `checkpoints/` | structured-streaming checkpoints |

### Security model

See [AUTH.md](../../infrastructure/AUTH.md) §3.6, §3.7, §4.8, §4.9. Summary:
History Server SSO via oauth2-proxy (`spark-history-viewer`); Spark Connect JWT
+ `spark-connect-user` at kgateway (device-flow public client); jobs
authenticate to Polaris and Kafka as the `spark` service account (secret
injected from `spark-platform-credentials` via `SPARK_SUBMIT_OPTS`, never in a
CR); S3 via Pod Identity (Spark, History Server) and Polaris-vended
credentials (Iceberg); credentials (Iceberg); default-deny NetworkPolicies.

**Renewing the Polaris token.** Keycloak access tokens live 5 minutes. Iceberg
renews its token in the background (`token-refresh-enabled`), by default with a
token exchange (RFC 8693). Keycloak refuses that for the `spark` client, and the
first commit after the token expired fails with `NotAuthorizedException`. So
every catalog configuration also sets `token-exchange-enabled: "false"`: Iceberg
then asks for a new token with the client credentials. Set both properties in
your own SparkApplications too. `validate-helm.sh` fails if a file under
`environments/` sets one without the other.


- **Spark UI** of every app (running or finished): the History Server.
- **Grafana** (monitoring tier, sidecar-loaded ConfigMaps, all envs): *Spark / Applications*
  (drivers, jobs/stages/tasks, executors, memory, GC, shuffle, I/O, Structured
  Streaming rates/latency, listener-bus backpressure) and *Spark / Operator*
  (reconcile rate/latency/queue, app state-transition latencies, Kubernetes API
  errors, JVM); plus *Lakehouse / Polaris catalog*. Dashboard JSON:
  `infrastructure/products/{spark,polaris}/monitoring/dashboards/`.
- Driver metrics: `PrometheusServlet` `/metrics/prometheus/` with
  `spark.metrics.namespace=spark` (stable `metrics_spark_driver_*` names);
  executors: `/metrics/executors/prometheus/`; operator `:19090/prometheus`.
- Scraped by the PodMonitors of the `<env>-spark-podmonitors` element (chart
  `infrastructure/products/spark/monitoring/podmonitors`, wave 4) in every env.
  The chart renders them only when the monitoring tier's CRDs exist, so Spark
  works without monitoring. The `prometheus.io/*` pod annotations in dev/prod
  keep the AMP/AMG fallback working ([platforms/monitoring](../monitoring/README.md) "Switching modes").

## 5. Consumer onboarding guide

### A) Run a job from a workflow (default)

```yaml
- name: transform
  templateRef: { name: spark-submit, template: spark-submit }
  arguments:
    parameters:
      - { name: appName, value: "{{workflow.name}}-transform" }
      - { name: mainApplicationFile, value: "s3a://<bucket>/jobs/transform.py" }   # or local:///... in an image
      - { name: arguments, value: '["--date", "{{workflow.parameters.date}}"]' }
      - { name: sparkConf, value: '{"spark.sql.shuffle.partitions": "400"}' }
      - { name: executorMemory, value: 8g }
```

Parameters: `appName`, `mainApplicationFile` (`*.py` → `pyFiles`, else jar),
`mainClass`, `arguments` (JSON list), `sparkConf` (JSON object), `image`,
`driverCores`/`driverMemory`, `executorCores`/`executorMemory`/`executorInstances`,
`specOverrides` (JSON deep-merged last; `null` deletes a key), `namespace`,
`timeoutSeconds`, `pollSeconds`. Outputs: `appName`, `finalState`. Job code
reads tables as `lakehouse.<namespace>.<table>`; `LAKEHOUSE_URI` is the storage
root for Delta paths and checkpoints. Custom code: build
`FROM <mirror>/spark:4.0.4-1` (keeps the jar set) or reference files on the
lakehouse/S3.

### B) Streaming (Kafka)

1. Add the topic and ACL to the kafka tier (KafkaUser `spark`: read your topic;
   Spark-produced topics are prefixed `spark.`).
2. Batch-incremental: `spark-kafka-to-lakehouse` (trigger available-now) on a
   CronWorkflow or an Argo Events sensor. Continuous: a GitOps SparkApplication
   running `kafka_to_lakehouse.py --trigger "processing-time=30 seconds"` with
   `restartPolicy: Always` (model it on `spark-connect/server.yaml`).
3. Partition streaming Iceberg tables by **identity** columns (e.g. a date
   column) — transform partitions such as `days(ts)` cannot be resolved through
   the Polaris catalog wrapper on the streaming write path (verified).

### C) Interactive (Spark Connect)

```bash
TOKEN=$(scripts/spark/spark-connect-token.sh)           # device login; needs spark-connect-user
export GRPC_DEFAULT_SSL_ROOTS_FILE_PATH="${XDG_STATE_HOME:-$HOME/.local/state}/archistrate/tls/ca.crt"     # kind local dev CA (deploy-kgateway.sh) only
pyspark --remote "sc://spark-connect.kind.archistrate.dev:443/;use_ssl=true;token=$TOKEN"
```

### D) Isolated team namespace (hybrid)

Add the namespace to the prereq bundle and the AppProject, to
`workloadResources.namespaces.data` in `operator-values.yaml` (creates the
`spark` SA + RoleBinding, extends `watchedNamespaces`) and to the operator pod's
`platform.archistrate.dev/watched-namespaces` annotation there (the operator
reads `watchedNamespaces` only at start; the annotation rolls it), copy
`argo-workflows-rbac.yaml` if Argo submits there, and give the team its own
Keycloak client + Polaris principal/roles (polaris config payload).

An **application namespace** (e.g. `ex-11-kafka-markets`, the workloads Kafka
lab) is the same pattern plus the other data tiers' grants, except that its
Namespace may belong to an earlier tier that renders into it too (that one: Kafka's); see
[ADR 0010](../../docs/adr/0010-data-plane-grants-for-application-namespaces.md).

## 6. Runbooks

- **Smoke test**:
  `argo submit -n argo-workflows-system --from workflowtemplate/spark-platform-smoke --watch`.
- **Token renewal** (about 25 minutes; after a change to the catalog settings or an
  upgrade of Spark, Iceberg, Polaris or Keycloak): `scripts/spark/check-token-renewal.sh`.
  One driver commits to an Iceberg table, and again after 6 and 11 minutes, through
  `spark-submit` and then through Spark Connect. The smoke test is too short to see
  a broken renewal. On kind it starts a Spark Connect server for the check and
  removes it.
- **Why did a job fail?** The step log prints the state history and the driver
  log tail; `kubectl -n spark get sparkapp <name> -o yaml`
  (`status.previousAttemptSummary` for restarts). Failed drivers are retained
  for 1 h (`resourceRetainPolicy: OnFailure`); apps are garbage-collected after
  24 h (`ttlAfterStopMillis`); the History Server keeps the UI.
- **Infrastructure failures** (`SchedulingFailure`, `DriverStartTimedOut`,
  `ExecutorsStartTimedOut`): capacity / image pull / quota — see the
  "State transitions" panels of the Spark Operator dashboard.
- **Local verification of a new image tag** (before publishing):

  ```bash
  docker build -t spark:test infrastructure/images/spark       # jar SHA-1s verified in-build
  # throwaway Polaris: postgres + polaris-admin-tool bootstrap + apache/polaris (--user 185)
  docker run --rm -v /tmp/lakehouse:/lakehouse -e LAKEHOUSE_URI=file:///lakehouse spark:test \
    /opt/spark/bin/spark-submit --master 'local[2]' \
      --conf spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions,io.delta.sql.DeltaSparkSessionExtension \
      --conf spark.sql.catalog.spark_catalog=org.apache.spark.sql.delta.catalog.DeltaCatalog \
      --conf spark.sql.catalog.lakehouse=org.apache.polaris.spark.SparkCatalog \
      --conf spark.sql.catalog.lakehouse.uri=http://<polaris>:8181/api/catalog \
      --conf spark.sql.catalog.lakehouse.warehouse=lakehouse \
      --conf spark.sql.catalog.lakehouse.credential=root:<secret> \
      --conf spark.sql.catalog.lakehouse.scope=PRINCIPAL_ROLE:ALL \
      /opt/spark/platform/jobs/lakehouse_smoke.py          # prints LAKEHOUSE SMOKE OK
  ```
- **Realm**: after the first sync of the clients run
  `scripts/bootstrap/sync-keycloak-realm.sh <env>` (grants `spark` its Polaris
  role, enables the `spark-connect` device grant).
- **kind recreate** keeps the lakehouse (it is in RustFS, which is never
  wiped) and restores `polaris-db` from its backup, so catalog and data stay
  consistent. With `CNPG_RESTORE=0` the catalog starts empty and the old
  lakehouse objects are orphaned; delete them with `rc` if needed
  ([platforms/rustfs](../rustfs/README.md)).
- **Object storage identity (kind).** Drivers and executors (`spark/spark`) and
  the History Server (`spark/spark-history-server`) are opted in to the rustfs
  tier's MutatingAdmissionPolicy. It injects a ServiceAccount token (audience
  `rustfs-sts`) and `AWS_WEB_IDENTITY_TOKEN_FILE` / `AWS_ENDPOINT_URL_STS`,
  which the AWS SDK default chain exchanges for 1h credentials at RustFS STS,
  the kind analog of the dev/prod Pod Identity. TLS
  to RustFS uses the platform CA as a JKS (`JAVA_TOOL_OPTIONS`; it trusts only
  the platform CA, so jobs cannot reach public HTTPS endpoints on kind).

## 7. Verification status

Verified live on the remote kind cluster (upstream images standing in for the
not-yet-mirrored ones; lakehouse PVs pinned to one worker because the cluster
predates the shared mount): operator; Argo `spark-platform-smoke` (SparkPi +
Iceberg + Delta via Polaris with a Keycloak token) under the default-deny
NetworkPolicies; Kafka produce + `spark-kafka-to-lakehouse`; History Server SSO
(scripted Keycloak login); Spark Connect edge (no token → `UNAUTHENTICATED`,
no role → `PERMISSION_DENIED`, role → served); PodMonitors + dashboards in
Grafana; `polaris.kind.archistrate.dev` 200/401. The built image was verified locally (jar
checksums, class loading, S3A init, Delta + Iceberg end to end against a local
Polaris). Dev/prod manifests pass server-side dry-run against the live CRD
schemas; Terraform validates.

**Token renewal** (kind, 2026-12-23, `check-token-renewal.sh`): before the fix the
second commit failed after 6 minutes, through `spark-submit` and through Spark
Connect; with it, commits after 6 and 11 minutes succeed from the same driver.

**Not yet verified**: EKS (S3 + Pod Identity + vended credentials, Spot
decommissioning, AMP scraping) — needs the first dev apply; the shared
lakehouse on RustFS (S3A web identity, Polaris vending through RustFS STS) —
needs a kind recreate.

## 8. Layout

```
infrastructure/
  registry.yaml                          spark-kubernetes-operator chart pin
  charts/spark-kubernetes-operator/      vendored chart
  chart-patches/spark-kubernetes-operator/0001-workload-deletecollection.patch
  images/spark/                          images.yaml, Dockerfile, jobs/{lakehouse_smoke,kafka_to_lakehouse}.py
  products/spark/argo-workflows/         spark-submit template + spark_submit.py (+ tests/) + reference workflows
  products/spark/monitoring/             Grafana dashboards (applications, operator)
  environments/<env>/spark/              operator-values.yaml, manifests/ (see FOLDERS.md)
  environments/<env>/applicationsets/<env>-spark.yaml
scripts/bootstrap/deploy-spark.sh        kind vault seeder (+ /etc/hosts)
scripts/spark/spark-connect-token.sh     device-flow token for Spark Connect
scripts/spark/check-token-renewal.sh     long-running commits past the token's lifetime
```

## 9. Deploy (kind)

```bash
# 1. Push the branch (CI: build-images.yml builds `spark`; mirror-images.yml mirrors the rest).
# 2. Recreate kind — new shared lakehouse + polaris-db mounts (kind/kind-config.yaml):
kind/scripts/deploy-kind-argocd.sh
# 3. Bootstrap (seeds the spark/polaris vaults + /etc/hosts, runs the realm sync):
scripts/bootstrap/deploy-argo-cd.sh kind
# 4. Once the Keycloak clients exist (first time):
scripts/bootstrap/sync-keycloak-realm.sh kind
# 5. Smoke:
argo submit -n argo-workflows-system --from workflowtemplate/spark-platform-smoke --watch
# Browse https://spark.kind.archistrate.dev (platform-admin is in lakehouse-admins on kind).
```
