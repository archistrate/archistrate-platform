# 0010. Data-plane grants for application namespaces

* **Status:** Accepted (the grants were approved as part of the 11-kafka-markets design, Step K.0, 2026-12-20;
  verified on the kind cluster in the Step K.1 build)
* **Date:** 2026-12-20
* **Roadmap step:** K.1 (extends [ADR 0008](0008-kagent-agents-in-application-namespaces.md) from kagent to the data
  tiers; Phase 1 generates these grants from tenant claims)

## Context
The workloads example `11-kafka-markets` (workloads `examples/11-kafka-markets/DESIGN.md` §9) is the first application
that runs its own clients of the shared data tiers: Rust producers and consumers on Kafka, Spark jobs, an S3 lake on
RustFS and Iceberg tables in Polaris. Until now only platform namespaces (`spark`, `opensearch`) used those tiers, and
every tier admits its clients by **namespace name**:

* **Kafka.** The only in-cluster listener (`internal`, :9096) admits the namespaces listed in its
  `networkPolicyPeers` (Strimzi renders the NetworkPolicy). Clients verify the brokers with the Strimzi cluster CA,
  which a client namespace copies with ESO, through a RoleBinding on that one Secret in `kafka`.
* **RustFS.** The `rustfs` namespace is default-deny; the S3 API admits a namespace allow-list. Workload identity is
  opt-in per `<namespace>_<serviceaccount>` in ConfigMap `rustfs-web-identity`. Both are Argo CD–managed with
  `selfHeal`, so an application can't patch them. `grants.txt` (buckets and policies) is additive-only, so an
  application that must tear down to zero can't use it.
* **Polaris.** NetworkPolicy `polaris-server` admits a namespace list on :8181.
* **Spark.** The operator watches only `workloadResources.namespaces.data`, and its chart renders the `spark`
  ServiceAccount and RoleBinding *into* each listed namespace, so the namespace must exist before the chart syncs.
* **Argo CD.** The `examples` AppProject whitelists namespaced kinds; the application also needs `StatefulSet`,
  `SecretStore` and `PodMonitor`.

Options considered:
1. **Applications patch the tiers themselves** (`deploy.sh` edits the NetworkPolicies and ConfigMaps). Rejected:
   Argo CD reverts them, and an application would need write access to platform namespaces.
2. **Label selectors** (`platform.archistrate.dev/kafka-client=true` on any namespace). Rejected for now: any
   namespace owner could label itself in, and Strimzi's `networkPolicyPeers` can't express "labelled namespaces
   only, minus platform ones" any better than a list.
3. **The platform owns the namespace and lists it once per tier (chosen),** as ADR 0008 does for kagent.

## Decision
An **application namespace** is a namespace the platform creates for one application and lists, by name, in each
data tier it uses. On kind, until Phase 1 generates them from tenant claims:

1. **The platform owns the namespace.** It is created by the **first** tier (lowest ApplicationSet wave) whose chart
   renders objects into it, so sync order holds. For `ex-11-kafka-markets` that is the Kafka tier (wave 2,
   `kafka/manifests/prereq/namespaces.yaml`): Strimzi's chart renders RoleBindings there, and Spark's (wave 4) the
   `spark` ServiceAccount. Until K.7b only Spark did, and owned it. The Namespace carries `Prune=false`: a change in Git
   must never delete an application. It is labelled `platform.archistrate.dev/app-namespace=true`, and
   `platform.archistrate.dev/trust-bundle=true` when it needs the platform CA. An application without chart-rendered
   objects gets its namespace from the `shared-infra` tier. That tier also grants Argo CD's controller a Role
   (`argocd-appcontroller-platform`) for exactly the namespaced kinds it renders there: the bootstrap ClusterRole
   covers RBAC kinds everywhere, but not, for example, the chart's ServiceAccount. The application's scripts add only
   their own Argo CD Role and never delete the namespace.
2. **One list entry per tier, in one platform PR:**

   | Tier | Grant | File |
   |---|---|---|
   | Spark | watch the namespace (renders `spark` SA + RoleBinding) | `spark/operator-values.yaml` |
   | Kafka | `internal` listener peer: every pod of the namespace | `kafka/manifests/cluster/kafka-cluster.yaml` |
   | Kafka | cluster-CA reader for `<ns>/external-secrets-kafka-ca` | `kafka/manifests/cluster/kafka-ca-readers.yaml` |
   | Kafka Connect (optional, added in K.7b) | Strimzi's operator also watches the namespace, so `KafkaConnect` and `KafkaConnector` work there | `kafka/values.yaml` (`watchNamespaces`) |
   | RustFS | S3 network allow-list; web-identity opt-in per ServiceAccount | `rustfs/manifests/networking.yaml`, `rustfs/manifests/prereq/web-identity.yaml` |
   | Polaris | :8181 allow-list | `polaris/manifests/networking.yaml` |
   | ClickHouse (added in C.3) | a database, an owner role and one user per workload | `clickhouse/manifests/access/` |
   | ClickHouse | a Secret per user, readable only by `<ns>/external-secrets-clickhouse` | `clickhouse/manifests/external-secrets.yaml` |
   | ClickHouse | clients on :8443 and :9440: every pod of the namespace | `clickhouse/manifests/networking.yaml` |
   | ClickHouse ← Kafka (optional) | a named collection for the application's topics, and `Read` on them for KafkaUser `clickhouse` | `clickhouse/manifests/kafka-integration.yaml`, `kafka/manifests/cluster/kafka-user.yaml` |
   | Argo CD | `examples` whitelist: `StatefulSet`, `SecretStore`, `PodMonitor`, since K.7b `KafkaConnect`, `KafkaConnector`, and since E.7a Argo Events' `EventBus`, `EventSource`, `Sensor` (once, then `helm upgrade argocd`) | `bootstrap/values.yaml` |
   | Monitoring | Prometheus `:9090` for **one named pod** (the application's UI backend), not the whole namespace: Prometheus has no authorization, so this is read access to every cluster metric (added in K.2) | `monitoring/manifests/networking.yaml` |

3. **Network grants admit the whole namespace; authorization is per identity.** (Exception: Prometheus, which has
   no identities, admits one named pod.) Every pod of the namespace may
   reach the listener, the S3 API or the catalog. What it may do there is decided by its own identity: a `KafkaUser`
   with literal or prefixed ACLs on the application's topic scope (workloads ADR 0003), a RustFS policy named after its
   ServiceAccount, a Polaris principal role on its own Iceberg namespace, a ClickHouse user whose role covers only its
   own database. ClickHouse reads Kafka for every application with one identity, so there the named collection separates
   them: its topics are fixed, and its name is known only to the application (ADR 0009 "As built (C.3)").
4. **The application owns its data objects and deletes them on teardown:** `KafkaTopic`s, `KafkaUser`s and
   `KeycloakOIDCClient`s (applied by its scripts in `kafka` and `keycloak`, the pre-tenancy compromise), the RustFS
   bucket and policies (imperatively with the root keys, because `grants.txt` is additive-only), its Polaris
   principal and Iceberg namespace, and its ClickHouse tables and views (the database and its users are the platform's).
5. **Kafka Connect runs in the application's namespace** (owner decision, 2026-12-23), not as one central cluster in
   `kafka`. The application deploys and deletes it, picks the image and the connector's version, uses its own Kafka
   identity, and can crash it without affecting anyone. A `KafkaConnector` has to live next to its `KafkaConnect`, so a
   central cluster would hold every application's connectors and database passwords in `kafka`. The price: in that
   namespace the operator may write Secrets, Roles and pods. The application builds the Connect image; the operator's
   own build (`spec.build`) would need registry push credentials in the cluster.
6. **Product-wide realm roles** that an application's UI checks (`kafka-viewer`, `kafka-admin`) are platform realm
   content, like any product's roles. They are in the kind realm now; dev and prod add them with the first Kafka UI
   that runs there.

## Consequences
* Each new application namespace is one platform PR touching up to six files (plus three to five for ClickHouse), plus
  `helm upgrade argocd` only when the whitelist changes. Phase 1 replaces the hand-edited lists with generated ones; the shape stays.
* A Kafka listener peer is a NetworkPolicy change only: Strimzi doesn't roll the brokers for it. A new watched
  namespace restarts the operator once, and the brokers don't roll either.
* **Moving a namespace to another tier is dangerous.** If the old owner's Application syncs first, Argo CD prunes the
  Namespace, with everything in it (tested in K.7b). Before the change reaches the cluster, protect the live object:
  `kubectl annotate namespace <ns> argocd.argoproj.io/sync-options=Prune=false`. Then neither order deletes it. If the
  new owner syncs first, the old one can take the namespace back until it stops listing it. Both Applications then stay
  OutOfSync, because RollingSync doesn't repair drift: sync the new owner once more (seen in the K.7b verify).
* The namespace, its trust bundles and the Spark-rendered ServiceAccount stay after an application's teardown, as
  agent namespaces do (ADR 0008). Leftover checks look only at the application's own objects.
* Any pod in the namespace can open a connection to the shared tiers. A pod without credentials gets nothing more
  than a SASL or S3 authentication failure, which the example's negative checks prove.

## Verification (Step K.1 build, 2026-12-20, Mac kind cluster)
Root `kind-applicationsets` paused; only the six affected elements (`kind-spark-prereq`, `kind-spark-operator`,
`kind-kafka-cluster`, `kind-rustfs-networking`, `kind-rustfs-prereq`, `kind-polaris-networking`; no database app)
pointed at the branch, then `helm upgrade argocd` with only `additionalProjects` changed (revision 6) and the realm
sync (9 changes).
* All six Applications Synced/Healthy at the branch. The namespace carries both trust bundles; the operator watches
  `spark,ex-11-kafka-markets` and rendered its `spark` ServiceAccount and RoleBinding there.
* The Kafka NetworkPolicy admits the namespace on :9096 and the CA reader binds its ESO ServiceAccount. **The brokers
  didn't roll** (pod start times and restart counts unchanged).
* The workloads example `11-kafka-markets` then deployed, verified and tore down through every grant: ESO copied the
  cluster CA, OAUTHBEARER clients authenticated from the namespace, the brokers enforced the per-identity ACLs, and
  the RustFS bucket and policies were created and removed by the example.
* Found during the build: the chart's `spark` ServiceAccount was forbidden ("cannot patch resource serviceaccounts")
  until the Spark tier granted Argo CD's controller the `argocd-appcontroller-platform` Role (decision 1).

## Verification (Step K.7b build, 2026-12-23, throwaway local kind cluster)
With Argo CD, the real bootstrap ClusterRole and the real AppProjects:
* **A fresh cluster, with the namespace still owned by Spark:** the operator's Application failed with
  `namespaces "ex-11-kafka-markets" not found` and retried. Spark's tier would never have come, because it waits for
  Kafka's. With the namespace in the Kafka tier everything synced.
* **The handover, old owner first:** without the annotation the namespace was deleted, with its contents. With it, the
  namespace kept its UID and contents, and the Kafka tier took it over.
* **The new watch list:** one operator restart; broker pods and restart counts unchanged.

**On the Mac (verify, 2026-12-23), new owner first:** Kafka's Application took the namespace, and one second later Spark's,
still on `main`, took it back. When Spark's moved to the branch, Argo CD wanted to prune the namespace and skipped it
(`PruneSkipped`), only because of the annotation. One more sync of `kind-kafka-prereq` finished the move: same UID, both
Applications Synced. The operator restarted once, the brokers didn't.

## References
* workloads `examples/11-kafka-markets/DESIGN.md` §2, §4, §9; workloads ADR 0003 (Kafka clients and event contracts)
* [ADR 0008](0008-kagent-agents-in-application-namespaces.md); `platforms/spark/README.md` "Isolated team
  namespace"; `platforms/rustfs/README.md` "Onboarding a consumer"
* Roadmap: Phase K, Step K.1 in [PLAN.md](../roadmap/PLAN.md)
