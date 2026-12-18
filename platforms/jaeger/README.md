# Jaeger — distributed tracing

The platform's **distributed tracing** backend: [Jaeger](https://www.jaegertracing.io/)
v2 (`2.23.0`, official chart `jaegertracing/jaeger` `4.20.1`) delivered as the
`<env>-jaeger` ApplicationSet. Traces from the **kgateway** edge,
**agentgateway**, **Agent Substrate** and **kagent** (controller + every agent)
land here, so a single agent run is visible as one trace from the browser click
to every model and MCP tool call. Traces are stored in the **platform-shared
OpenSearch** cluster. The UI is at `https://jaeger.<host>` (kind:
`https://jaeger.kind.archistrate.dev`) behind **Keycloak SSO**. kind, dev and prod run the same
tier.

> TL;DR of the decisions:
> - **Jaeger v2 = an OpenTelemetry Collector distribution.** No operator, no
>   CRDs, one `jaeger` namespace (like Polaris). The jaeger chart is rendered
>   **twice**: `jaeger-collector` (OTLP ingest → OpenSearch + RED metrics) and
>   `jaeger-query` (UI/API, read-only). Ingest and UI scale and fail
>   independently, and each has its own least-privilege storage identity. The
>   Jaeger Operator is not used (for v2, upstream points to the Helm chart or
>   the OpenTelemetry Operator).
> - **Storage: the shared OpenSearch cluster** (central model, like Kafka
>   topics). Daily `jaeger-span-*` / `jaeger-service-*` indices, mTLS identities
>   `CN=jaeger-collector` (write) / `CN=jaeger-query` (read), retention by an
>   ISM policy (kind 3d, dev 7d, prod 14d). No new database to run.
> - **Access: one opt-in realm role `jaeger-viewer`** (group `jaeger-users`)
>   enforced by oauth2-proxy. Jaeger has no per-trace RBAC, so the role sees
>   every trace. GenAI **content** (prompts, completions, tool arguments and
>   results) is kept out of traces (kagent `captureContent: false` plus a
>   collector scrub), which keeps that role safe to hand to operators who are
>   not platform admins.
> - **Sampling at the roots, parent-based everywhere else**: kind 100%,
>   dev/prod 10% where a trace starts (kgateway, agentgateway, substrate);
>   kagent's SDKs stay parent-based AlwaysOn (kagent's guidance), so a sampled
>   trace is never cut in half.
> - **Prometheus**: ServiceMonitors for Jaeger's own metrics and for span-derived
>   **RED metrics**, alert rules, and the Jaeger **Monitor (SPM)** tab backed
>   by the monitoring tier's Prometheus. Optional: without the monitoring tier
>   only that element is inert.
> - **No Grafana datasource** (decision): it would let every `grafana-viewer`
>   read traces, bypassing `jaeger-viewer` (Grafana datasource permissions are
>   an Enterprise feature). See §10.

---

## 1. How Jaeger works

A **trace** is the record of one request as it crosses services. It is a tree of
**spans**; each span is one timed operation in one service (an HTTP request,
an MCP tool call, a model call). A span has:

| Field | Meaning |
| --- | --- |
| `trace_id` (16 bytes) | shared by every span of the request |
| `span_id` (8 bytes), `parent_span_id` | the span and the span that caused it — this builds the tree |
| name, kind (SERVER/CLIENT/INTERNAL/…), start, duration, status | what happened, how long, whether it failed |
| attributes (tags) | key/values, e.g. `http.route`, `gen_ai.agent.name`, `gen_ai.request.model`, `error.type` |
| events (shown as **Logs** in the Jaeger UI) | timestamped messages inside the span, e.g. an exception with its stack trace |
| resource | who produced it: `service.name`, `service.namespace`, `deployment.environment.name` |

Jaeger v2 is built on the **OpenTelemetry Collector**: the same binary runs
receivers, processors, exporters and Jaeger's own extensions. The platform uses
two roles of that binary:

```mermaid
flowchart LR
  subgraph producers [Producers: OTLP over gRPC 4317 / HTTP 4318]
    KGW[kgateway edge Envoy]
    AGW[agentgateway]
    SUB[substrate router + control plane]
    KC[kagent controller]
    AG[kagent agents - Substrate actors]
  end
  subgraph jaeger [namespace jaeger]
    COL[jaeger-collector<br/>otlp receiver<br/>memory_limiter, GenAI scrub, batch]
    Q[jaeger-query<br/>UI + API]
    P[jaeger-oauth2-proxy]
  end
  OS[(OpenSearch shared cluster<br/>jaeger-span-YYYY-MM-DD<br/>jaeger-service-YYYY-MM-DD)]
  PROM[(Prometheus<br/>monitoring tier)]
  U[User] -->|https://jaeger.host| P -->|jaeger-viewer only| Q
  producers --> COL
  COL -->|bulk, mTLS CN=jaeger-collector| OS
  COL -->|span_metrics :8889 scraped| PROM
  Q -->|search, mTLS CN=jaeger-query| OS
  Q -->|Monitor tab PromQL| PROM
```

- **jaeger-collector** receives OTLP, applies `memory_limiter` (back-pressure
  instead of OOM), strips GenAI content attributes, batches, and writes to
  OpenSearch through `jaeger_storage_exporter`. The `span_metrics` connector
  turns every span into **RED metrics** (request count, errors, latency
  histogram per service and operation), served on :8889 for Prometheus. It
  installs the index templates at startup.
- **jaeger-query** has no receivers. It serves the UI and the query APIs
  (HTTP `/api/v3` and gRPC :16685), reads traces from OpenSearch and, for the
  Monitor tab, the RED metrics from Prometheus.
- Both expose their own telemetry on :8888 and health on :13133.

## 2. How context — and logs — propagate through a trace

### Trace context (what crosses each hop)

Services do not send spans to each other; they send **context**. Every
instrumented hop reads and writes the W3C **`traceparent`** header:

```
traceparent: 00-5b8efff798038103d269b633813fc60c-eee19b7ec3c1b174-01
             │  └ trace_id (whole request)        └ parent span_id  └ flags: 01 = sampled
```

1. The first instrumented service with no incoming `traceparent` (the
   **root**: kgateway for browser traffic, agentgateway or substrate for
   in-cluster calls) creates a `trace_id` and decides whether to **sample**
   (record) it. kind: always; dev/prod: 10%.
2. It starts its SERVER span and forwards the request with a new
   `traceparent` (same `trace_id`, its own span as parent, the sampled flag).
3. Every downstream service **extracts** the header, makes its spans children
   of it, and **injects** an updated header into its outbound calls (HTTP,
   gRPC, A2A, MCP). Parent-based sampling means it records exactly when the
   flag says so — the decision is made once, at the root.
4. Each service exports its **own** spans asynchronously to jaeger-collector.
   The collector never sees requests, only spans; Jaeger re-assembles the tree
   by `trace_id` / `parent_span_id` at query time.

Proxies that do not trace (oauth2-proxy, substrate's egress gateway) forward
`traceparent` untouched, so the trace continues across them without a span of
their own. `baggage` (arbitrary key/values) is **not** propagated: kagent's
default is `OTEL_PROPAGATORS=tracecontext`, and enabling `baggage` would send
caller metadata on to model providers.

### Logs

There are two kinds of "logs" around a trace:

| | Where it lives | How it relates to the trace |
| --- | --- | --- |
| **Span events** | inside the span, stored in Jaeger | shown under "Logs" in a span (exceptions, retries, state changes). Exported with the span over OTLP. |
| **Application logs** (stdout) | the pod logs (`kubectl logs`; a log store when the platform adds one) | kagent's Go and Python runtimes write single-line JSON with `trace_id`, `span_id` and `trace_flags` on every record emitted inside a span. To go from a slow span to its logs, copy the trace id from Jaeger and search the logs for it. |

The platform does **not** ship application logs over OTLP: Jaeger stores traces
only, and OTLP log export stays off in substrate and kagent (with no
collector for logs, an enabled log exporter retries `localhost:4317` forever).
Log ↔ trace correlation is by `trace_id` today; §10 lists the log-pipeline
options.

## 3. Agent traces — kgateway, agentgateway, substrate and kagent

One user chatting with a kagent agent that uses an OpenSearch MCP tool produces
**one trace**:

```mermaid
sequenceDiagram
  autonumber
  actor U as Browser
  participant KGW as kgateway edge (root span)
  participant OP as kagent oauth2-proxy
  participant AGW as agentgateway (controller route)
  participant KC as kagent controller
  participant RT as substrate atenet-router
  participant A as agent runtime (Substrate actor)
  participant EG as substrate atenet-egress
  participant M as api.openai.com
  participant AGW2 as agentgateway /mcp/actors
  participant OS as OpenSearch MCP
  U->>KGW: POST /api/... (no traceparent)
  Note over KGW: new trace_id, sampled (kind 100% / prod 10%)<br/>SERVER span + CLIENT span (spawnUpstreamSpan)
  KGW->>OP: traceparent
  OP->>AGW: traceparent (no span)
  Note over AGW: span, continues the trace (clientSampling 100%)
  AGW->>KC: traceparent
  Note over KC: otelhttp/otelgrpc SERVER span (config.telemetry)
  KC->>RT: A2A + traceparent
  Note over RT: router span (substrate otel.traces)
  RT->>A: traceparent
  Note over A: a2a.request, invoke_agent, chat model, execute_tool spans<br/>(runtimeDefaults.telemetry, captureContent off)
  A->>EG: model call + traceparent
  EG->>M: (egress, no span)
  A->>EG: MCP call + traceparent + placeholder
  EG->>AGW2: Actor JWT injected
  Note over AGW2: span (frontend tracing policy)
  AGW2->>OS: tool runs as the actor
  A-->>KC: result
  KC-->>U: response
```

In Jaeger this appears as a waterfall: `kgateway-edge` → `agentgateway` →
`kagent-controller` → the substrate router → `<agent>` (with the invoke_agent,
`chat <model>` and `execute_tool <tool>` spans) → `agentgateway` (MCP route).
Model latency, tool latency, retries and the failing hop are visible at a
glance; `gen_ai.request.model`, `gen_ai.usage.*` (token counts) and
`gen_ai.agent.name` are attributes on the spans.

| Integration | What it traces | Configured in | Sampling | Export |
| --- | --- | --- | --- | --- |
| **kgateway** (North/South edge, Envoy) | every request at the edge: root SERVER span + upstream CLIENT span; force a trace with `x-client-trace-id` | `ListenerPolicy jaeger-tracing` in `kgateway-system`, shipped by the jaeger tier (`manifests/integrations/kgateway.yaml`) | `randomSampling` 100 (kind) / 10 (dev/prod); client-forced 100% | OTLP/gRPC → `jaeger-collector:4317` (ReferenceGrant in `jaeger`) |
| **agentgateway** (East/West: A2A, MCP, `/llm/*` egress) | one span per request through Gateway `agentgateway`; continues incoming traces | `AgentgatewayPolicy jaeger-tracing` (`frontend.tracing`) in `agentgateway`, shipped by the jaeger tier (`integrations/agentgateway.yaml`) | `randomSampling` `"true"` (kind) / `"0.1"`; `clientSampling` default 100% | OTLP/gRPC → `jaeger-collector:4317` (ReferenceGrant) |
| **Agent Substrate** | atenet router (actor ingress, an agentgateway) + ate-api-server, ate-controller, atelet | substrate tier: `otel.traces` in `substrate-values.yaml` **and** `atelet-values.yaml` | `parentbased_traceidratio`, `samplingRatio` 1.0 (kind) / 0.1 | OTLP/gRPC → `jaeger-collector:4317`; metrics/logs OTLP off |
| **kagent controller** | gRPC/HTTP server + client spans, runtime-revision GC | kagent tier: `config.telemetry` in `kagent/values.yaml` | parent-based AlwaysOn | OTLP/gRPC → `:4317` |
| **kagent agents** (Substrate actors) | `a2a.request`, `invoke_agent`, model (`chat`) and tool (`execute_tool`) spans, GenAI semantic conventions; resource `kagent.runtime`, `gen_ai.main_agent.*` | kagent tier: `config.runtimeDefaults.telemetry` (all agents; per-agent override via `Harness.spec.env`) | parent-based AlwaysOn | OTLP/**HTTP** → `:4318/v1/traces` (kagent adds the origin to each agent's egress grants; actor traffic leaves via `atenet-egress`) |

**Why the integrations are shipped by the jaeger tier** (AgentgatewayPolicy,
ListenerPolicy): tracing is the jaeger tier's concern. Removing the tier
removes them, so agentgateway and kgateway are never left exporting to a
collector that is gone. The kagent and substrate exporters live in those
tiers' values (they are process configuration). Their comments name the jaeger
tier as the destination; drop those blocks too if the jaeger tier is excluded.

**Content safety.** kagent's `captureContent: false` keeps prompts,
completions and tool payloads off spans. The collector's `attributes/genai_content`
processor additionally deletes `gen_ai.{input,output}.messages`,
`gen_ai.system_instructions`, `gen_ai.tool.call.{arguments,result}` and the Go
ADK's `gcp.vertex.agent.{llm_request,llm_response,tool_call_args,tool_response,data}`,
which the Go ADK writes regardless of the setting (google/adk-go#1634). This
is the same key set as kagent's reference collector (verified: the keys are
gone, span events survive).

## 4. Architecture

| Wave | Element | What |
| --- | --- | --- |
| -2 | prereq | namespace `jaeger` (`platform.archistrate.dev/trust-bundle`), Argo CD RBAC (`jaeger`; `listenerpolicies` only in `kgateway-system`) |
| 0 | certificates | `jaeger-collector-opensearch-client` (CN `jaeger-collector`), `jaeger-query-opensearch-client` (CN `jaeger-query`) from `platform-internal-ca` |
| 0 | secrets | ExternalSecret `jaeger-oauth2-proxy` (client id/secret + cookie secret) |
| 0 | keycloak-client | `KeycloakOIDCClient jaeger` (STANDARD) + its secret, in `keycloak` |
| 1 | collector | chart release `jaeger-collector` |
| 1 | query | chart release `jaeger-query` |
| 1 | oauth2-proxy | `jaeger-oauth2-proxy` Deployment + Service |
| 2 | networking | `HTTPRoute` `jaeger.<host>` (+ http→https), NetworkPolicies |
| 3 | monitoring | chart `products/jaeger/monitoring`: ServiceMonitors, PrometheusRule, NetworkPolicy `prometheus-from-jaeger-query` in `monitoring` — renders only when the Prometheus Operator CRDs exist |
| 3 | agentgateway | `AgentgatewayPolicy jaeger-tracing` + ReferenceGrant |
| 3 | kgateway | `ListenerPolicy jaeger-tracing` + ReferenceGrant |

**Operator product decision (ADDING-A-PRODUCT).** No operator and no CRDs.
The chart creates the workloads itself. Its maintenance CronJobs
(`esIndexCleaner`, `esRollover`, `esLookback`) and the `spark` dependencies
job stay **off**: retention is an OpenSearch ISM policy and the dependency DAG
is not built (§10). One namespace, `jaeger` (the `polaris` precedent for
operator-less services). Upstream hardcodes the chart's config ConfigMap names,
so `chart-patches/jaeger/0001-release-scoped-configmaps.patch` makes them
per release (otherwise collector and query overwrite each other's config).

**Data-plane ownership: central.** One platform tracing backend. Producers do
not run anything; they get onboarded by namespace (collector allow-list) and
export to the shared endpoint. Teams needing isolation would get Jaeger
multi-tenancy (tenant header, §10) before a second Jaeger.

**Cross-tier prerequisites** (keep in `applicationSets.include`):
`<env>-opensearch.yaml` (Jaeger exits at startup if OpenSearch is unreachable),
`<env>-cert-manager.yaml`, `<env>-shared-infra.yaml` (ESO),
`<env>-keycloak.yaml`. Optional: `<env>-monitoring.yaml`,
`<env>-agentgateway.yaml` (wave-3 elements), kgateway (out-of-band).

**Ports.** collector: 4317 OTLP/gRPC, 4318 OTLP/HTTP, 8888 metrics, 8889 span
metrics, 13133 health. query: 16686 UI + HTTP API, 16685 gRPC API, 8888, 13133.
oauth2-proxy: 4180. (The chart's Service also lists legacy Jaeger/Zipkin ports;
nothing listens on them and NetworkPolicy blocks them.)

## 5. Storage and retention (OpenSearch)

| | Setting |
| --- | --- |
| Endpoint | `https://opensearch.opensearch.svc.cluster.local:9200`, TLS verified with `platform-ca-bundle` |
| Identities | collector `CN=jaeger-collector` → `platform_jaeger_write`: `cluster:monitor/main`, `indices:data/write/bulk`, `indices:admin/template/put`; on `jaeger-*`: `create_index`, `write`, `indices:admin/mapping/put`. query `CN=jaeger-query` → `platform_jaeger_read`: `cluster:monitor/main`, `msearch`, `scroll`; on `jaeger-*`: `read`. Certs re-read hourly (`tls.reload_interval`) |
| Indices | `jaeger-span-YYYY-MM-DD`, `jaeger-service-YYYY-MM-DD` (daily), legacy `_template`s `jaeger-span` / `jaeger-service` installed by the collector |
| Shards | 1 primary + 1 replica (kind, dev), 3 + 1 (prod) |
| Retention | ISM `platform-jaeger-retention` (opensearch tier config Job payload `41`): delete after **3d** (kind) / **7d** (dev) / **14d** (prod); attaches automatically to new `jaeger-*` indices |
| Backups | excluded from the dev/prod daily snapshot policy (`-jaeger-*`): traces are telemetry, not data to restore |
| Network | `opensearch-nodes` NetworkPolicy admits `jaeger` on :9200 |

Sizing: the agent-trace volume in a dev loop is tens of MB/day, well within the
shared cluster's disks. Raise prod shards or shorten retention if span volume
grows (watch the `jaeger-span-*` index size in OpenSearch). The UI's search
lookback matches retention (`uiconfig.search.maxLookback`).

## 6. Access control and entitlements

**Recommended model (implemented): one dedicated, opt-in role.**

| Who | Grant | Gets |
| --- | --- | --- |
| Operators / SREs / agent developers who debug | group `jaeger-users` → realm role `jaeger-viewer` | Jaeger UI + query API: every trace, the Monitor tab |
| Everyone else | — | denied by oauth2-proxy |
| kind `platform-admin` | member of `jaeger-users` | (seeded) |

Why not "admins only": tracing is a day-to-day debugging tool for the people
who build and run agents, not an administrative function. Jaeger has **no admin
actions** in the UI. Why not "every signed-in user": Jaeger has **no per-trace
authorization**. A viewer sees URLs, agent and tool names, `user.id` (the
gateway-established user on kagent spans), error messages and latency of every
service. That is operationally sensitive, so access stays opt-in and reviewed,
like any other product group. What keeps the role from being admin-grade
sensitive is that **content is never recorded** (§3). If content capture is
ever turned on for debugging, restrict `jaeger-users` to the few people
allowed to read prompts.

Other paths to the same data (decide consciously):
- OpenSearch `opensearch-user` (`readall`) can read `jaeger-*` in Dashboards.
  Narrow `readall` (exclude `jaeger-*`) if that is not wanted.
- A Grafana Jaeger datasource was **not** added because it would expose
  traces to every `grafana-viewer`.
- `kubectl -n jaeger port-forward svc/jaeger-query 16686` bypasses SSO for
  anyone with port-forward rights in `jaeger` (cluster operators only).

If per-team isolation is needed later: Jaeger **multi-tenancy** (the collector
stamps a tenant per producer, `jaeger_query.multi_tenancy`, one oauth2-proxy
group per tenant), not more roles on one shared view.

## 7. Prometheus integration

| | What |
| --- | --- |
| `ServiceMonitor jaeger` | Jaeger self-metrics of both releases (:8888 `internal-metrics`): `otelcol_receiver_accepted_spans`, `otelcol_receiver_refused_spans`, `otelcol_exporter_sent_spans`, `otelcol_exporter_send_failed_spans`, batch/queue sizes |
| `ServiceMonitor jaeger-span-metrics` | RED metrics from the collector's `span_metrics` connector (:8889): `traces_span_metrics_calls_total{service_name,span_name,span_kind,status_code}`, `traces_span_metrics_duration_milliseconds_bucket` — usable in any Grafana dashboard or alert (e.g. agent error rate per `service_name`) |
| `PrometheusRule jaeger` | `JaegerCollectorDown`, `JaegerStorageExportFailing` (OpenSearch writes failing), `JaegerCollectorRefusingSpans` (memory_limiter back-pressure) |
| Monitor (SPM) tab | jaeger-query reads the RED metrics from `kube-prometheus-stack-prometheus.monitoring:9090` (`normalize_calls/duration`); the jaeger tier ships the narrow NetworkPolicy that lets it in |

Everything renders only when the `monitoring.coreos.com` CRDs exist. Without
the monitoring tier the element is empty and only the Monitor tab errors.
Prometheus is an alternative to OpenSearch as the SPM backend. Jaeger 2.23 can
also compute SPM from OpenSearch (`metric_backends` → the OpenSearch backend),
the fallback if Prometheus is ever removed.

## 8. Environment differences

| | kind | dev | prod |
| --- | --- | --- | --- |
| Images | GHCR mirror | ECR `archistrate-dev/jaeger`, `oauth2-proxy` | ECR `archistrate-prod/...` |
| Replicas | 1 / 1 / 1 (collector / query / proxy) | 3 / 2 / 2, zone + node spread, PDBs | same as dev |
| Resources (collector) | 50m–500m CPU, 128–512Mi | 250m–2 CPU, 512Mi–1Gi | same |
| Sampling at roots | 100% | 10% | 10% |
| Retention / shards | 3d / 1+1 | 7d / 1+1 | 14d / 3+1 |
| Hostname | `jaeger.kind.archistrate.dev` (`/etc/hosts`, gateway cert SAN) | `jaeger.dev.example.com` | `jaeger.example.com` |
| Keycloak TLS | oauth2-proxy `ssl-insecure-skip-verify` (self-signed `iam.kind.archistrate.dev`) | verified | verified |
| Secrets | `jaeger-local-vault` (seeded by `scripts/bootstrap/deploy-jaeger.sh`) | AWS SM `archistrate-dev/jaeger` | AWS SM `archistrate-prod/jaeger` |
| Terraform | — | ECR repo `jaeger` only (no IAM: storage is in-cluster) | same |

## 9. Operations

**Deploy on kind.**
```bash
# Existing kind cluster: the gateway certificate must include jaeger.kind.archistrate.dev.
# deploy-kgateway.sh regenerates tls.crt when a SAN is missing and re-creates
# the edge Gateway proxy. HTTPRoutes and the jaeger ListenerPolicy (category
# `kgateway`, not `all`) survive its `kubectl delete all` cleanup.
kind/scripts/deploy-kgateway.sh
# Push the branch, then let the self-managed root pick up kind-jaeger.yaml (or):
scripts/argocd/deploy-applicationsets.sh kind     # also runs deploy-jaeger.sh (vault + /etc/hosts)
scripts/bootstrap/sync-keycloak-realm.sh kind     # jaeger-viewer / jaeger-users on an existing realm
kind/scripts/use-cluster.sh local                 # (or remote) refreshes the *.kind.archistrate.dev hosts block
```
The opensearch tier must sync first (new roles, NetworkPolicy, ISM payload).
Its securityconfig change re-runs the `securityadmin` Job automatically.
Then open `https://jaeger.kind.archistrate.dev` as `platform-admin`.

**Generate a trace.** Chat with any kagent agent (`https://kagent.kind.archistrate.dev`), or
force one edge request: `curl -k -H 'x-client-trace-id: test-1'
https://kagent.kind.archistrate.dev/`. In Jaeger pick service `kgateway-edge`, or the agent's
name.

**Onboard a new producer.** Export traces only to
`http://jaeger-collector.jaeger.svc.cluster.local:4317` (gRPC) or `:4318`
(HTTP), parent-based sampling, and add its namespace to the `jaeger-collector`
NetworkPolicy in every env (`manifests/networking.yaml`).

**Grant access.** Add the user to `jaeger-users`. It applies at the next login.

**Troubleshooting.**

| Symptom | Cause | Fix |
| --- | --- | --- |
| collector/query CrashLoop: `failed to resolve backend version` | OpenSearch unreachable or TLS/identity not ready | check the opensearch tier is Healthy and the Certificates are Ready; Argo CD retries |
| logs `no permissions for [...] and User [name=jaeger-...]` | role missing an action (e.g. after an upgrade) | add the action to `platform_jaeger_write/_read` in the opensearch securityconfig (all envs) |
| no spans from a producer | NetworkPolicy allow-list, or the producer has no endpoint | add the namespace; check the producer's OTLP env/config |
| controller spans present, agent spans missing | the agent's runtime was compiled before telemetry was enabled | roll the agent (a new runtime revision picks up `runtimeDefaults.telemetry`) |
| Monitor tab empty | monitoring tier absent, or no traffic yet (metrics flush every 15s) | check `traces_span_metrics_calls_total` in Prometheus |
| 403 after Keycloak login | user lacks `jaeger-viewer` | add to `jaeger-users`, sign in again |

## 10. Deferred, gaps and recommended next integrations

- **OpenTelemetry Collector gateway (recommended next step).** Jaeger is the
  traces backend *and* today's OTLP endpoint. A dedicated OTel Collector
  (contrib) in front would add `k8sattributes` (pod/namespace on every span),
  **tail-based sampling** with a load-balancing tier (keep every error/slow
  trace at 10% overall), a file-backed queue, kagent's exact reference
  transforms, and routing of OTLP **logs → OpenSearch** and **metrics →
  Prometheus**. That routing is what would let substrate and kagent turn on
  OTLP logs/metrics. Producers would switch endpoints once.
- **Logs.** No platform log pipeline yet. With OpenSearch already here, a
  Fluent Bit / OTel log pipeline into `logs-*` indices, plus a Jaeger UI
  `linkPatterns` entry ("logs for this trace" → OpenSearch Dashboards
  filtered by `trace_id`), would complete trace ↔ log correlation.
- **More producers.** Keycloak 26 (`tracing-enabled`, login/token spans — shows
  auth latency inside agent traces), Argo CD (`otlp.address`), Argo Workflows,
  Polaris (Quarkus OpenTelemetry), Spark (OTel Java agent), OpenSearch
  (experimental telemetry plugin), Strimzi/Kafka (OTel tracing in Kafka
  Connect/Bridge). Each is a values change plus a namespace in the allow-list.
- **Kafka as an ingest buffer** for high-volume prod (collector → Kafka →
  ingester; Jaeger bundles both). Not needed at agent-trace volumes.
- **Dependency graph** (System Architecture tab): needs the `spark-dependencies`
  batch job against OpenSearch. Off; could run on the platform's Spark tier.
- **Grafana Jaeger datasource**: off by decision (§6); possible once Grafana
  access is aligned with `jaeger-viewer`.
- **OpenSearch Dashboards Trace Analytics** can read Jaeger indices — map
  `jaeger-viewer` to `platform_jaeger_read` + `kibana_user` if wanted.
- **Ingest auth**: OTLP is NetworkPolicy-gated only (AUTH.md §4.11).
- **Content capture** is off; enabling it is a deliberate per-environment
  decision (kagent `captureContent`, remove the collector scrub, restrict
  `jaeger-users`).

## 11. Verification

Done while onboarding (local containers, nothing persisted):

- OpenSearch **3.9.0** with the security plugin, `clientcert` authc and the
  exact `platform_jaeger_write/_read` roles + Jaeger **2.23.0** running the
  **rendered** kind collector/query configs (real mount paths, in-cluster
  hostname): templates and daily indices created, spans written and searched
  (`/api/v3/services`, `/api/v3/traces`), **zero** permission errors; negative
  checks: query identity cannot write, collector cannot read other indices,
  unmapped cert denied. The `index_template` grants were removed after
  observing Jaeger uses legacy `_template` on OpenSearch 3.9.
- GenAI content attributes stripped by the collector; span events kept.
- ISM `platform-jaeger-retention` attached automatically to the new
  `jaeger-span-<date>` index.
- `span_metrics` output names (`traces_span_metrics_calls_total`) and collector
  self-metric names used by the alert rules.
- `jaeger validate` passes for all six rendered configs (kind/dev/prod ×
  collector/query), with no deprecation warnings.
- kagent's own v1.0.0 config loader + protovalidate accept the rendered
  `controller.yaml` (`telemetry`, `runtimeDefaults.telemetry`).
- Strict server-side dry run (throwaway kind cluster with the platform's CRDs)
  of every object for all envs, including the `AgentgatewayPolicy`,
  `ListenerPolicy`, `KeycloakOIDCClient`, monitors, and the ApplicationSets.
- `scripts/staging/validate-helm.sh kind dev prod`; Terraform `validate`.

Not yet verified on a full platform cluster: the end-to-end agent trace
across kgateway → agentgateway → kagent → substrate (all components are
configured; validate after the first sync with §9 "Generate a trace").

## 12. Layout

```
infrastructure/
  registry.yaml                                 jaeger chart pin (4.20.1)
  charts/jaeger/                                vendored chart (+ bitnami common)
  chart-patches/jaeger/0001-release-scoped-configmaps.patch
  images/jaeger/images.yaml                     jaeger 2.23.0 (oauth2-proxy reused)
  products/jaeger/monitoring/                   ServiceMonitors, PrometheusRule, Prometheus ingress
  environments/<env>/jaeger/                    collector-values.yaml, query-values.yaml, manifests/
  environments/<env>/applicationsets/<env>-jaeger.yaml
  environments/<env>/opensearch/manifests/      security (roles), networking, config 41-ism (cross-tier)
  environments/<env>/keycloak/manifests/realm-import.yaml   jaeger-viewer / jaeger-users
  environments/<env>/{kagent,substrate}/        OTLP trace exporters (consumers)
  terraform/environments/<env>/main.tf          ECR repo `jaeger`
scripts/bootstrap/deploy-jaeger.sh              kind vault seeder + /etc/hosts
kind/scripts/deploy-kgateway.sh                 gateway cert SAN jaeger.kind.archistrate.dev
```
