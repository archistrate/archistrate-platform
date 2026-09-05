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
│   └── manifests/cluster/                             # kind KRaft cluster/topic/user + retained PVs
└── releases/
	├── kind-kafka.yaml                                # product app-of-apps parent
	├── kind-kafka-operator.yaml                       # operator + CRDs (wave 0)
	└── kind-kafka-cluster.yaml                        # KRaft cluster resources (wave 1)
```

## Bootstrap then GitOps

Create the two namespaces (`kafka-operator`, `kafka`), the GHCR pull secret, the
local worker data paths, and the controller RBAC once (export
`GHCR_USER`/`GHCR_TOKEN` if the mirror is private). On kind this runs
automatically at the end of `kind/scripts/deploy-kind.sh`; to run it standalone:

```bash
scripts/bootstrap/deploy-kafka.sh kind
```

Then Argo CD's kind root app-of-apps discovers the product and reconciles the
vendored chart with `kind/kafka/values.yaml`:

```bash
scripts/argocd/argocd-sync.sh kind
```

The operator runs in `kafka-operator` and watches `kafka`. The chart bundles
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
  `distributed-cluster-worker`;
- one `Kafka` CR (internal plaintext + TLS listeners, external SCRAM listener).
  A native `type: oauth` listener is **not currently deployed** (the vendored
  Kafka CRD lacks the `oauth` auth type) — see the **OAuth** section below;
- `app-events` (one partition, three replicas) and TLS-authenticated `app-user`.

This is **KRaft**, not ZooKeeper. The cluster-wide replication factors in the
`Kafka` CR are set for HA across the 3 brokers: replication factor `3`
(`default`, offsets, txn log) with `min.insync.replicas: 2` (so a producer using
`acks=all` tolerates one broker down). The `app-events` topic matches (`replicas:
3`, `min.insync.replicas: 2`).

`kind/scripts/deploy-kind.sh` creates `/opt/strimzi-kafka-data/node-{0,1,2}` as
bind-mounts in the kind worker (persisted across `kind delete`) before Argo CD
applies the local PVs. The bootstrap also creates `ghcr-pull-secret`, which the
Kafka pods use to pull the mirrored broker image. Internal endpoints:
`kafka-kafka-bootstrap.kafka.svc.cluster.local:9092` (plaintext) / `:9093`
(TLS). Strimzi creates the SCRAM credential Secret `kafka-app-user`.

## External kind access (kgateway, TLSRoute + SNI)

Kafka is an opaque TLS stream, not HTTP, so kgateway does **TLS passthrough** and
routes by **SNI hostname** — not HTTPRoute (L7/HTTP can't carry Kafka), and not
per-port TCPRoutes. All bootstraps + brokers of an auth type share ONE gateway
TLS listener/host port (`kafka-scram` :9094, `kafka-oauth` :9095); each endpoint
is a `TLSRoute` matched on hostname. Adding a broker = one advertised host + one
TLSRoute, no new ports. The listeners are `type: cluster-ip` (kind has no
LoadBalancer controller, so `loadbalancer` would never go Ready).

| Endpoint | Local address (SNI) | Gateway listener | Strimzi Service |
| --- | --- | --- | --- |
| SCRAM bootstrap | `kafka.local:9094` | `kafka-scram` | `kafka-kafka-scram-bootstrap:9094` |
| SCRAM broker 0/1/2 | `kafka-broker-{0,1,2}.local:9094` | `kafka-scram` | `kafka-kafka-scram-{0,1,2}:9094` |
| mock OAuth bootstrap | `kafka-oauth.local:9095` | `kafka-oauth` | `kafka-kafka-oauth-bootstrap:9095` |
| mock OAuth broker 0/1/2 | `kafka-oauth-broker-{0,1,2}.local:9095` | `kafka-oauth` | `kafka-kafka-oauth-{0,1,2}:9095` |

`scripts/bootstrap/deploy-kafka.sh` adds these hostnames to `/etc/hosts` (all
resolve to `127.0.0.1`, where the kind worker publishes the gateway host ports).
The `kafka-oauth` :9095 gateway listener, its `/etc/hosts` names, and the mock
OAuth rows above are **reserved but not currently wired to a broker listener** —
see **OAuth** below.

## OAuth (not currently deployed — future Keycloak)

The Kafka OAuth listener is intentionally **removed from the deployed `Kafka` CR**
because the vendored Strimzi CRD (chart `strimzi-kafka-operator` 1.1.0) only
declares listener auth types `tls` / `scram-sha-512` / `custom` — it has no
`oauth` type. Applying a `type: oauth` listener makes Argo CD reject the whole
`Kafka` CR (`authentication.clientId: field not declared in schema`), so nothing
in the `kafka` namespace gets created. Everything below is preserved so OAuth can
be re-enabled once a full CRD/operator or a real IdP (Keycloak) is in place.

**Why no IdP is needed to *verify* tokens:** a broker only needs the issuer's
**JWKS** (public keys) to check a token's RS256 signature, plus string checks on
`iss`/`aud`. A shared, product-agnostic mock JWKS endpoint is already deployed —
served inline by kgateway (a `DirectResponse`, **no pod**) in the `mock-oauth`
namespace at
`http://distributed-gateway.kgateway-system.svc.cluster.local/oauth/jwks` (see
`environments/kind/mock-oauth/`, with a `mint-token.sh` helper). This replaced the
earlier nginx `oauth-jwks/` scaffold.

**The listener to restore** (previously port 9095, `type: cluster-ip`, `tls:
true`), once the CRD supports it:

```yaml
- name: oauth
  port: 9095
  type: cluster-ip
  tls: true
  authentication:
    type: oauth
    validIssuerUri: https://mock-oauth.local        # or the Keycloak realm issuer
    jwksEndpointUri: http://distributed-gateway.kgateway-system.svc.cluster.local/oauth/jwks
    userNameClaim: preferred_username
    checkAudience: true
    clientId: kafka-broker
  configuration:
    bootstrap:
      alternativeNames: [kafka-oauth.local]
    brokers:
      - { broker: 0, advertisedHost: kafka-oauth-broker-0.local, advertisedPort: 9095 }
      - { broker: 1, advertisedHost: kafka-oauth-broker-1.local, advertisedPort: 9095 }
      - { broker: 2, advertisedHost: kafka-oauth-broker-2.local, advertisedPort: 9095 }
```

Also re-add the four `kafka-oauth` SNI `TLSRoute`s (backends
`kafka-kafka-oauth-{bootstrap,0,1,2}:9095`) next to the SCRAM routes in
`manifests/cluster/kafka-kgateway.yaml`. The mock OAuth rows in the table above
map each SNI hostname to its backend Service.

**To enable it, pick one:**

1. **Vendor a full Strimzi CRD + matching operator** that includes `type: oauth`
   (cleanest — the native fields shown above just work).
2. **`type: custom` OAUTHBEARER listener** — the CRD *does* allow `custom` with
   `sasl` + `listenerConfig`; configure the OAUTHBEARER server-validator JAAS
   inline. There is no `secrets` field in the trimmed CRD and inline-JAAS quoting
   is finicky, so this needs live iteration.

**With Keycloak (production path):** point `validIssuerUri` at the Keycloak realm
issuer (e.g. `https://keycloak.local/realms/<realm>`) and `jwksEndpointUri` at the
realm's JWKS (`.../protocol/openid-connect/certs`) instead of the mock endpoint;
register a `kafka-broker` client and map `preferred_username`. The gateway
`kafka-oauth` :9095 listener, the `/etc/hosts` names, and the SNI table rows above
are already in place for this.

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

The operator and kind broker images are mirrored now. Add Connect, Bridge,
MirrorMaker, Cruise Control, or any other workload images to `images.yaml`
before introducing their custom resources.
