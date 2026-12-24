# ClickHouse platform

Open-source ClickHouse is the platform's shared **analytics database**: a sink for event streams, and a fast SQL engine
over the data lake. The design and the reasons behind it are in
[ADR 0009](../../docs/adr/0009-clickhouse-product-design.md). This page says what runs today and how to operate it.

| Part | Status |
|---|---|
| Operator, CRDs, namespaces, StorageClass (kind, dev, prod) | Step C.1 |
| Shared cluster: 3 Keepers, 2 servers, TLS, access control, NetworkPolicies (kind, dev, prod) | Step C.2a |
| Backups and restore, metrics, alerts, dashboards, Grafana SSO (kind, dev, prod) | Step C.2b |
| Kafka ingestion, and the grant for an application (kind, dev, prod) | Step C.3 |
| Data lake access, desktop SQL clients (kind, dev, prod) | Step C.4 |

## 1. Alpha operator and the Altinity fallback

**The operator is alpha software.** The platform uses the
[ClickHouse Operator](https://github.com/ClickHouse/clickhouse-operator) from ClickHouse Inc. (Apache-2.0). It is
pre-1.0 (`v0.0.9`, first released in 2026), and its API is `clickhouse.com/v1alpha1`. An upgrade may change the CRDs or
the configuration it generates. The owner accepted this, with Altinity's operator as the fallback.

**What contains the risk:**
* The data doesn't depend on the operator. It is ordinary `ReplicatedMergeTree` tables on volumes with
  `reclaimPolicy: Retain`, with native ClickHouse backups in S3 (§10).
* Clients use our own Service, `clickhouse`, never a name that the operator generates.
* What we override in the generated configuration is listed in §4, and `scripts/clickhouse/check.sh` tests it (§7).
* The operator can only touch the namespaces it watches (§3).
* Versions are pinned, and each upgrade moves one operator version at a time (§8).

**Leave for the [Altinity operator](https://github.com/Altinity/clickhouse-operator) when one of these happens:**
* a CRD change has no migration path;
* a data-loss bug stays open for more than one release;
* there is no release for six months.

**How to move.** The API groups differ (`clickhouse.com` and `clickhouse.altinity.com`), so both operators can run at
the same time. These steps haven't been rehearsed:
1. Take a backup, and check that it restores (`restore.sh drill`, §10).
2. Add the Altinity operator as its own chart, watching a new namespace, by the same
   [playbook](../../infrastructure/ADDING-A-PRODUCT.md).
3. Create a Keeper ensemble and a cluster there, with the same ClickHouse version, shards and replicas.
4. Run the access Job against it. Users, roles and grants come from Git, not from the backup.
5. Stop the writers, take a last backup, and `RESTORE` it on the new cluster. Compare the row counts.
6. Point the `clickhouse` Service at the new cluster and start the writers. If it goes wrong, point it back.
7. Remove the old cluster, then this operator. The old volumes stay until you delete them.

## 2. Product decisions

**Operator** (the playbook's
[operator product decision](../../infrastructure/ADDING-A-PRODUCT.md#operator-product-decision-required-before-editing-files)):

| Question | Answer |
|---|---|
| CRDs or cluster RBAC in the chart? | 2 CRDs (`ClickHouseCluster`, `KeeperCluster`), 2 webhook configurations, and 2 ClusterRoles for the metrics endpoint only (check a caller's token; read `/metrics`). The bootstrap ClusterRole already allows every kind |
| Does the chart create the workload? | No. The companion chart `clickhouse-cluster` renders the custom resources |
| Wave 0 | the operator and its CRDs, in `clickhouse-system` |
| Later waves | certificates, secrets and networking (0), Keeper (1), the servers (2), the access Job (3), backups and monitoring (4), Kafka ingestion, lake access and the gateway routes (5, optional), in `clickhouse`; the Grafana Job (4) in `monitoring`; the Keycloak client (5) in `keycloak` |
| Images | operator, server and Keeper; the Jobs reuse the mirrored `python`; the Grafana plugin is platform-built |
| Namespaces | `clickhouse-system` (operator), `clickhouse` (data plane) |

**Data plane: hybrid.** One platform-shared cluster, `clickhouse/clickhouse`, serves everyone. A consumer gets a
database, users and network access through a platform PR
([ADR 0010](../../docs/adr/0010-data-plane-grants-for-application-namespaces.md)). An application that needs isolation
can run its own cluster from the same chart, in its own namespace. That costs at least 5 pods, because every cluster
needs its own Keeper. To allow it, a platform PR adds the namespace to:
* `controller.watchNamespaces` in `operator-values.yaml`;
* `prereq/namespaces.yaml` and `prereq/argocd-rbac.yaml`, because the chart renders a Role there;
* `project.destinationNamespaces` in the bootstrap values.

**Storage:** `clickhouse-local-path` on kind (the built-in provisioner with `Retain`; it needs no kind rebuild, and a
rebuild loses the data, but not the backups), `clickhouse-gp3-retain` on dev and prod.

## 3. The operator

| | |
|---|---|
| Charts | `clickhouse-operator` and `clickhouse-cluster` `0.0.9`, always the same version |
| Images | [images/clickhouse/images.yaml](../../infrastructure/images/clickhouse/images.yaml): operator `v0.0.9`, server and Keeper `26.8.73.10` (LTS) |
| Values | `infrastructure/environments/<env>/clickhouse/operator-values.yaml` |
| ApplicationSet | `<env>-clickhouse`, wave 4 |

* **Least privilege.** Upstream offers a ClusterRole that reads and writes Secrets in every namespace, or a Role in the
  operator's own namespace only, which can't manage a cluster anywhere else. Our
  [chart patch](../../infrastructure/chart-patches/clickhouse-operator/0001-manager-role-per-watched-namespace.patch)
  renders the Role into each watched namespace instead. The operator can't read a Secret anywhere else, not even in
  `clickhouse-system`.
* **A cluster in a namespace that isn't watched is ignored.** The resource never gets a status, and nothing reports an
  error.
* **Webhooks** default and validate the custom resources. They use `failurePolicy: Ignore`, so while the operator is
  down an invalid resource is accepted. The operator then reports `SpecValid: False`, and Argo CD shows `Degraded`.
* **Certificates** for the webhooks and the metrics endpoint come from `platform-internal-ca`.
* **Metrics** are on `:8080` over HTTPS and need a token with the ClusterRole `clickhouse-operator-metrics-reader`.
  Prometheus has it (§12).
* **Version checks are off**, so the operator doesn't call home.
* **Argo CD health:** both custom resources are Healthy when their `Ready` condition is true for the current spec. That
  includes a cluster scaled to zero, which is the off switch.
* **Never set `crd.enabled: false`.** Argo CD keeps CRDs when an Application is deleted, but it prunes a CRD that
  disappears from the rendered chart, whatever `helm.sh/resource-policy: keep` says. Kubernetes then deletes every
  cluster of that kind. The volumes stay.

## 4. The shared cluster

| | |
|---|---|
| Servers | `ClickHouseCluster` `clickhouse`: 1 shard, 2 replicas, one per node (per zone on EKS) |
| Keeper | `KeeperCluster` `clickhouse`: 3 nodes, a quorum of 2 |
| Address | `clickhouse.clickhouse.svc.cluster.local`: 8443 (HTTPS), 9440 (native TLS). No plaintext port |
| CA | `platform-internal-ca`, in the ConfigMap `platform-ca-bundle` of labelled namespaces |
| Files | `environments/<env>/clickhouse/`: `keeper-values.yaml`, `cluster-values.yaml`, `manifests/` |

```
 listed namespaces ─┐                    ┌─ server 0-0 ─┐ 9009 HTTPS (parts)
 kgateway (§14)     ├─ TLS 8443, 9440 ─► │              ├──────────────────
 platform Jobs     ─┘  Service clickhouse└─ server 0-1 ─┘ 9001 plaintext (distributed queries)
                                                │ TLS 2281
 operator (clickhouse-system) ── 9001, 9002 ─►  ▼
                                    Keeper 0 ── 1 ── 2   Raft 9234, TLS
```

**What the platform overrides** in the configuration that the operator generates. Without these, the cluster works but
isn't safe:

| Operator default | Ours |
|---|---|
| Replicated parts (9009) cross the network over plain HTTP, even with `tls.required` | HTTPS |
| Keeper's Raft traffic (9234) is plaintext, and it carries everything Keeper stores, password hashes included | TLS, verified against the platform CA |
| `default` has `GRANT ALL`, and no password unless you set one | a password, and sign-in from inside the pod only |
| The operator's NetworkPolicies admit any pod, in **any** namespace, that has the label `clickhouse.com/role: operator` | switched off; `networking.yaml` admits that label from `clickhouse-system` only |
| The operator generates the cluster's internal passwords in a Secret that is deleted with the custom resource. Keeper's data is unreadable without them, so a re-created cluster crash-loops on its old volumes | `clickhouse-cluster-secrets`, from ESO |
| TLS 1.0 and 1.1 aren't switched off in the configuration | TLS 1.2 or newer |
| Keeper caches up to 1 GiB of its log in memory, whatever its memory limit is. When it gets near the limit it refuses writes, and every table turns read-only | 16 MiB |

**Ports 9001 and 9002 stay plaintext**, because the operator connects to them. Only the servers and the operator can
reach them. The rest of the port table is in the header of `networking.yaml`.

**Tables.** Create them `ENGINE = ReplicatedMergeTree` without arguments, in a `Replicated` database. The DDL then runs
on both replicas by itself. Choose `ORDER BY` for the queries, partition by day or month, and set a TTL. A
`Replicated` database without arguments can only be created `ON CLUSTER default`.

**Inserts** succeed while one replica is down, and the replica catches up when it returns. A client may see one refused
connection when a server pod stops, so it should retry. A retry is safe: an insert with exactly the same rows as a recent
one is dropped, on either replica. So two genuine inserts with identical rows also count once. Give each row an ID or
a timestamp.

**Batch the inserts.** Every insert into a replicated table writes to Keeper and leaves entries there for 8 minutes, one
row or a million. Send batches, or leave `async_insert` on (the default of the owner roles), which batches on the
server. Without it, 260 single-row inserts per second for 3 minutes took a Keeper on kind to 287 of its 384 MiB.

## 5. Users, roles and limits

**SQL in Git is the source of truth:** `environments/<env>/clickhouse/manifests/access/files/*.sql`. The Job
`clickhouse-access` runs it as `platform_admin` whenever the SQL or the script changes. It revokes a privilege that
someone granted by hand to one of these roles, and it logs a warning for a user or role that isn't in Git.

| User | Defined in | Signs in from | Purpose |
|---|---|---|---|
| `default` | server configuration | inside the pod only | `kubectl exec … clickhouse-client` |
| `operator` | server configuration (the operator) | anywhere it can connect; generated password | management |
| `platform_admin` | server configuration (ours) | allowed clients | access Job, break-glass |
| `platform_smoke` | SQL | allowed clients | `scripts/clickhouse/check.sh` |
| `platform_backup` | SQL | allowed clients | CronJob `clickhouse-backup` (§10) |
| `grafana` | SQL | allowed clients | Grafana's data source, shared by its users (§11) |
| `steve` | SQL (`15-people.sql`) | allowed clients | a person, with DBeaver or `clickhouse-client` (§14) |

| Role | May | Limits on kind |
|---|---|---|
| `clickhouse_reader` | `SELECT` on the databases and Iceberg namespaces it lists, and `s3()` on the lake (§13). Not `system.*`, because `query_log` shows other users' queries | 512 MiB and 60 s per query; 10,000 queries and 30 minutes of execution per user and hour |
| `clickhouse_admin` | all data and DDL. No users or grants, and no external source (`url`, …) except reading the lake (see below) | 1 GiB and 600 s per query, as defaults |
| `clickhouse_backup` | back up every database. It can't read a table or restore | none |
| `<database>_owner` | tables and views inside its own database, not the database itself. With a Kafka grant, also Kafka tables | 512 MiB per query; 120 s, up to 600 s; server-side batching of small inserts (`async_insert`) |

Users can't raise the limits of `clickhouse_reader` and of the owner roles. These aren't Keycloak users: open-source
ClickHouse can't check a Keycloak token. Single sign-on is through Grafana (§11). People with a desktop client have a personal SQL user (§14).

**Engines and named collections.** What limits an application that can create tables:
* **A collection with credentials gets a generated name.** The Kafka, backup and lake collections have one (§9, §10, §13),
  and only its user receives it. ClickHouse logs the names, so the servers mask them in their log and in
  `system.query_log` (`query_masking_rules` in `cluster-values.yaml`): add the new prefix there.
* **The servers' cloud identity (EKS) stays out of queries.** ClickHouse refuses it by default, but a user could switch it
  on. `s3_allow_server_credentials_in_user_queries = 0 CONST` in both profiles prevents that. Keep it in every profile
  that you add.
* **The servers connect only to the hosts and buckets in `remote_url_allow_hosts`** (`cluster-values.yaml`), whoever asks:
  Keycloak, Polaris, the Kafka bootstrap address, and two buckets. An integration with another address needs an entry
  there. `UNACCEPTABLE_URL` is the error without one.

**Add an application** (the ClickHouse grant of
[ADR 0010](../../docs/adr/0010-data-plane-grants-for-application-namespaces.md)). It is one platform PR, for each
environment. `app` is the application's database and user, and `ex-app` its namespace:

1. **Database, role and user:** copy `20-platform-smoke.sql` to `30-app.sql`, replace `platform_smoke` and
   `platform-smoke` with the new name, and list the file in `access/kustomization.yaml`. Without Kafka, also remove the
   line with `NAMED COLLECTION`.
2. **Password:** add the key `app-password` to `scripts/bootstrap/deploy-clickhouse.sh` (kind) or to the Secrets Manager
   entry (dev, prod), and an entry `app` to `clickhouse-access-passwords` in `external-secrets.yaml`.
3. **Credentials for the application:** add the block below to `external-secrets.yaml`. The Role lets the application's
   External Secrets account read this one Secret, and nothing else in `clickhouse`.
4. **Network:** add `ex-app` to the policy `clickhouse-clients` in `networking.yaml`.
5. If people may read it, add the database to the grant of `clickhouse_reader` in `10-platform.sql`.
6. **Kafka ingestion**, if it needs that: §9.

```yaml
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: clickhouse-user-app
  namespace: clickhouse
spec:
  refreshInterval: "15m"
  secretStoreRef:
    name: clickhouse-local # dev, prod: aws-secrets-manager (ClusterSecretStore)
    kind: SecretStore
  target:
    name: clickhouse-user-app
    creationPolicy: Owner
    deletionPolicy: Retain
    template:
      engineVersion: v2
      mergePolicy: Replace
      data:
        username: app
        password: "{{ .password }}"
        # Only with a Kafka grant: the full name of its collection.
        kafka-collection: '{{ printf "kafka_app_%s" (printf "%s/kafka_app" .salt | sha256sum | trunc 32) }}'
  data:
    - secretKey: password
      remoteRef:
        conversionStrategy: Default
        decodingStrategy: None
        metadataPolicy: None
        key: clickhouse-local-vault # dev, prod: archistrate-<env>/clickhouse
        property: app-password
    - secretKey: salt
      remoteRef:
        conversionStrategy: Default
        decodingStrategy: None
        metadataPolicy: None
        key: clickhouse-local-vault
        property: collection-name-salt
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: clickhouse-user-app
  namespace: clickhouse
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "watch"]
    resourceNames: ["clickhouse-user-app"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: clickhouse-user-app
  namespace: clickhouse
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: clickhouse-user-app
subjects:
  - kind: ServiceAccount
    name: external-secrets-clickhouse
    namespace: ex-app
```

**A user per workload.** `30-ex11-markets.sql` (kind) is a grant with four: the owner, a consumer that may only `INSERT`
into its own table, the Kafka Connect sink (below), and a read-only console. `GRANT … TO <user>` works before the table exists. Each user gets its own
`ExternalSecret`, and the Role lists all of them.

**What the application does,** in its own namespace: a ServiceAccount `external-secrets-clickhouse`, a `SecretStore` for
the remote namespace `clickhouse`, and an `ExternalSecret` that copies `clickhouse-user-app`. It connects to
`clickhouse.clickhouse.svc.cluster.local`, port 8443 (HTTPS) or 9440 (native), and trusts `platform-ca-bundle` (the
namespace label `platform.archistrate.dev/trust-bundle: "true"`). It creates its own tables, and drops them on teardown.
`check.sh --grant` does all of this for a scratch application.

**Retries without duplicates.** Send each batch with `insert_deduplication_token` and `async_insert = 0`: the profile
`application` turns asynchronous inserts on, and the server would then merge several batches. ClickHouse forgets a token
after an hour by default. If a retry can come later, set `replicated_deduplication_window_seconds` on the table.

**The Kafka Connect sink, and `KeeperMap`.** ClickHouse's own sink connector (the first user is the Kafka lab) can keep its
offsets in a table with the engine `KeeperMap`: a few rows inside ClickHouse Keeper, for its `exactlyOnce` mode.
* The server setting `keeper_map_path_prefix` (`cluster-values.yaml`) allows the engine. Adding it restarted the two
  servers one after the other, within a minute.
* **Grants.** The owner gets `TABLE ENGINE ON KeeperMap` and creates the table. The connector's user gets
  `SELECT, INSERT, CREATE TABLE` on it: the connector runs `CREATE TABLE IF NOT EXISTS` at every start, and its task
  fails without the privilege. It also needs `INSERT` on its data table.
* **`async_insert = 0` for that user.** The connector turns it off for its rows but not for its state, which would then
  wait for the server's buffer twice per batch.
* **Every insert writes to Keeper twice more.** Let the connector collect records first (`fetch.min.bytes`,
  `fetch.max.wait.ms`). Keep other data out of `KeeperMap`: Keeper holds it in memory.
* **The path is not protected.** Any role with this engine can open any path below the prefix, so start it with the
  database's name, and don't put secrets there.
* **Drop the table together with the topic.** Otherwise the connector takes a new topic's first records for old ones.
* It isn't exactly-once in every crash. The lab's experiment A3 shows when it isn't (workloads
  `examples/11-kafka-markets/DESIGN.md` §7.6).

**Remove a user:** replace its statements with `DROP USER IF EXISTS <name>;`. Deleting the lines isn't enough. After
the Job has run, delete that statement too.

## 6. Operate

**SQL as `default`**, for a look at the system tables:

```bash
kubectl -n clickhouse exec -it clickhouse-clickhouse-0-0-0 -- clickhouse-client
```

| Table | Shows |
|---|---|
| `system.replicas` | replication state per table: `is_readonly`, `active_replicas`, `queue_size` |
| `system.replication_queue` | what a replica still has to fetch or merge, and the last error |
| `system.quota_usage`, `system.settings_profile_elements` | limits |
| `system.query_log` | queries of the last 3 days (kind) |

* **Certificates** renew by themselves. The servers and Keepers load a new one without a restart, usually within two
  minutes.
* **Rotate the password of an SQL user:** change it in the vault, wait until ESO has copied it (15 minutes, or annotate
  the ExternalSecret), and delete the Job `clickhouse-access`. Argo CD re-creates it.
* **Rotate `default` or `platform_admin`:** change it in the vault, wait for ESO, then delete the server pods one at a
  time, waiting for `Ready` in between. The servers read these passwords only at start, so until then the access Job
  can't sign in.
* **Rotate the Keycloak client secret** (`oidc-client-secret`): change it in the vault and wait until ESO has copied it to
  `clickhouse-kafka-config`, `clickhouse-lake-job` and `keycloak/clickhouse-oidc-client`. When Keycloak accepts the new
  secret (up to a minute later), run `scripts/bootstrap/sync-keycloak-realm.sh <env>`: the Keycloak operator removes the
  client's realm role with every change, and Polaris then answers 403. Delete the Job `clickhouse-access-lake`, so that
  the lake gets the new secret. Then restart the server pods, one at a time.
  Running consumers keep the old secret and stop when their token expires (5 minutes). The events wait in Kafka.
* **Never change `keeper-identity-password` or `named-collections-key`.** Keeper's data is readable only with the
  values that wrote it.
* **Off switch:** `replicas: 0` in `cluster-values.yaml`, and after that in `keeper-values.yaml`. The volumes stay. Turn
  them on in the opposite order.
* **Deleting the custom resources keeps the volumes.** A re-created cluster with the same names finds its data, users
  and roles again.

## 7. Checks

```bash
scripts/clickhouse/check.sh              # ports, TLS, NetworkPolicies, users, limits, replication (about 2 minutes)
scripts/clickhouse/check.sh --failover   # also deletes a server pod and the Keeper leader while inserts run
scripts/clickhouse/check.sh --kafka      # also the Kafka smoke pipeline, and attempts to redirect its credentials
scripts/clickhouse/check.sh --grant      # also a scratch application with the grant of §5: what it can and can't do
scripts/clickhouse/check.sh --backup     # also a backup and the restore drill (§10), and who can't reach the backups
scripts/clickhouse/check.sh --grafana    # also a query through Grafana's organization ClickHouse (§11)
scripts/clickhouse/check.sh --lake       # also Iceberg and Parquet reads, and what must be refused (§13)
scripts/clickhouse/check.sh --routes     # also the sign-in through kgateway, HTTPS and native TLS (§14)
```

**Argo CD doesn't show everything.** `kind-clickhouse-cluster` is `Healthy` as soon as every shard has one ready replica,
and stays so when Keeper refuses writes. The check script finds both, and so do these:

```bash
kubectl -n clickhouse get clickhousecluster,keepercluster   # ready replicas
kubectl -n clickhouse exec clickhouse-clickhouse-0-0-0 -- clickhouse-client -q \
  "SELECT database, table, is_readonly, active_replicas, total_replicas FROM system.replicas"
```

The options can be combined. The script starts three small probe pods and one table in `platform_smoke`, and removes them
at the end (with `--grant`, also the namespace `ch-check-app` and its database). Run it with every option after every
upgrade: an operator version can undo one of the overrides in §4 without any error.

The operator and Argo CD:

```bash
kubectl -n argocd get app -l argocd.argoproj.io/tier=clickhouse
kubectl -n clickhouse-system logs deploy/clickhouse-operator-controller-manager | grep -i forbidden   # expect nothing

# The operator's Secret access: yes for clickhouse, no everywhere else.
SA=system:serviceaccount:clickhouse-system:clickhouse-operator-controller-manager
for ns in clickhouse clickhouse-system argocd keycloak kafka; do
  echo "$ns: $(kubectl auth can-i get secrets -n "$ns" --as="$SA")"
done
kubectl auth can-i list secrets -A --as="$SA"   # no
```

Offline tests of the three Jobs, and of every environment's SQL and Secrets:

```bash
for job in access-job backup-job grafana-job; do
  python3 -m unittest discover -s "infrastructure/products/clickhouse/$job/tests"
done
```

## 8. Upgrades

The order is **operator, then Keeper, then the servers**. The commands are in
[UPGRADING.md](../../infrastructure/UPGRADING.md#special-case--clickhouse-alpha-operator--cluster-chart).

* **Operator:** one version at a time. Read the release notes and the CRD diff first. The CRDs are chart templates, so
  Argo CD applies them with the chart. Stay on `v1alpha1` until a release serves `v1alpha2` and documents the
  migration.
* **ClickHouse and Keeper:** stay on the LTS line and take a patch monthly, or sooner for a security fix. Take a
  backup first (`restore.sh backup`). Never downgrade across a feature release.
* After an operator upgrade, compare the ports in `networking.yaml` with `templateNetworkPolicy` in the operator's source
  (`internal/controller/{clickhouse,keeper}/templates.go`): our policies replace the operator's.
* After every upgrade, run `scripts/clickhouse/check.sh --failover --kafka --grant --backup --grafana --lake --routes`
  (§7).
* **Remove the workaround for Iceberg** when the servers run a version with the fix for
  [ClickHouse/ClickHouse#136141](https://github.com/ClickHouse/ClickHouse/issues/136141): 26.11, 26.12, or a later 26.8
  patch. It is the slash at the end of `endpoint` in `environments/kind/polaris/manifests/config/files/polaris.json`.
  Without it, 26.8.73.10 answers every Iceberg read with a 404. Its notes are in the header of the `kustomization.yaml`
  next to it, in the [Polaris README](../polaris/README.md), and here. Afterwards run `check.sh --lake` and the workflow
  `spark-platform-smoke`.

## 9. Kafka ingestion

```
 topic ─► Kafka table (one consumer group) ─► materialized view ─► ReplicatedMergeTree table
          on both replicas, which share the partitions                 the rows are on both replicas
```

| | |
|---|---|
| Identity | Keycloak client `clickhouse` = KafkaUser `clickhouse`, for the whole cluster ([AUTH.md §4.13](../../infrastructure/AUTH.md)) |
| Brokers | the in-cluster listener `internal` (:9096), `SASL_SSL` with OAUTHBEARER |
| Token | from `https://iam.<domain>`, through kgateway: the brokers accept only that issuer |
| Configuration | `kafka-integration.yaml` → Secret `clickhouse-kafka-config` → a file in the servers' `conf.d`, with one named collection per grant |
| Without the kafka tier | only the Application `<env>-clickhouse-kafka` is unhealthy. The Secret is optional for the servers |

**Request a Kafka grant.** Do §5 first. Then, in the same PR:
1. **Collection:** add a line to `$grants` in `kafka-integration.yaml`: the collection `kafka_app`, its topics
   (comma-separated) and its consumer group, `clickhouse.app`. Use one collection for each Kafka table, because two
   tables with the same group would share the partitions.
2. **ACLs:** add the topics to KafkaUser `clickhouse` in `kafka/manifests/cluster/kafka-user.yaml`, with `Read` and
   `Describe`. The groups are covered by the prefix `clickhouse.`.
3. **Role:** keep the line `NAMED COLLECTION ON kafka_app_*, TABLE ENGINE ON Kafka` in the application's SQL file.
4. Run the offline test (§7). It compares the three places.

**Use it.** The application reads the full collection name from its Secret (`kafka-collection`). ClickHouse adds a new
collection within about 2 minutes, without a restart.

```sql
CREATE TABLE app.events (event_id UUID, ts DateTime64(3), price Float64)
  ENGINE = ReplicatedMergeTree PARTITION BY toYYYYMMDD(ts) ORDER BY (ts, event_id) TTL toDateTime(ts) + INTERVAL 7 DAY;

CREATE TABLE app.events_queue (event_id UUID, ts DateTime64(3), price Float64)
  ENGINE = Kafka(kafka_app_<hash>, kafka_format = 'JSONEachRow') SETTINGS kafka_num_consumers = 1;

CREATE MATERIALIZED VIEW app.events_mv TO app.events AS SELECT * FROM app.events_queue;
```

* **The view starts the consumption,** and dropping it stops it. The group's offsets stay in Kafka, so a table that is
  created again continues where the last one stopped. That takes up to 45 seconds, until Kafka has given up on the old
  consumer. Meanwhile the server logs `Can't get assignment`.
* **At least once.** A crash between the insert and the offset commit writes a block again (measured in K.7a: 303 of
  65,185 rows, while every broker restarted several times). Keep an event ID, and count or deduplicate by it.
* **Parallelism:** every replica runs `kafka_num_consumers` consumers. Keep the total at or below the number of
  partitions.
* **The topic, group, brokers and credentials are fixed** by the collection. ClickHouse answers `Override not allowed` to
  a table that changes them.
* **Broken messages** stop the consumption by default. `kafka_handle_error_mode = 'stream'` puts them in the virtual
  columns `_error` and `_raw_message` instead.

**Look at it:** `SELECT table, assignments.partition_id, num_messages_read, last_commit_time, exceptions.text FROM
system.kafka_consumers`, on each replica. Consumer lag is in the Kafka dashboards.

**Remove a grant** in this order: the application drops its views and Kafka tables, and then a platform PR removes the
collection. **Never delete the Secret `clickhouse-kafka-config`, or a collection, while a Kafka table uses it.** After its
next restart, that server can't load the table, and the whole database refuses DDL there. To recover, restore the
Secret and restart the pod. The Secret therefore stays when the Application is removed.

## 10. Backups and restore

ClickHouse backs itself up to S3 with `BACKUP DATABASE … ON CLUSTER`. The CronJob `clickhouse-backup` runs it every day at
02:30 UTC for every `Replicated` database, so an application's database is included without any setup.

| | |
|---|---|
| Bucket | kind: RustFS `clickhouse-backups`. dev, prod: `archistrate-<env>-clickhouse-backups` |
| Schedule | a full backup every 7 days, and a differential one on the other days, always based on that week's full one |
| Kept | whole weeks: 2 on kind and dev, 5 on prod (`KEEP_CHAINS`) |
| Not included | users, roles and grants: they come from Git (§5) |
| Files | `products/clickhouse/backup-job/`, `environments/<env>/clickhouse/manifests/backups/` |

```bash
scripts/clickhouse/restore.sh list                               # what there is
scripts/clickhouse/restore.sh backup app                         # now, for example before a risky change
scripts/clickhouse/restore.sh drill app                          # does the newest backup restore?
scripts/clickhouse/restore.sh restore app --as app_copy          # next to the original
scripts/clickhouse/restore.sh restore app --backup full-<time>   # an older one, in place
```

Each command runs as a Job in the cluster. Restores and drills sign in as `platform_admin`.

**The restore drill** restores into a scratch database, compares the row counts on both replicas with those of the
backup, and drops the scratch database. It needs as much free disk as the database. Run it after every upgrade, and once
a month: a backup that nobody has restored is only a hope.

**Get some rows or a table back:** restore under another name, copy what you need
(`INSERT INTO app.t SELECT … FROM app_copy.t`), then `DROP DATABASE app_copy ON CLUSTER default SYNC`.

**Get a database back in place:** drop its tables first (the script refuses to touch existing ones), or drop the database.
Stop the writers before that.

**After a lost cluster** (on kind, after a rebuild):
1. Let Argo CD finish. The access Job has created the users and the empty databases.
2. `scripts/clickhouse/restore.sh restore --all`. Do it before applications create their tables again.
3. Events that Kafka tables read after the backup are not in it. The group's offsets are in Kafka, so to read them again,
   reset the group `clickhouse.<app>` to the time of the backup before the restore.

**Streaming tables** (Kafka engine tables, and the views that read from them) are in the backup, but handled apart. A copy
of one would join the consumer group of the original and take its messages. So a restore under another name and the drill
leave them out, and a restore in place creates them last.

**`KeeperMap` tables** (§5) keep their rows in Keeper, at a path that a copy would share with the original. ClickHouse
refuses to restore over those rows, so a restore under another name and the drill leave these tables out too.

**Memory.** A backup buffers its uploads in the server: up to `backup_threads` × 4 × 16 MiB. With ClickHouse's defaults, a
4 GiB backup filled the 1.5 GiB servers on kind, and every query failed until it ended. `backup_threads` in
`cluster-values.yaml` is therefore 2 on kind, 4 on dev and 8 on prod: 130, 260 and 510 MiB.

**The collection has a generated name** (`backups_<hash>`, §5). Don't print it. To change it, change `collection-name-salt`, but not while Kafka tables exist
(§9). Older backups stay usable.

**When a database is gone for good,** its backups stay, and the CronJob logs a warning each day. Delete them with
`restore.sh delete <database>`.

**When a backup fails,** the alert `ClickHouseBackupMissing` fires after 36 hours. Look at
`kubectl -n clickhouse logs job/<name>`. A backup needs both replicas: it waits for one that is down, and goes on when it
returns. A failed backup has no manifest, is never used, and
is deleted after a day.

## 11. Grafana

`https://grafana.<domain>` is how people query ClickHouse with single sign-on.

| Keycloak group | In Grafana |
|---|---|
| `clickhouse-users` | Editor in the organization `ClickHouse`: Explore, and their own dashboards |
| `clickhouse-admins` | Admin of that organization |
| only `grafana-*` groups | nothing: no ClickHouse data source |

* **Why a separate organization:** Grafana OSS lets every member of an organization query all of its data sources
  ([AUTH.md §3.8](../../infrastructure/AUTH.md#38-native-oidc-with-realm-roles--grafana)). Someone who is also in a
  `grafana-*` group switches organizations at the top left.
* **Everyone is the SQL user `grafana`** there, with the role `clickhouse_reader`: read-only, only the databases listed in
  `10-platform.sql`, 60 seconds per query, and one shared quota of 10,000 queries an hour.
* **The dashboard "ClickHouse databases"** lists the tables. The Job writes it again on every run, so save your changes
  under another name.
* **The Job `clickhouse-grafana`** creates the organization, the data source and the dashboard, and ends with a test query.
  After a rotated password, or when Grafana's database was restored, delete the Job. Argo CD re-creates it.
* **The plugin** comes from a platform-built image
  ([images/clickhouse](../../infrastructure/images/clickhouse/images.yaml)) that an init container copies into Grafana.

A new realm role reaches an existing realm only with `scripts/bootstrap/sync-keycloak-realm.sh <env>`.

## 12. Metrics and alerts

Prometheus scrapes the servers (:9363), the Keepers (:9090) and the operator. The dashboard **ClickHouse** is in Grafana's
main organization. A server exports about 3,600 series; the ones that nobody looks at are dropped, and about 700 remain
(`profileEvents` in `products/clickhouse/monitoring/monitors/values.yaml`).

**The alerts are the only sign of most of these problems:** the pods, the custom resources and Argo CD stay Healthy.

| Alert | After | What to do |
|---|---|---|
| `ClickHouseKeeperMemoryLimit` | 1 min | A Keeper is at 90 % of its memory limit and refuses writes. Raise the limit in `keeper-values.yaml` |
| `ClickHouseReplicaReadOnly` | 5 min | Inserts fail. Look at the Keepers first, then at `system.replicas` |
| `ClickHouseKeeperNoLeader` | 5 min | Fewer than 2 Keepers can talk to each other |
| `ClickHouseReplicaMissing` | 5 min | A server or Keeper has no ready pod: `kubectl -n clickhouse describe pod` |
| `ClickHouseTargetDown` | 5 min | A pod runs but doesn't answer |
| `ClickHouseReplicaLagging` | 10 min | `system.replication_queue` shows what is stuck |
| `ClickHouseTooManyParts` | 10 min | Inserts are too small or too frequent |
| `ClickHouseDiskAlmostFull` | 15 min | Shorten a TTL, or enlarge the volume |
| `ClickHouseBackupMissing` | 36 h, also when no backup has ever succeeded | §10 |

## 13. Query the data lake

ClickHouse reads the lakehouse where it is. It copies nothing, and it can't write: Spark owns the lake.

| What | How | Access |
|---|---|---|
| **Iceberg tables** | the database `lakehouse`, one table for each table in [Polaris](../polaris/README.md) | per namespace, in the grant of `clickhouse_reader` |
| **Parquet and other files** under `delta/` | `s3()` with the named collection `lake_<hash>` | everything under `delta/`, for readers and admins |

```sql
SHOW TABLES FROM lakehouse;
-- A table's name is `<namespace>.<table>`, in backticks because of the dot.
SELECT run_id, count() FROM lakehouse.`platform_smoke.iceberg_events` GROUP BY run_id;

-- Files: look up the full name of the collection once. Paths start at the bucket.
SELECT name FROM system.named_collections;
SELECT count() FROM s3(lake_<hash>, filename = 'delta/platform_smoke/delta_events/*.parquet');
-- Hive-style folders (date=2026-12-23/) become columns.
SELECT date, count() FROM s3(lake_<hash>, filename = 'delta/app/events/**/*.parquet') GROUP BY date;
```

* **Open another Iceberg namespace** to readers: add a line `` SELECT ON lakehouse.`<namespace>.`* `` to the grant of
  `clickhouse_reader` in `10-platform.sql`. Keep the dot, or `app` would also open `app2`. An application that needs the
  lake gets the same line in its owner role.
* **A Delta table isn't just its Parquet files.** `s3()` also reads rows that were deleted or replaced, until Spark runs
  `VACUUM`. For exact answers use Iceberg.
* **Don't use `deltaLake()` on kind.** Its library doesn't trust the platform CA. The older reader
  (`allow_experimental_delta_kernel_rs = 0`) connects, but it returned 0 rows, without an error, for a table with
  deletion vectors.
* **The collection has a generated name** (§5). Don't put it in Git. The files of Iceberg tables (`warehouse/`)
  can't be read with it, because that would bypass the grants per namespace.
* **Another bucket** needs its own collection and RustFS grant (EKS: an IAM role), and an entry in `s3_bucket` of
  `cluster-values.yaml`.
* **When Polaris or Keycloak is down,** only queries on `lakehouse` fail (after about 40 seconds). The servers also start
  without them. **One exception:** a replica that lost its volume gets no traffic until the operator has copied
  `lakehouse` to it, and that needs Polaris. If Polaris stays down, run `DROP DATABASE lakehouse` on the other server.
  Later, delete the Job `clickhouse-access-lake`, and Argo CD creates the database again.
* **Files:** `manifests/lake/`. The Job runs on each server instead of `ON CLUSTER`, which would leave the client secret
  readable in Keeper.

## 14. Desktop SQL clients

| | DBeaver, DataGrip, any JDBC tool | `clickhouse-client` |
|---|---|---|
| Address (kind) | `clickhouse.kind.archistrate.dev:443` | `clickhouse-native.kind.archistrate.dev:443` |
| Protocol | HTTPS | native TLS |
| Certificate | the gateway's | the server's own, from the platform CA |

These are **personal SQL users with a password, not single sign-on.** Read yours once and keep it in a password manager:

```bash
kubectl -n clickhouse get secret clickhouse-access-passwords -o jsonpath='{.data.user-steve}' | base64 -d; echo
```

**DBeaver:** new connection → ClickHouse (the current driver, not "Legacy"), and as the URL
`jdbc:clickhouse:https://clickhouse.kind.archistrate.dev:443/platform_smoke`. If the gateway has the local kind CA and not
the Let's Encrypt certificate, set the driver property `sslrootcert` to
`~/.local/state/archistrate/tls/ca.crt`. The Iceberg tables appear in the schema `lakehouse`. In
SQL, keep the backticks around their names (§13).

**`clickhouse-client`** (`curl https://clickhouse.com/ | sh`) has to trust the platform CA:

```bash
kubectl -n clickhouse get configmap platform-ca-bundle -o jsonpath='{.data.ca\.crt}' > ~/.clickhouse-client/platform-ca.crt
cat > ~/.clickhouse-client/config.yaml <<EOF
openSSL:
  client:
    caConfig: $HOME/.clickhouse-client/platform-ca.crt
    loadDefaultCAFile: false
    verificationMode: strict
EOF
clickhouse client --host clickhouse-native.kind.archistrate.dev --port 443 --secure --user steve --ask-password
```

* **You sign in as a reader.** `SET ROLE clickhouse_admin` adds the admin's rights for the session, in both clients. The
  reader's limits stay (60 seconds and 512 MiB per query on kind), so a slip can't take the server.
* **Add a person:** copy the four statements in `15-people.sql`, add the key `user-<name>-password` to
  `deploy-clickhouse.sh` (kind) or to the Secrets Manager entry, and an entry `user-<name>` to
  `clickhouse-access-passwords`. Leave out `clickhouse_admin` for someone who only reads.
* **Only `/` and `/ping` are routed.** ClickHouse serves `/play` and `/dashboard` without a login.
* **`http://` gets a 404, and no redirect,** because the client would already have sent the password in plaintext.
* **The hostnames** need DNS or the managed block in `/etc/hosts` (`kind/scripts/use-cluster.sh`). The native route needs
  the listener `clickhouse-native` on the shared Gateway, which the kind bootstrap applies.

**Which client?**

| For | Use |
|---|---|
| Exploring, editing SQL, browsing tables | DBeaver Community (free), DataGrip (paid) |
| Scripts, large exports, imports from files | `clickhouse-client` |
| Dashboards, and people who need single sign-on | Grafana (§11) |
| Files on your own machine, without a server | `clickhouse-local` (`clickhouse local -q "SELECT count() FROM 'x.parquet'"`) |
