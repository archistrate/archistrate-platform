# Strimzi Kafka Operator platform

GitOps delivery of the [Strimzi Kafka Operator](https://strimzi.io/) using the
vendored `strimzi-kafka-operator` Helm chart. On kind, it deploys a complete
three-node KRaft Kafka cluster in addition to the operator and Kafka CRDs.

## Layout

```
infrastructure/
├── charts/strimzi-kafka-operator/                    # vendored OCI chart (1.1.0)
├── images/strimzi-kafka/images.yaml                  # operator + broker tags/digests
├── environments/<env>/kafka/
│   ├── values.yaml                                    # Helm values for the Strimzi operator
│   └── manifests/
│       ├── cluster/                                   # kind KRaft cluster/topic/user + retained PVs
│       │   └── components/cruise-control/             # Cruise Control, off unless switched on (P9)
│       ├── monitoring/                                # Grafana dashboards (→ products/kafka/monitoring)
│       └── keycloak-client.yaml                       # kafka-owned KeycloakOIDCClient (→ keycloak ns)
├── products/kafka/monitoring/                         # Strimzi dashboards + PodMonitor chart (P8)
└── releases/
	├── kind-kafka.yaml                                # product app-of-apps parent
	├── kind-kafka-operator.yaml                       # operator + CRDs (wave 0)
	└── kind-kafka-cluster.yaml                        # KRaft cluster resources (wave 1)
```

## Bootstrap then GitOps

`kind/scripts/deploy-kind.sh` creates the local worker data paths and configures
node-level GHCR authentication from `GHCR_USER`/`GHCR_TOKEN`. Argo CD creates
the `strimzi-system` and `kafka` namespaces plus controller RBAC through the
Kafka prerequisite Application; no namespace-local registry Secret is used.

Then Argo CD's kind root app-of-apps discovers the product and reconciles the
vendored chart with `kind/kafka/values.yaml`:

```bash
deprecated/scripts/argocd/argocd-app-of-apps-sync.sh kind
```

The operator runs in `strimzi-system` and watches `kafka`, plus the application
namespaces that run their own Kafka Connect ([below](#kafka-connect-in-an-application-namespace)).
The chart bundles
Kafka CRDs and cluster RBAC. The namespace-scoped Argo CD controller has its
per-namespace Role/RoleBindings (both namespaces) in
`environments/kind/kafka/manifests/prereq/argocd-rbac.yaml`, deployed by the
kafka ApplicationSet at sync-wave `-2`; the Argo CD bootstrap ClusterRole covers
the bundled CRDs, cluster RBAC, and the cluster-scoped local PersistentVolumes.

## Kind KRaft cluster

The kind cluster resources are a **second**, Kustomize-backed Application at
sync-wave `1`, so Argo CD waits for the operator and CRDs (wave `0`) first. It
contains:

- one `KafkaNodePool` (`replicas: 3`) with both **controller** and **broker**
  KRaft roles — 3 controllers give an odd, fault-tolerant quorum and 3 brokers;
- three retained local PVs (`5Gi` each, `node-0/1/2`) pinned to
  `archistrate-worker`;
- one `Kafka` CR (internal plaintext + TLS listeners, external OAUTHBEARER
  listener). Strimzi 1.1.0 dropped the built-in `type: oauth`, so OAuth is
  configured as `type: custom` against Keycloak — see the **OAuth** section below;
- `app-events` (one partition, three replicas) and ACL-only KafkaUser `kafka-app`
  (identity comes from the OAuth token; no SCRAM/TLS credential is issued).

This is **KRaft**, not ZooKeeper. The cluster-wide replication factors in the
`Kafka` CR are set for HA across the 3 brokers: replication factor `3`
(`default`, offsets, txn log) with `min.insync.replicas: 2` (so a producer using
`acks=all` tolerates one broker down). The `app-events` topic matches (`replicas:
3`, `min.insync.replicas: 2`).

`kind/scripts/deploy-kind.sh` creates `/opt/strimzi-kafka-data/node-{0,1,2}` as
bind-mounts in the kind worker (persisted across `kind delete`) before Argo CD
applies the local PVs. The kubelet uses its mounted registry config to pull the
mirrored broker image. There are **no unauthenticated listeners**. Client
listeners:

| Listener | Port | Who | Auth |
| --- | --- | --- | --- |
| `oauth` (cluster-ip, advertised `*.kind.archistrate.dev` SNI hosts) | `:9095` | external clients via kgateway only | SASL/OAUTHBEARER (Keycloak token) |
| `internal` (type internal) | `:9096` | in-cluster clients listed in `networkPolicyPeers` (today: OpenSearch Data Prepper; Spark drivers/executors in `spark`) | SASL/OAUTHBEARER **or OAuth-over-PLAIN**: PLAIN-only clients send their Keycloak clientId/secret and the broker runs the client-credentials grant (issuer check off for PLAIN only — the broker fetches the token itself from in-cluster Keycloak) |

Either way the principal is the token's `azp` and authorization is the
KafkaUser ACLs. Brokers, controllers and Strimzi operators use Strimzi's
internal mTLS listeners (`:9090`/`:9091`). New in-cluster consumers: add their
pods to the `internal` listener's `networkPolicyPeers`, a KafkaUser named after
their Keycloak client, and (for TLS trust) read access to `kafka-cluster-ca-cert`
in `kafka-ca-readers.yaml`. The `rag-documents` topic is the OpenSearch RAG
ingestion bus (see [platforms/opensearch/README.md](../opensearch/README.md)).
KafkaUser `spark` (Keycloak client `spark`, spark tier) streams into the
lakehouse: Read `app-events`, Read/Write topics prefixed `spark.` (convention
for topics Spark produces), consumer groups prefixed `spark` (see
[platforms/spark/README.md](../spark/README.md) "Streaming").
Strimzi issues no client credential Secret for OAuth — clients present a
Keycloak access token instead (see [infrastructure/AUTH.md](../../infrastructure/AUTH.md)).

## Metrics (Strimzi Metrics Reporter, Kafka Exporter)

The `Kafka` CR sets `metricsConfig: strimziMetricsReporter`: the brokers expose Kafka's metrics in Prometheus format
on `tcp-prometheus` (`:9404`) without a JMX agent, filtered by an allow-list in the CR (what the dashboards and the
workloads lab console use). `kafkaExporter` adds consumer-group lag and per-partition offsets for every non-internal
topic and every group; its image is the same mirrored Kafka image (`kafkaExporter.image` in the operator values).

Two last-wave elements of `kind-kafka` deliver the rest, and both degrade to nothing without the monitoring tier:

| Element | What |
| --- | --- |
| `kind-kafka-monitoring` | Grafana dashboards *Strimzi Kafka*, *Strimzi KRaft*, *Strimzi Kafka Exporter* (Strimzi 1.1.0, unmodified) |
| `kind-kafka-podmonitors` | PodMonitor `kafka-resources-metrics` (brokers + exporter, label `release: kube-prometheus-stack`), rendered only when the PodMonitor CRD exists |

* Changing `metricsConfig` (or its allow-list) **rolls the brokers once**; adding or changing `kafkaExporter` doesn't.
* Strimzi's OAuth dashboard isn't included: OAuth validation metrics reach Prometheus only through the JMX exporter.
* Prometheus answers PromQL only to the pods its NetworkPolicy admits; an application UI that queries it is one entry
  in `prometheus-from-app-namespaces` (monitoring tier, [ADR 0010](../../docs/adr/0010-data-plane-grants-for-application-namespaces.md)).

## Cruise Control: a runtime switch, off by default (kind)

Cruise Control measures the load of every partition and moves replicas or leaderships accordingly, on request, through
`KafkaRebalance` resources. The kind cluster needs that only for experiments, so it is off, and an administrator
switches it on and off at runtime:

```bash
scripts/kafka/cruise-control.sh status      # on | off | changing
scripts/kafka/cruise-control.sh on          # asks first; --yes doesn't
scripts/kafka/cruise-control.sh off         # also deletes the topics Cruise Control created
```

* **Both directions roll all three brokers once**: Strimzi adds or removes Cruise Control's metrics reporter in their
  configuration. Topics with RF 3 stay available, but every client reconnects and leaderships move. About 2 minutes
  each way on the Mac.
* **How it works.** Strimzi configures Cruise Control inside the `Kafka` CR, so it can't be an Application of its own.
  The script lists the kustomize component `manifests/cluster/components/cruise-control` in
  `spec.sources[0].kustomize` of the generated Application `kind-kafka-cluster`, and the ApplicationSet ignores that
  field (`ignoreApplicationDifferences`). The `Kafka` CR still comes from Git.
* **The script starts the sync itself.** RollingSync syncs an Application when its Git revision changes, not when its spec
  does (argoproj/argo-cd#30556): on Argo CD v3.5.2 the changed Application was still `OutOfSync` after
  several minutes. `cnpg-backups.sh` does the same for the same reason.
* **It isn't persisted.** A rebuilt cluster starts with it off, and pointing the Application at another `targetRevision`
  drops it: Argo CD then replaces the whole `sources` list. New commits on the same revision keep it.
* It runs from the mirrored Kafka image (`cruiseControl.image` in the operator values) and uses about 200 MiB. Its
  one-minute metric windows give a first proposal about 5 minutes after the switch.
* A `KafkaRebalance` covers every topic unless `excludedTopics` says otherwise, and the leaders it chooses become the
  preferred ones for good. To touch one application's topics only: `excludedTopics: '(?!ex11\.).*'`.

## Kafka Connect in an application namespace

Connect runs next to the application that uses it, not as a shared service
([ADR 0010](../../docs/adr/0010-data-plane-grants-for-application-namespaces.md), decision 5).
The first one is the Kafka lab (workloads `examples/11-kafka-markets`, `manifests/connect`).

**The platform's part, one PR:**

1. The namespace in `watchNamespaces` (`environments/<env>/kafka/values.yaml`).
2. The Namespace itself in `manifests/prereq/namespaces.yaml` here, not in a later tier: the chart
   renders three RoleBindings into it, and on a fresh cluster this tier would wait for ever. If it
   already exists in another tier, read ADR 0010, "Consequences", **before** you move it: Argo CD
   can delete it.
3. The listener peer and the CA reader, as for any other client (ADR 0010, decision 2).

**The application's part:** `KafkaConnect` and `KafkaConnector` resources, a Keycloak client with a
`KafkaUser`, and an image with its plugins, built from the same Strimzi Kafka image as the brokers.

* **Authentication:** `type: plain` with the Keycloak client id and secret ("OAuth over PLAIN", as
  Spark). Strimzi has no `type: oauth` any more.
* **ACLs:** `Read`, `Write`, `Describe`, `DescribeConfigs` on the worker's three topics, `Read` and
  `Describe` on its group. Create the topics as `KafkaTopic`s with `cleanup.policy: compact`; then
  Connect needs no `Create`. By default a sink's consumer group is `connect-<connector>`: set
  `consumer.override.group.id` to get it under the application's prefix.
* **Passwords:** mount the Secret and refer to it with Kafka's `DirectoryConfigProvider`.
* **Operator access:** in a watched namespace the operator may read and write every Secret, and
  create Roles and pods.
* **Upgrading Strimzi or Kafka:** rebuild the application's Connect image from the new base in the
  same change. The operator starts scripts that are inside the image.

## Kafka's own CLI tools

`scripts/kafka/kafka-cli.sh <tool> [arguments]` runs one of them in a broker pod with the broker's certificate, which makes
it a super user. For administrators, for what no client principal may do:

```bash
scripts/kafka/kafka-cli.sh kafka-leader-election --election-type preferred --all-topic-partitions
scripts/kafka/kafka-cli.sh kafka-consumer-groups --describe --all-groups --state
scripts/kafka/kafka-cli.sh kafka-metadata-quorum describe --status
```

## External kind access (kgateway, TLSRoute + SNI)

Kafka is an opaque TLS stream, not HTTP, so kgateway does **TLS passthrough** and
routes by **SNI hostname** — not HTTPRoute (L7/HTTP can't carry Kafka), and not
per-port TCPRoutes. Each bootstrap/broker SNI has its **own** gateway TLS listener
on the **same** port (`kafka-oauth-bootstrap`, `kafka-oauth-broker-{0,1,2}`, all
:9095), and each `TLSRoute` binds to its listener via `sectionName`. A single
empty-hostname passthrough listener with all four route hostnames only programs
2 of 4 SNI filter chains in kgateway (collision), so brokers 1/2 were unreachable;
per-SNI listeners program reliably. Adding a broker = one listener (in
`deploy-kgateway.sh`) + one TLSRoute, no new ports. The listeners are
`type: cluster-ip` (kind has no LoadBalancer controller, so `loadbalancer` would
never go Ready).

| Endpoint | Local address (SNI) | Gateway listener | Strimzi Service |
| --- | --- | --- | --- |
| OAuth bootstrap | `kafka-oauth.kind.archistrate.dev:9095` | `kafka-oauth-bootstrap` | `kafka-kafka-oauth-bootstrap:9095` |
| OAuth broker 0/1/2 | `kafka-oauth-broker-{0,1,2}.kind.archistrate.dev:9095` | `kafka-oauth-broker-{0,1,2}` | `kafka-kafka-oauth-{0,1,2}:9095` |

The managed `/etc/hosts` block (`kind/scripts/quickstart.sh hosts` or
`kind/scripts/use-cluster.sh local`) maps these hostnames to `127.0.0.1`, where the
kind control-plane node publishes the gateway host ports.
The `kafka-scram` :9094 gateway listener remains defined but has no routes after
the move to OAuth.

## OAuth (SASL/OAUTHBEARER against Keycloak)

The external listener authenticates clients with **OAuth2 / OIDC** access tokens
issued by the in-cluster **Keycloak** (`iam.kind.archistrate.dev`, realm `platform`). Strimzi
1.1.0 removed the built-in `type: oauth` listener auth, so it is configured as
`type: custom` using the bundled `strimzi-kafka-oauth` server callback handler —
functionally the same RS256 JWT validation, just expressed via `custom` (the
CRD's only listener auth types are `tls` / `scram-sha-512` / `custom`).

**Flow:** a client authenticates to Keycloak (client-credentials or password
grant on the `kafka-app` client) and gets an access token, then presents it over
SASL/OAUTHBEARER. The broker validates the token's RS256 signature against
Keycloak's JWKS and checks the `iss` claim **locally** — no per-request IdP call.

- **Issuer** (`iss`): `https://iam.kind.archistrate.dev/realms/platform`.
- **JWKS**: fetched in-cluster over HTTP from
  `http://keycloak-service.keycloak.svc.cluster.local:8080/realms/platform/protocol/openid-connect/certs`
  (no TLS trust needed; the JWKS host may differ from the issuer because Keycloak
  runs `strictBackchannel: false`).
- **Principal** (for ACLs): the token's `azp` claim = the Keycloak `client_id`
  (`kafka-app`), matched by the ACL-only `KafkaUser` of the same name.
- **Authorization**: unchanged — `authorization: simple`; permissions are managed
  entirely by `KafkaUser` ACLs. Add one Keycloak client per app plus a matching
  `KafkaUser` for its grants.

The `kafka-app` client is **owned by kafka**: a `KeycloakOIDCClient` CR at
`manifests/keycloak-client.yaml`, delivered by the kafka ApplicationSet into the
`keycloak` namespace — NOT embedded in the shared realm import, so toggling kafka
never touches the keycloak tier. Its secret is a namespace-local dev Secret (the
broker validates via JWKS and never uses it, and there is no in-repo client
workload yet, so kagent's ESO/vault sharing isn't warranted — adopt it if/when a
real Kafka client workload needs the same secret). The listener config lives in
`manifests/cluster/kafka-cluster.yaml` and the SNI routes in
`manifests/cluster/kafka-kgateway.yaml`.

**Verify at runtime:**

- Clients must request tokens from the canonical
  `https://iam.kind.archistrate.dev/realms/platform` endpoint so the token `iss` matches
  `oauth.valid.issuer.uri`.
- The broker pods (namespace `kafka`) must reach `keycloak-service:8080` in the
  `keycloak` namespace — confirm no default-deny ingress NetworkPolicy there
  blocks the cross-namespace JWKS fetch.
- Audience checking is off (`oauth.check.audience="false"`) to keep it simple; to
  enable it, add an audience mapper in Keycloak and set the broker's client id.


## Upgrade

1. Bump the chart `version` in `infrastructure/registry.yaml`.
2. Run `scripts/staging/mirror-charts.sh strimzi-kafka-operator` and review the
	vendored chart diff.
3. Bump the operator image `tag` in
   `infrastructure/images/strimzi-kafka/images.yaml` **and** each
	values file's `image.tag` together.
4. Run `scripts/staging/validate-helm.sh kind dev prod`.
5. Push/merge; `mirror-images.yml` mirrors the controller image to GHCR and
	Argo CD reconciles the chart from `main`.

The operator and kind broker images are mirrored now; Kafka Exporter and Cruise
Control run from the broker image. Applications build their own Connect images
(above). Add Bridge, MirrorMaker, or any other workload images to `images.yaml`
before introducing their custom resources.
