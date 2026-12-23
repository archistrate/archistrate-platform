# Polaris platform (lakehouse catalog)

Apache Polaris is the platform's **Iceberg REST catalog**: the single
`lakehouse` catalog that Spark (and any future engine — Trino, Flink, DuckDB,
pyiceberg) uses for **Iceberg** tables and, through Polaris "generic tables",
**Delta** tables. Delivered as the `<env>-polaris` ApplicationSet from the
official Helm chart (`1.8.0`). See [platforms/spark](../spark/README.md) for
how Spark uses it.

> TL;DR of the decisions:
> - **No operator**: one stateless server (kind 1, dev 2, prod 3 replicas) +
>   an **app-owned CloudNativePG database** `polaris-db` in `polaris`
>   (relational-jdbc persistence) — the postgres "app-owned instance" model.
> - **CENTRAL catalog governance** (like Kafka topics/users): catalogs,
>   principals, principal/catalog roles and grants are configuration-as-code in
>   the polaris tier (`config/files/polaris.json`), applied by an idempotent
>   config Job.
> - **Mixed auth**: the bootstrapped `root` principal (internal Polaris tokens)
>   is reserved for the config Job + break-glass; engines and users present
>   **Keycloak JWTs** (principal = `preferred_username`, roles from `groups`).
> - **Storage**: FILE on the shared kind lakehouse volume; **S3 with credential
>   vending** on EKS (Polaris assumes a catalog role and hands engines
>   table-scoped STS credentials).

## 1. Architecture

| Wave | Element | What |
| --- | --- | --- |
| -2 | prereq | namespace `polaris`, Argo CD RBAC, `polaris-db` StorageClass (+ local PV on kind) |
| 0 | secrets | ExternalSecrets `polaris-root-credentials`, `polaris-token-broker` (RSA pair shared by all replicas) |
| 0 | db | `cloudnative-pg-cluster` chart → Cluster `polaris-db`; `postInitApplicationSQL` creates `polaris_schema` (Polaris never creates its schema) |
| 1 | bootstrap | `polaris-admin-tool bootstrap` Job (realm `POLARIS` + root principal; idempotent — "already bootstrapped; skipping", exit 0) |
| 2 | server | `polaris` chart (mixed auth, OIDC, relational-jdbc, metrics) |
| 3 | config | `polaris-config` Job (`polaris_config.py`, stdlib, read-then-write, additive; offline tests + verified against a live 1.8.0 server: first run 8–9 changes, re-run 0) |
| 4 | networking | `https://polaris.<host>/api/{catalog,management}` + default-deny NetworkPolicies |
| 4 | monitoring | Grafana dashboard *Lakehouse / Polaris catalog* (metrics: chart ServiceMonitor; needs the monitoring tier) |

Both Jobs are **tracked resources**, not Argo CD hooks
(`argocd.argoproj.io/sync-options: Force=true,Replace=true`). The bootstrap
element contains nothing but its Job, and Argo CD ignores hooks when comparing
state, so as a hook it was always "Synced": auto-sync never ran it, Polaris
answered every call with HTTP 500 (`relation "entities" does not exist`), and
every `kind-polaris-*` app still showed Healthy. Now each element's health is
its Job's result: Progressing while it runs, Healthy when complete, Degraded
when it fails. RollingSync holds the server until bootstrap has completed. A
change to a Job's spec (image, script or payload hash) re-creates it, which
re-runs it. To re-run one by hand, delete the Job and self-heal re-creates it.

The bootstrap Job reads the root credentials from a **file**
(`--credentials-file`, key `bootstrap-credentials.yaml` that the
`polaris-root-credentials` ExternalSecret template renders, mounted read-only,
mode 0440). It never passes them on the command line: the image's
`run-java.sh` logs its full command line and only masks `-D…password=`
options, so `--credential=POLARIS,root,<secret>` used to print the root
secret in the Job logs.

### Authorization model

```
Keycloak token  ──preferred_username──▶ Polaris principal (must exist: config payload)
                ──groups polaris-<r>──▶ PRINCIPAL_ROLE:<r> (only if ALSO granted in Polaris)
PRINCIPAL_ROLE  ──assigned──▶ catalog role ──grants──▶ catalog privileges
```

| Principal role | Catalog role (`lakehouse`) | Privileges | Who |
| --- | --- | --- | --- |
| `lakehouse-admin` | `catalog-admin` | `CATALOG_MANAGE_ACCESS`, `CATALOG_MANAGE_CONTENT` | group `lakehouse-admins` (kind: `platform-admin`) |
| `lakehouse-writer` | `content-writer` | `CATALOG_MANAGE_CONTENT` | `service-account-spark` (Spark jobs + Spark Connect) |
| `lakehouse-reader` | `content-reader` | list/read namespaces, tables, views + `TABLE_READ_DATA` | group `spark-users`; `service-account-clickhouse` ([ClickHouse](../clickhouse/README.md#13-query-the-data-lake)) |

Realm roles `polaris-lakehouse-{admin,writer,reader}` live in every
environment's realm import (scope-mapped into `microprofile-jwt`, so clients
must request that scope). Polaris registers no Keycloak client of its own.

**Issuer**: kind relaxes the issuer check (`quarkus.oidc.token.issuer=any`)
because in-cluster tokens carry `http://iam.kind.archistrate.dev:8080/…` (Keycloak derives it
from the request) while browser/CLI tokens carry `https://iam.kind.archistrate.dev/…`;
signature (realm JWKS from the in-cluster Service — discovery is off because
in-cluster discovery advertises unreachable `iam.kind.archistrate.dev:8080` URLs), expiry and
principal existence are still enforced. dev/prod pin the public issuer.

### Storage (credential vending on EKS)

`storageConfigInfo` (config payload) on EKS: `S3`, `roleArn` = Terraform output
`polaris_catalog_role_arn`, allowed locations `s3://<bucket>/warehouse/`,
`s3://<bucket>/delta/` and `s3a://<bucket>/delta/` (Delta tables written by S3A;
verified that Polaris accepts and registers `s3a://` generic-table locations).
Polaris's Pod Identity role may only `sts:AssumeRole`/`TagSession` the catalog
role; the catalog role (trusting only the Polaris role) has read/write on the
lakehouse bucket. Iceberg clients request
`X-Iceberg-Access-Delegation: vended-credentials`. Generic (Delta) tables get no
vended credentials — Spark reaches them with its own Pod Identity role.

On kind the catalog uses the same **S3** storage in bucket `lakehouse` of the
shared [RustFS](../rustfs/README.md) (`endpoint`/`stsEndpoint` = RustFS,
`pathStyleAccess: true`) and vends the same table-scoped credentials: STS
`AssumeRole` with a session policy (`kmsUnavailable: true`: RustFS has no KMS,
and its STS rejects the `kms:Decrypt` statement on `arn:aws:kms:…:key/*` that
Polaris otherwise adds to every read-only vend). RustFS lets only a permanent user call
`AssumeRole` (temporary web-identity credentials cannot chain), so Polaris
authenticates as the least-privilege IAM user `polaris` (bucket `lakehouse`
only; keys via ESO). That user is the kind analog of the Polaris pod role. The
JVM trusts the platform CA through the trust-manager JKS
(`JAVA_TOOL_OPTIONS`).

**The slash at the end of the catalog's `endpoint` is on purpose** (kind only: dev
and prod set no endpoint). Polaris passes the address on to every engine, and
ClickHouse 26.8 LTS builds a doubled path from it when the slash is missing, so
every Iceberg read ends in a 404
([ClickHouse/ClickHouse#136141](https://github.com/ClickHouse/ClickHouse/issues/136141)).
Spark works either way. Remove it, and this note, when the ClickHouse servers run a
version with the fix (26.11, 26.12, or a later 26.8 patch).

## 2. Operations

- **Add an engine / team**: Keycloak client (SERVICE_ACCOUNT) + realm role grant
  (`platform.archistrate.dev/service-account-realm-roles`), then a principal named
  `service-account-<clientId>` with its principal roles in `polaris.json`.
- **Add a human admin/reader**: principal named after their Keycloak username +
  membership in `lakehouse-admins` / `spark-users`.
- **Break-glass**: `root` credentials in `polaris-root-credentials` (kind vault
  `polaris-local-vault`, AWS SM `archistrate-<env>/polaris`); internal token:
  `curl -u root:<secret> -H 'Polaris-Realm: POLARIS' -d grant_type=client_credentials -d scope=PRINCIPAL_ROLE:ALL https://polaris.<host>/api/catalog/v1/oauth/tokens`.
- **Revocations** are manual (the config Job is additive).
- **Backups**: `polaris-db` holds the catalog (pointers to metadata files);
  back it up together with the lakehouse storage. On kind both are wiped on
  recreate.
- **Upgrades**: [UPGRADING.md "Polaris"](../../infrastructure/UPGRADING.md)
  (server + admin tool in lockstep; Spark's Polaris client on the same minor).

## 3. Deferred / gaps

- Human principals are not auto-provisioned from tokens; token `audiences` are
  not checked.
- No Polaris console/UI (the separate Polaris console project could be added
  behind oauth2-proxy).
- Catalog policies / table maintenance (Polaris policy store) unused.
- Iceberg views, federation (external catalogs) unused.

## 4. Layout

```
infrastructure/
  registry.yaml                         polaris chart pin
  charts/polaris/                       vendored chart
  images/polaris/images.yaml            polaris + polaris-admin-tool
  products/polaris/bootstrap-job/       admin-tool bootstrap Job (kustomize base)
  products/polaris/config-job/          polaris_config.py + Job + tests/
  products/polaris/monitoring/          Grafana dashboard JSON
  environments/<env>/polaris/           polaris-values.yaml, db-cluster-values.yaml, manifests/
  environments/<env>/applicationsets/<env>-polaris.yaml
scripts/bootstrap/deploy-polaris.sh     kind vault seeder (root secret, token-broker RSA pair, /etc/hosts)
```
