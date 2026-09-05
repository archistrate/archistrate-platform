# Database Migrations

This directory is a placeholder for database schema migration strategy.
The right approach depends on your application stack. The options are
documented below — come back and implement one when you have an example
application to wire up.

---

## What migrations are

A migration is a versioned, incremental SQL change that moves the database
schema from one known state to the next. Each migration runs exactly once, in
order, and the tooling records which ones have already been applied.

```
V001__create_users_table.sql
V002__add_email_index.sql
V003__add_reporting_role.sql
```

Migrations live in the **application repo**, not in `devenv`. The application
owns its schema; `devenv` owns the infrastructure. When multiple applications
share the same cluster, each manages its own migrations independently.

---

## Option A — ArgoCD PreSync hook (recommended for GitOps)

The GitOps-native approach. ArgoCD runs a Kubernetes Job before every sync.
If the Job fails, ArgoCD does not proceed with the rest of the deployment.

```yaml
# migrations-job.yaml  (lives in your app repo, under argocd/ or k8s/)
apiVersion: batch/v1
kind: Job
metadata:
  name: db-migrate
  annotations:
    argocd.argoproj.io/hook: PreSync          # runs before every sync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
spec:
  template:
    spec:
      serviceAccountName: your-app
      containers:
      - name: migrate
        image: your-app:$(IMAGE_TAG)           # your app image with SQL baked in
        command: ["psql", "-f", "/app/migrations/"]
        env:
        - name: PGHOST
          value: postgres-rw.postgres.svc.cluster.local
        - name: PGDATABASE
          value: appdb
        - name: PGUSER
          valueFrom:
            secretKeyRef:
              name: postgres-app
              key: username
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: postgres-app
              key: password
        - name: PGSSLMODE
          value: require
      restartPolicy: OnFailure
```

**When to use:** you are deploying via ArgoCD and want migrations to be a
first-class part of every deploy with zero extra tooling.

**Pros:**
- Pure Kubernetes — no extra CLI or library dependency
- Fully GitOps — reviewed in PRs, triggered on sync
- ArgoCD blocks the deploy if migrations fail

**Cons:**
- Requires your app image to include the SQL files or a migration runner
- Idempotent migrations are strongly recommended (use `IF NOT EXISTS`, etc.)
- No built-in migration state tracking — you manage that yourself or use a
  lightweight schema version table

---

## Option B — ArgoCD sync waves (ordered resource creation)

Similar to PreSync hooks but uses wave ordering. Resources in lower waves are
applied and healthy before higher waves start. Use this when you have multiple
resources that must be created in a specific order.

```yaml
# migrations-job.yaml
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "0"   # runs before wave 1 (your app deployment)

# app-deployment.yaml
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "1"
```

**When to use:** you need ordered resource creation within a single ArgoCD
Application and migrations are one step in a larger sequence.

---

## Option C — Flyway (dedicated migration tooling)

[Flyway](https://flywaydb.org/) is the most widely used migration tool in the
JVM ecosystem but works with any language. It tracks applied migrations in a
`flyway_schema_history` table and applies pending ones in version order.

```bash
# Run from CI or locally (requires Flyway CLI or Docker)
flyway \
  -url=jdbc:postgresql://localhost:5432/appdb \
  -user=appuser \
  -password=$PGPASSWORD \
  -locations=filesystem:./migrations \
  migrate
```

Migration files follow Flyway's naming convention:

```
V1__create_users.sql
V2__add_email_column.sql
R__reporting_view.sql     # R = repeatable, re-runs when checksum changes
```

**When to use:** Java/Spring Boot apps (Flyway is the default), or any team
that wants a full migration history table, checksums, and repair tooling.

**Pros:**
- Rich migration history and validation
- Repeatable migrations (R__ prefix) for views and functions
- Strong community, good tooling

**Cons:**
- Additional dependency
- Needs a separate migration runner step in CI or a Kubernetes Job

---

## Option D — Liquibase

Similar to Flyway but supports XML, YAML, JSON, and SQL changeset formats.
Common in enterprise Java environments. Provides rollback support that Flyway
lacks in its community edition.

**When to use:** you need rollback support or are working in an enterprise
environment where Liquibase is already standardised.

---

## Option E — golang-migrate

A lightweight Go library and CLI for running SQL migrations. Popular in Go
applications and easy to embed directly in your app binary.

```go
// Runs migrations at app startup — no separate Job needed
m, _ := migrate.New("file://migrations", dbURL)
m.Up()
```

**When to use:** Go applications that want migrations to run at startup
without a separate Kubernetes Job or CI step.

---

## Choosing between options

| Scenario | Recommendation |
|---|---|
| GitOps with ArgoCD, any language | Option A (PreSync hook) |
| Java / Spring Boot | Option C (Flyway) |
| Go application | Option E (golang-migrate) |
| Need rollback support | Option D (Liquibase) |
| Simple scripts, no framework | Option A with raw `psql` |

---

## What to put in migrations vs the cluster manifest

| Concern | Where |
|---|---|
| Database exists, owned by role | `databases:` list in `<env>/postgres/cluster-values.yaml` |
| Login role exists, password managed | `cluster.roles` in `<env>/postgres/cluster-values.yaml` + ESO |
| Initial bootstrap grants | `cluster.initdb.postInitSQL` in the cluster values (one-time only) |
| Table/column/index changes | Migration files (this directory) |
| View / function changes | Migration files (use repeatable R__ in Flyway) |
| Role GRANT changes over time | Migration files |

Keep the cluster values focused on cluster topology, roles, and TLS policy.
All schema evolution belongs in migration files. The environment cluster values
live under `infrastructure/environments/<env>/postgres/cluster-values.yaml`.

---

## The CNPG `Database` CRD

CloudNativePG provides a first-class `Database` resource for declaratively
managing databases within a cluster. It handles database creation, ownership,
and encoding — but not tables, columns, or grants (those belong in migrations).

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata:
  name: mydb
  namespace: postgres
spec:
  cluster:
    name: postgres
  name: mydb
  owner: mydbuser       # PostgreSQL role that owns the database
  encoding: UTF8
  locale: C
```

**Where it lives:** the `databases:` list in each
`infrastructure/environments/<env>/postgres/cluster-values.yaml`. The cluster
chart renders the `Database` CR. This keeps database lifecycle in the same
values file as cluster topology while remaining chart-native.

**What it does:**
- Creates the PostgreSQL database if it does not exist
- Sets the owner role
- CNPG reconciles it continuously — if the database is dropped it will be
  recreated

**What it does not do:**
- Create the owner role (that goes in `cluster.roles`)
- Create tables or schemas (that goes in migration files)
- Manage grants beyond database-level ownership

See the `databases:` and `cluster.roles` entries in
[`../../../infrastructure/environments/kind/postgres/cluster-values.yaml`](../../../infrastructure/environments/kind/postgres/cluster-values.yaml)
for a complete working example for `mydb`, and
[`../../../infrastructure/environments/kind/postgres/manifests/external-secrets.yaml`](../../../infrastructure/environments/kind/postgres/manifests/external-secrets.yaml)
for the matching ESO secret.

---

## Connecting to postgres for local migration runs

```bash
# Postgres is exposed on localhost:5432 via the kgateway TCPRoute.
# No port-forward needed — connect directly as long as the KIND cluster is running.
# See infrastructure/environments/kind/postgres/manifests/networking.yaml (TCPRoute + ReferenceGrant)
# and kind/scripts/deploy-kgateway.sh (port 5432 extraPortMapping).

# Retrieve credentials from ESO-managed secrets
export PGUSER=$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.username}' | base64 -d)
export PGPASSWORD=$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.password}' | base64 -d)
export PGHOST=127.0.0.1
export PGPORT=5432
export PGDATABASE=appdb
export PGSSLMODE=require

psql   # or: flyway migrate / golang-migrate up
```
