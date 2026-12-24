# 0009. ClickHouse product design

* **Status:** Accepted (owner, 2026-12-22, including the alpha operator with Altinity as the fallback, and the trailing
  slash on the Polaris endpoint)
* **Date:** 2026-12-22
* **Roadmap step:** C.0 (decides D51, D52, D53, D56 and D57; built in C.1–C.4)

## Context
The platform gets open-source ClickHouse as a product: a shared analytics database for streams (K.7), read access to
the lakehouse, and SQL clients for people. The constraints:

* **kind is the only live environment.** One Docker VM (14 CPUs, 39.1 GiB) carries every tier, and the Kafka lab and
  Spark have to fit next to ClickHouse.
* **The owner prefers the ClickHouse Operator** (ClickHouse Inc., Apache-2.0). It is pre-1.0: `v0.0.9`, 2026-12-10.
* **Application namespaces are platform-owned** and get grants per tier
  ([ADR 0010](0010-data-plane-grants-for-application-namespaces.md)).
* **A kind rebuild is expensive**, so the design shouldn't need one.

The operator's docs don't answer several of the plan's requirements. They were checked in the operator's and
ClickHouse's source, and then on a throwaway local kind cluster (see Verification). Six findings shaped the decision:

1. **`tls.required: true` doesn't close every plaintext port.** It closes 8123 and 9000. The operator still opens 9001
   (native) and 9002 (HTTP) for management and 9009 for interserver traffic, which carries the replicated data over
   plain HTTP. `extraConfig` can move 9009 to HTTPS. 9001 and 9002 can't change: the operator connects to them.
2. **The `default` user has no password and `GRANT ALL … WITH GRANT OPTION`** unless `defaultUserPassword` is set.
3. **ClickHouse can't use web identity with RustFS.** Its AWS SDK builds the STS address as
   `https://sts.<region>.amazonaws.com` and ignores `AWS_ENDPOINT_URL_STS`. EKS Pod Identity is supported.
4. **Polaris does vend credentials on kind** (the plan said it doesn't). Its catalog has RustFS as `stsEndpoint`.
5. **ClickHouse 26.8 LTS has a regression with exactly that setup.** When a catalog returns `s3.endpoint`, every
   Iceberg read fails with a 404 on a doubled path (ClickHouse/ClickHouse#136141). The fix is in 26.11 and 26.12, and
   not in 26.8. 26.3 LTS isn't affected.
6. **Grafana OSS has no data source permissions** (Enterprise and Cloud only). Every member of a Grafana organization
   can query every data source in it.

## Decision

### 1. Operator (D52): the ClickHouse Operator, pinned, with an exit path
| | ClickHouse Operator ★ | Altinity `clickhouse-operator` |
|---|---|---|
| Maturity | `v0.0.9`; nine releases since 2026-01 | 0.28.0; since 2019 |
| API | `clickhouse.com/v1alpha1`. `v1alpha2` is in the CRD with `served: false` | `clickhouse.altinity.com/v1` |
| Fit | Keeper, PDBs, NetworkPolicies, schema sync, replicated access storage and an official cluster chart | broader templating; more configuration to write ourselves |
| Backups | none yet (upstream PR #394 is open) | none built in (`clickhouse-backup` sidecar) |

* **Alpha risk, and what contains it.** Data is ordinary `ReplicatedMergeTree` on retained PVCs, with native backups
  in S3. Clients use **our own Service**, `clickhouse`, never the operator's names.
* **CRD policy.** The CRDs are chart templates (`crd.keep: true`), so Argo CD upgrades them with the chart, with
  `ServerSideApply` (they are too large for the client-side annotation). Upgrade one operator version at a time, and
  read the CRD diff and release notes first. Stay on `v1alpha1` until a release serves `v1alpha2` and documents the
  migration.
* **Leave for Altinity when** a CRD change has no migration path, a data-loss bug stays open for more than one
  release, or releases stop for six months. The API groups differ, so both can run at once: create the Altinity
  cluster next to this one, `RESTORE` from S3, run the access Job, and repoint the Service.
* **`platforms/clickhouse/README.md` says all of this from C.1 on** (owner's request): the operator is alpha, what
  contains the risk, when to leave, and the steps to Altinity.
* **Explicit watch list, not cluster-wide** (a change from the plan). The chart's ClusterRole can read and write
  Secrets in every namespace, which [ADR 0008](0008-kagent-agents-in-application-namespaces.md) rejected for kagent.
  Set `controller.watchNamespaces: [clickhouse]` and `rbac.namespaced: true`, plus a chart patch that renders the
  manager Role into each watched namespace. If C.1 can't make that work, it keeps the ClusterRole and records why.
* `--disable-version-update-checks=true`: versions come from `images.yaml`, and the operator doesn't call home.

### 2. Version: ClickHouse and Keeper 26.8 LTS
* The newest LTS, above the 26.1 floor of `DataLakeCatalog`, and multi-arch (amd64 and arm64) for both images. Start at
  `26.8.73.10` or the current patch, always as a full version tag, never `26.8`. 26.8 gets patches almost
  daily; take one monthly, or sooner for a security fix.
* **Not 26.3 LTS**, although it doesn't have finding 5: it is nine months old, and an LTS is supported for a year.
* **Not 26.11/26.12**, which have the fix: stable releases get only a few months of patches.
* The workaround for finding 5 is in decision 7. Drop it once 26.8 has the fix, or with the next LTS.

### 3. Data-plane model (D51): hybrid
* **One platform-shared cluster**, `clickhouse/clickhouse`: 1 shard, 2 replicas, and its own 3-node Keeper.
* **Isolation path:** an application that needs its own cluster deploys the same chart (`clickhouse-cluster-helm`) in
  its namespace, and a platform PR adds that namespace to the operator's watch list. Each cluster needs its own
  Keeper, so that costs at least 5 pods.
* **Databases use `ENGINE = Replicated` with no arguments.** The operator then syncs the schema to new replicas, and
  the Keeper path contains the database's UUID. A database with a hand-written path **can't be restored under another
  name**, which would break the restore drill.
* Tables are `ReplicatedMergeTree`, partitioned by day or month, with a TTL. With 2 replicas, `insert_quorum` stays
  off (a quorum of 2 would stop inserts when one replica is down). Small, frequent inserts use `async_insert=1` with
  `wait_for_async_insert=1`.

### 4. Encryption and ports
| Port | Traffic | Decision |
|---|---|---|
| 8123, 9000 | plaintext clients | closed (`tls.required: true`) |
| 8443, 9440 | HTTPS and native TLS clients | certificate from `platform-internal-ca` |
| 9009 | interserver: replicated parts | **HTTPS by override:** `interserver_http_port` removed, `interserver_https_port: 9009`, and an HTTPS liveness probe |
| 9001, 9002 | management, plaintext | stay open; the NetworkPolicy admits only the cluster's own pods and the operator |
| 9363 / 9090 | metrics, plaintext | Prometheus pods only |
| Keeper 2281 | client traffic | TLS required; the servers only |

* The server certificate covers our Service, the headless and the internal per-replica names, and the gateway's native
  hostname.
* `networkPolicy.policy: Enabled` on both resources makes them default-deny. Our own policy adds the clients: listed
  namespaces and `kgateway-system`.
* **Accepted residual:** the operator's traffic to 9001, and distributed queries between replicas, cross the pod network
  in plaintext. It goes on the AUTH.md hardening backlog. With one shard, distributed queries are rare.

### 5. Access control
* **Applied by an idempotent Job** (`clickhouse-access`), from SQL in Git. Users and roles live in the replicated access
  storage, so they are created once and exist on both replicas. Statements use `IF NOT EXISTS`, and each role's first
  grant uses `WITH REPLACE OPTION`, so removing a privilege from Git revokes it. Named collections
  also replicate through Keeper: they must **not** be created `ON CLUSTER`.
* **Built-in users.** `default` gets a password and is limited to localhost (`networks: ::1, 127.0.0.1`). The Job signs
  in as `platform_admin`, the only other user in the server configuration. All passwords come from ESO.
* **Roles:** `clickhouse_admin` and `clickhouse_reader`, plus one owner role per application. Only `platform_admin` may
  hold `displaySecretsInShowAndSelect`, because the operator turns secret display on in the server configuration.
* Each role has a settings profile (memory per query, execution time) and a quota, so that one consumer can't starve
  the others.

### 6. People (D57)
* **Personal SQL users with a password** (`steve`), generated by ESO and read once by the owner. Client certificates
  stay possible, but DBeaver and `clickhouse-client` would each need key files on every machine. This isn't SSO, and
  the README says so.
* **Both routes use port 443.** The kind host maps only 80, 443, 5432, 9094 and 9095, so 8443 and 9440 (the plan's
  ports) would need a rebuild:

  | Client | Address | Route |
  |---|---|---|
  | DBeaver / JDBC | `clickhouse.kind.archistrate.dev:443` | `HTTPRoute` with the gateway's own certificate, re-encrypted to 8443 (`BackendTLSPolicy`) |
  | `clickhouse-client` | `clickhouse-native.kind.archistrate.dev:443` | TLS passthrough by SNI to 9440; the client trusts the platform CA |

* The native route is a new listener on the shared Gateway, which the kind bootstrap applies
  (`kind/scripts/archistrate-gateway.yaml`), not Argo CD.
* The `HTTPRoute` forwards only the exact paths `/` and `/ping`. ClickHouse serves `/play` and `/dashboard` to anyone
  without a login, and there is no safe way to map a Keycloak user to a SQL user, so **`/play` isn't exposed**. The
  route also needs a long request timeout: Envoy's default cuts a query off after 15 seconds.
* **Grafana is the SSO path**, with one read-only SQL user behind the data source. Because of finding 6, that data
  source lives in its **own Grafana organization**, `ClickHouse`. `org_mapping` admits only the realm roles
  `clickhouse-admin` and `clickhouse-user`. A Job creates the organization and the data source through the API,
  because file provisioning fails when the organization doesn't exist yet. The ClickHouse plugin comes from a small
  platform-built image that an init container copies in: nothing is downloaded at runtime, and the mirrored Grafana
  image stays unmodified.

### 7. Lake access (D56): read-only
| Access | kind | EKS |
|---|---|---|
| Iceberg: `DataLakeCatalog` database `lakehouse` | Polaris vends table-scoped credentials ★ | the same |
| Parquet: `s3()` with the named collection `lake` | static key `clickhouse-lake` (read-only on `lakehouse`) | Pod Identity |
| Backups: named collection `backups` | static key `clickhouse-backup` (only its own bucket) | Pod Identity |

* **Polaris identity:** a Keycloak client `clickhouse` (`SERVICE_ACCOUNT`), whose principal
  `service-account-clickhouse` has the existing `lakehouse-reader` role. ClickHouse requests a new token when one
  expires. It doesn't use the token exchange that broke the bars stream in K.6a.
* **Workaround for finding 5:** end the catalog's `storageConfigInfo.endpoint` with a slash
  (`https://rustfs-svc.rustfs.svc.cluster.local:9000/`). That is a shared Polaris setting, so C.4 must also pass
  `spark-platform-smoke`. `polaris.json` can't hold comments, so the note (why the slash is there, the upstream issue,
  when to remove it) goes in the header of the `kustomization.yaml` next to it, where `kmsUnavailable` is explained, and
  in the Polaris README. **Fallback:** `vended_credentials = 0` with the `clickhouse-lake` key, which leaves Polaris
  unchanged. Both were tested, and both refuse writes.
* **Static keys are the exception that AUTH.md §4.12 allows**, for a client that can't use web identity. There are two
  users, so the key behind lake queries can't touch backups. Every key in a named collection is `NOT OVERRIDABLE`, so
  a query can't point it at another bucket.
* `remote_url_allow_hosts` lists RustFS, Polaris and Keycloak only, so `s3()` and `url()` can't reach other hosts.

### 8. Kafka ingestion (D53): the Kafka engine
`Kafka` engine table → materialized view → `ReplicatedMergeTree`, with one consumer group per table. ClickHouse 26.8
builds librdkafka with OAUTHBEARER/OIDC, so the C.3 spike has a real chance. It must use the token endpoint
`https://iam.kind.archistrate.dev`, because the brokers reject other issuers. Connect and `ch-sink` stay K.7
comparisons. (The spike passed: "As built (C.3)" below.)

### 9. An ADR 0010 tier
C.3 adds this row to ADR 0010 when the files exist. An application's grant is one platform PR:

| Grant | What | File |
|---|---|---|
| Database | an empty `Replicated` database, e.g. `ex11_markets` | `clickhouse/manifests/access/` |
| Users | an owner role with DDL and DML on that database only, and one user per workload with table privileges (`ch-sink`: `INSERT` on its own table) | same |
| Credentials | an ESO-generated Secret per user, readable by the application's ESO ServiceAccount | `clickhouse/manifests/secrets/` |
| Network | the namespace on 8443 and 9440 | `clickhouse/manifests/networking.yaml` |
| Kafka ingestion (optional) | a named collection for its topics, and the ACLs on `KafkaUser` `clickhouse` | `clickhouse/manifests/kafka-integration.yaml`, `kafka/manifests/cluster/kafka-user.yaml` |

The platform owns the database, users and network. The application creates its tables and views, and drops them on
teardown (ADR 0010 decision 4).

### 10. Backups
* **Native `BACKUP DATABASE … ON CLUSTER TO S3`** from a CronJob: a full backup weekly and incrementals daily, in the
  bucket `clickhouse-backups`. Users and roles aren't backed up; they come from Git.
* ClickHouse doesn't expire backups, so the CronJob deletes a week's chain as a whole, never an incremental's base.
* **Restore drill:** `RESTORE DATABASE <db> AS <scratch>` with equal counts, then drop the scratch database.
* When the operator ships its own backups (PR #394), compare and switch only if they are simpler.

### 11. Storage on kind
A StorageClass `clickhouse-local-path`: the provisioner `rancher.io/local-path` that kind already runs, with `Retain`
and `WaitForFirstConsumer`. It needs no `extraMounts`, so **no kind rebuild**. Nothing is lost by that: a rebuild
wipes the other tiers' host directories anyway. Backups in RustFS survive a rebuild, and
`scripts/clickhouse/restore.sh` (C.2b) restores them on command. That isn't automatic, unlike the CNPG databases. Data
sits on the VM's disk, not on a macOS bind mount. Sizes: 20 Gi per server, 1 Gi per Keeper (labels, not quotas). dev/prod use a gp3 `Retain` class.

### 12. Sizing on kind
| | Request | Limit | Measured |
|---|---|---|---|
| Server ×2 | 250m, 768 Mi | 2 CPU, 1.5 Gi | 180–380 Mi; a 60M-key `GROUP BY` peaked at 1,489 Mi and finished |
| Keeper ×3 | 50m, 192 Mi | 500m, 256 Mi | 143–167 Mi |
| Operator | 10m, 64 Mi | 500m, 128 Mi | 42 Mi |
| **Total** | **0.7 CPU, 2.1 GiB** | **3.9 GiB** | **≈ 1.1 GiB steady** |

Keeper needs more on arm64: C.2a raised it to 256 Mi / 384 Mi, and the totals to 2.3 GiB / 4.3 GiB. Every "left"
below is therefore about 0.4 GiB smaller ("As built").

These limits need smaller caches (`mark_cache_size` 128 MiB, `max_server_memory_usage_to_ram_ratio` 0.8), a 3-day TTL
on system logs, and `metric_log`, `text_log` and `trace_log` switched off.

Measured on the Mac on 2026-12-22 with the lab torn down: 29.0 GiB used, **≈ 10 GiB free** (DESIGN §8 measured about 9
on 2026-12-20). With ClickHouse at its **limits**:

| Running next to ClickHouse | Left of 10.1 GiB | Left of 9 GiB |
|---|---|---|
| nothing | 6.2 | 5.1 |
| the lab with one Spark application (3.7) | 2.5 | 1.4 |
| the same, plus Cruise Control (4.5) | 1.7 | 0.6 |
| **a second Spark application as well (7.3)** | **−1.1** | **−2.2** |

So everything fits at once **except a second concurrent Spark application**: `spark.max_concurrent` stays 1 while
ClickHouse runs. The off switch is `replicas: 0`, ClickHouse first and then Keeper; the data stays on the volumes.

### 13. Namespaces and waves
* `clickhouse-system` (operator) and `clickhouse` (everything else).
* **ApplicationSet wave 4**: after RustFS, Keycloak, monitoring, Kafka and Polaris.

| Wave | Elements |
|---|---|
| -2 | prereq: namespaces, Argo CD RBAC, StorageClass |
| 0 | operator, certificates, secrets |
| 1 | Keeper |
| 2 | ClickHouse cluster |
| 3 | access Job |
| 4 | networking, backups, monitoring and Grafana |
| 5 | lake and Kafka: optional, one element each |

* **Keeper has its own wave** (the chart can render each resource alone). The operator doesn't wait for Keeper, and in
  the spike ClickHouse crashed twice until Keeper had a quorum.
* Argo CD health checks for both resources read the `Ready` condition. The operator's webhook writes defaults into
  `spec` (`enableDatabaseSync`, `logger`, `clusterDomain`), so the manifests declare them, to avoid permanent drift.

### 14. What ADDING-A-PRODUCT.md gained (in C.2b)
* Check a new operator's **generated configuration** for open ports and default users, not only its TLS switch.
* Before planning web identity, check that the client's SDK honours a **custom STS endpoint**.
* Check the kind host's **port mappings** before choosing a client port; an SNI listener can share 443.
* `rancher.io/local-path` with `Retain` is enough storage for a tier that restores from RustFS.
* Grafana OSS separates data source access by **organization** only.
* A new tier must be registered in `kind/scripts/quickstart.sh` (size, dependencies, description, URL).
* The ClickHouse row in the ownership-model table (hybrid), and its entry in the list of examples.

### 15. How the build follows ADDING-A-PRODUCT.md
Every item of the [playbook's](../../infrastructure/ADDING-A-PRODUCT.md) checklist, and the step that does it:

| Playbook item | ClickHouse | Step |
|---|---|---|
| Operator product decision | The chart has CRDs, ClusterRoles and webhooks (all kinds the bootstrap ClusterRole already allows). It doesn't create the workload | C.1, in the README |
| Data-plane model | hybrid (decision 3) | C.1, in the README |
| Charts | `clickhouse-operator` and `clickhouse-cluster`, always the same version, vendored; local fixes only in `chart-patches/` | C.1 |
| Images | `images/clickhouse/images.yaml`: operator, server, Keeper, mirrored multi-arch. Values name the mirror with a full version tag. The Grafana plugin image has a `build:` block | C.1, C.2b |
| Prereq bundle | namespaces (wave -3; `clickhouse` has the trust-bundle label), Argo CD RBAC (-2), StorageClass | C.1 |
| ApplicationSet | one static file; its header names the tiers it needs | C.1 |
| Bootstrap values | AppProject destinations, the include list and two health checks, then `helm upgrade argocd` | C.1 |
| Secrets | `scripts/bootstrap/deploy-clickhouse.sh` seeds the kind vault, and does nothing on dev/prod | C.2a |
| TLS | Certificates from `platform-internal-ca` at wave 0 | C.2a |
| Config Job | base and offline tests in `products/clickhouse/access-job/`, SQL payload per environment. A **tracked** Job (`Force=true,Replace=true`), not a Sync hook: as a hook, Polaris's bootstrap Job never ran | C.2a |
| RustFS consumer | the static-key onboarding, once for each user: `clickhouse-backup`, then `clickhouse-lake` | C.2b, C.4 |
| Monitoring | a small chart that renders the ServiceMonitor only if its CRD exists | C.2b |
| Keycloak | roles `clickhouse-admin` and `clickhouse-user`, groups `clickhouse-admins` and `clickhouse-users`, in every realm import; one product-owned client `clickhouse` | C.2b; client in C.3 or C.4, whichever runs first |
| Optional integrations | the lake and Kafka elements come last, alone, with `optional: true` mounts | C.3, C.4 |
| dev/prod | each step adds its own part: ECR images and repositories, gp3 `Retain`, `aws-secrets-manager`, hostnames, zone spread, Pod Identity for S3. A dedicated node group waits for Phase D's measurements | C.1–C.4 |
| Validation | the validation map; CRs checked offline against the CRD schemas with unknown fields rejected | C.1, C.2a |
| Not needed | host sysctls, a new cluster-scoped kind, a scoped AppProject, runtime downloads | |

**Upgrades** go in this order: the operator (both charts and its image), Keeper, then the servers. Take a full backup
first, and never downgrade across a feature release. Every upgrade re-runs C.2a's port and user checks. A server upgrade
that fixes finding 5 also removes the trailing slash and its notes. The README records this, as step 2a asks.

## As built (C.2a, 2026-12-22)
Five things differ from the decisions above. All of them were found and tested on a throwaway local kind cluster:

* **Decision 4, NetworkPolicies: ours replace the operator's** (`networkPolicy.policy: Disabled`). The operator admits
  every pod, in any namespace, that carries the label `clickhouse.com/role: operator`. A pod in `default` with a copied
  label reached 9001, 9002, Keeper's 2281 and its unauthenticated HTTP control port 9123. Policies are additive, so a
  second one can't narrow that.
* **Decision 4, Keeper's Raft port 9234 uses TLS too.** The operator leaves it in plaintext, and it replicates
  everything in Keeper, password hashes included. It is a fifth override (`raft_configuration.secure`).
* **Decision 5, the operator's internal passwords come from ESO as well** (`externalSecret`). The Secret that the
  operator generates is deleted with the `ClickHouseCluster`, and Keeper's data is readable only with the identity in
  it. With another identity both servers crash-looped on their old volumes; with ours, a re-created cluster had all its
  rows and users.
* **Decision 13, networking is in wave 0, not 4.** The policies have to exist before the first pod, and the access Job
  (wave 3) needs the Service and its rule.
* **Decision 5, a role's privileges are one `GRANT … WITH REPLACE OPTION`,** not a first grant followed by others. The
  swap is atomic, so no query sees a role without its privileges.

The verify session on the Mac (arm64, Argo CD) added a sixth:

* **Decision 12, Keeper's memory: a bounded log cache in every environment, and 256 Mi / 384 Mi on kind.** Keeper
  caches recent Raft log entries, by default up to 1 GiB or 200,000 entries, whatever the container's limit is.
  * With 256 Mi, about 70,000 entries were enough. Every Keeper reached 90 % of its limit and refused writes, both
    replicas turned read-only, and the Keepers were OOM-killed in a loop, because a restart loads the same log. Small
    inserts got there within a minute. An idle cluster writes about 12 entries a minute, so it would have taken days.
  * **Nothing reported it:** both custom resources stayed `Ready` and every app `Healthy`. `check.sh` now fails on it,
    and C.2b's alerts are the only sign of it.
  * The cache and the read-ahead per peer are now 16 MiB each. The same load then ran past two snapshots with no
    failed insert (46,600 in 3 minutes) and at most 287 MiB that can't be reclaimed.
  * An idle Keeper holds 175–190 MiB on arm64, against 115 on amd64: its allocator uses 64 KiB pages there. The
    servers match the table (180–205 MiB idle).

## As built (C.3, 2026-12-22)
**The spike passed, so no fallback was needed.** librdkafka in ClickHouse 26.8 gets its token through kgateway and renews
it. Both listeners work: `internal`, and the TLS-passthrough listener. We use **`internal`**, as every in-cluster client
does (ADR 0010): the external broker names don't resolve in the cluster, and all events would pass the one gateway pod.

What the design didn't know. All of it was found and tested on a throwaway local kind cluster:

* **The credentials are server configuration, not SQL.** ClickHouse refuses `sasl.oauthbearer.*` in a named collection
  that is created with SQL. ESO therefore writes a configuration file with one collection per grant. The operator merges
  that Secret into `config.d` (`conf.d` since C.2b), it is optional, and the servers load changes without a restart.
* **Each collection has a name of its own per cluster:** a prefix and a hash with a key from the vault, delivered only to
  the application that uses it. Every key in a collection is locked, nested ones too. The collections `backups` and
  `lake` (C.2b, C.4) follow the same rule. `remote_url_allow_hosts` must also list the Kafka bootstrap address, because
  the Kafka engine obeys it.
* **The Secret must outlive its Kafka tables.** A server that restarts without a collection can't load the table, and
  the whole database refuses DDL on that replica. The Secret is kept when the element is removed (`Orphan`).

## As built (C.2b, 2026-12-22)
Backups, the restore drill, Grafana with single sign-on, metrics and alerts work as decided. What the design didn't know,
all of it found and tested on a throwaway local kind cluster:

* **Decision 10, a backup must be told how much memory it may use.** With ClickHouse's defaults (16 threads, 20 upload
  parts of 16 MiB each per file), backing up 4 GiB filled the 1.5 GiB servers, and every other query failed until it
  ended. Now 2 threads and 4 parts: at most 640 MiB in total, and 64 of 64 queries during a backup succeeded.
* **Decision 10, "incremental" means differential.** Every daily backup is based on the week's full one. A restore reads
  two backups at most, and one broken day doesn't break the next.
* **Decision 10, streaming tables are restored apart.** A restored copy of a Kafka table joins the original's consumer
  group and takes its messages. The drill and restores under a new name leave these tables out.
* **Decision 7, collection names stay out of the logs.** ClickHouse logged them, so `query_masking_rules` now masks them in
  the server log and in `system.query_log`.
* **Decision 7, on EKS the servers' own identity needs a lock too.** ClickHouse 26.8 keeps it out of queries by default,
  but a user could switch it on, and then reach the bucket without the collection. The setting is `CONST` in every profile
  for users. Tested on kind with the key in the servers' environment instead of Pod Identity.
* **All named collections share one volume, in `conf.d`.** The CRD allows one extra mount per path, and C.3 had used
  `config.d` for Kafka. ClickHouse merges both directories, so C.4 only adds a source to the volume.
* **Decision 6, Grafana ignores the whole `org_mapping` until the organization exists,** because role mapping is strict. That
  is the safe direction, and it picks up the new organization within a minute.
* **Alerts:** Argo CD and the custom resources stay Healthy while tables are read-only (found in C.2a's verify), so the
  tier ships alerts for that, for a Keeper at its memory limit and for a missing replica.

The verify session on the Mac (arm64, Argo CD, 2026-12-23) confirmed all of it, and added one thing: an alert on the last
*successful* backup is silent when no backup has ever succeeded, because the series doesn't exist yet. It now counts from
the CronJob's creation until then.

## As built (C.4, 2026-12-23)
Lake access and SQL clients work as decided, and **no fallback was needed**: Polaris accepts ClickHouse's Keycloak token,
and with the trailing slash both replicas read Iceberg tables over HTTPS with the platform CA. Without the slash every
read is still a 404. Spark's own smoke job passes with it. What the design didn't know, all of it found and tested on a
throwaway local kind cluster:

* **Decision 7, the lake has its own Job.** Creating the database `lakehouse` calls Polaris at once, so in the access Job
  a missing Polaris would have stopped users and roles too. The Job signs in to each server instead of using
  `ON CLUSTER`, which left the client secret in Keeper in plaintext, readable by `clickhouse_admin`.
* **Decision 7, a lost replica depends on the lake database.** The operator copies every such database to a joining
  replica and gives it no traffic until that has worked. It first failed because the operator's user lacked the beta
  switch `allow_database_iceberg`, now on in the `default` profile. It still needs Polaris at that moment. The way out is
  to drop `lakehouse`, which stores nothing (README §13).
* **Decision 7, the static key reads only `delta/`,** not the whole bucket. With `warehouse/`, `s3()` would read the files of
  every Iceberg table and bypass the grants per namespace. The fallback of decision 7 would need `warehouse/` as well.
* **Decision 7, on EKS a role instead of the servers' own identity.** C.2b's lock makes ClickHouse refuse that identity in a
  user's `s3()`, also through a named collection. A role that the servers assume is allowed, so Terraform has a
  read-only role for `delta/`. Its ARN isn't secret, so it needs an external ID before other people's applications
  run there (AUTH.md §7).
* **Decision 7, `remote_url_allow_hosts` lists buckets, not only hosts:** RustFS is allowed for two buckets only. An offline
  test compares the list with every address that the tier uses.
* **Delta tables aren't included.** `deltaLake()` uses its own TLS library, which doesn't trust the platform CA on kind, and
  the older reader returned 0 rows for a table with deletion vectors, without an error.
* **Decision 6, Envoy has two timeouts.** Besides the 15 seconds for a request, it cuts one that sends nothing for 5
  minutes. A `TrafficPolicy` raises that as well.
* **Decision 6, `SET ROLE` keeps the reader's limits,** because limits are applied at sign-in. People sign in as readers and
  switch the admin's rights on. We keep it that way: `platform_admin` is there for the rare long query.
* **Decision 5, the access Job failed on an empty cluster.** Each statement may reach the other server, which didn't know the
  new user yet. It now retries exactly that error. This was an old bug of C.2a that an update of a running
  cluster hides.

The verify session on the Mac (arm64, Argo CD, 2026-12-23) confirmed all of it, with the Spark workflow in Argo Workflows and
DBeaver itself. It added one thing: ClickHouse hides the tables of a data lake catalog in `system.tables`, so DBeaver showed
an empty `lakehouse`. Personal users now have `show_data_lake_catalogs_in_system_tables` on.

## Consequences
* ClickHouse can be added, and removed again, without rebuilding kind.
* We carry overrides of an alpha operator: interserver HTTPS and its liveness probe, Raft TLS, Keeper's cache limits, the
  locked `default` user, our own NetworkPolicies and the RBAC patch. Every operator upgrade must re-run C.2a's port and user checks.
* Changes to users, grants or named collections are platform PRs. SQL changes made by hand are overwritten or drift.
* On kind there are two more static keys to rotate. EKS has none.
* A shared Polaris setting carries a workaround for ClickHouse (the trailing slash) until the servers have the fix.
* An open upstream bug (ClickHouse/clickhouse-operator#392) can make a restarted replica fail to recognize itself in
  distributed queries. Single-shard queries aren't affected.

## Verification
**Throwaway local kind v1.37 cluster, 2026-12-22** (amd64, deleted afterwards): operator 0.0.9, ClickHouse and Keeper
26.8.73.10, cert-manager, kgateway 2.5.2, RustFS 1.0.7, Polaris 1.8.0.

| Check | Result |
|---|---|
| Cluster with every override in decisions 4, 5 and 12 | `Ready` |
| 3M rows inserted on replica 0 | read back on replica 1 |
| Replica 1 deleted during inserts | 40 of 40 inserts succeeded; equal counts afterwards |
| Keeper leader deleted during inserts | 12 of 12 inserts succeeded |
| Port 9009 | answers over HTTPS, not over HTTP |
| Client pod to 8123, 9000, 9001, 9002, 9009, 9363; unlisted pod to 8443, 9440 and Keeper's client, control and metrics ports | all blocked |
| `default` with the right password from another pod, or through the gateway | refused |
| A reader's `INSERT` | refused |
| Iceberg through `DataLakeCatalog`: unmodified / trailing slash / static key | **404** / works / works, on both replicas |
| Iceberg write, `s3()` write, another bucket, overriding the collection's URL | all refused |
| Full and incremental backup, restore under a new name | equal counts on both replicas |
| Native TLS by SNI and HTTPS re-encryption on the same port 443 | both work |

**Mac cluster, read-only:** memory, StorageClasses, gateway listeners, Gateway API kinds, 143/143 Synced/Healthy.

**Not tested yet, so each step must check it:**
* C.1: the namespaced RBAC patch; the chart under Argo CD.
* C.2a: done. arm64 memory is in "As built"; a renewed certificate is loaded without a restart, by the servers and
  Keeper.
* C.2b: done. The Grafana organization mapping works, without a restart of Grafana.
* C.3: done. OIDC from the Kafka engine works, token renewal included, also on arm64 and with the Mac's Let's Encrypt
  gateway certificate.
* C.4: done, also with DBeaver, the Spark workflow in Argo Workflows and arm64.
* Phase D: Pod Identity, and the role for the lake.

## References
* Operator: [ClickHouse/clickhouse-operator](https://github.com/ClickHouse/clickhouse-operator) v0.0.9
  (`internal/controller/clickhouse/templates/`, `docs/guides/`)
* ClickHouse v26.8.73.10-lts: `src/IO/S3/Credentials.cpp`, `src/Databases/DataLake/`; the SDK fork's
  `AWSHttpResourceClient.cpp`
* workloads `examples/11-kafka-markets/DESIGN.md` §7.6 and §8
* `infrastructure/AUTH.md` §3.8 and §4.12; `platforms/polaris/README.md`; `platforms/rustfs/README.md`
* Roadmap: Phase C in [PLAN.md](../roadmap/PLAN.md)
