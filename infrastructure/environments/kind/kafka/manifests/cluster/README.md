# Why TLSRoute + SNI with Kgateway?

## SNI (Server Name Indication)
When a TLS client opens a connection, the very first message (the `ClientHello`) includes, **in the clear, before any encryption**, the hostname it's trying to reach. That field is SNI. It exists so one IP+port can host many TLS servers (like name-based virtual hosting, but for TLS).

The key property: a proxy can read the SNI **without terminating TLS** — it peeks at the hostname, then forwards the still-encrypted bytes to the right backend. That's "TLS passthrough."

## TLSRoute vs the others
Gateway API has three route kinds, each binding to a different Envoy/kgateway filter chain:

| Route | Layer | What it inspects | Terminates TLS? |
|---|---|---|---|
| `HTTPRoute` | L7 | HTTP method/path/headers | yes (needs to parse HTTP) |
| `TCPRoute` | L4 | nothing — raw bytes | no |
| `TLSRoute` | L4 + SNI | the SNI hostname only | no (passthrough) |

So `TLSRoute` is the sweet spot for an encrypted, non-HTTP protocol: it routes by **hostname** like HTTPRoute, but forwards the raw encrypted stream like TCPRoute. The backend (a Kafka broker) still does the actual TLS termination with its own cert.

## Why it matters for Kafka specifically
Kafka's client bootstrap flow is the catch: a client connects to a bootstrap address, and the broker replies with **advertised addresses** telling it exactly which `host:port` to use for each broker. Every broker therefore needs its own externally-reachable address. Two ways to give it one:

```mermaid
graph TB
  subgraph "Per-port TCPRoute (what you had)"
    C1[client] -->|":9094"| B0[broker-0]
    C1 -->|":19094"| B1[broker-1]
    C1 -->|":29094"| B2[broker-2]
  end
  subgraph "TLSRoute + SNI (what you have now)"
    C2[client] -->|"SNI kafka-broker-0.kind.archistrate.dev :9094"| S0[broker-0]
    C2 -->|"SNI kafka-broker-1.kind.archistrate.dev :9094"| S1[broker-1]
    C2 -->|"SNI kafka-broker-2.kind.archistrate.dev :9094"| S2[broker-2]
  end
```

- **Per-port (TCPRoute):** distinguish brokers by **port**. Each broker = a new Gateway listener + a new kind `hostPort` + a new `extraPortMapping` + a new route. That's the "port sprawl."
- **SNI (TLSRoute):** distinguish brokers by **hostname** on a single shared port (`9094`). Each new broker = one advertised host + one `TLSRoute`. Zero new ports.

## Why it "comes up again"
It's the same underlying tension resurfacing at each step:

1. When you first wanted external Kafka access, you had **one route/port per endpoint**.
2. I flagged that this doesn't scale — adding brokers means adding ports — and named the fix: TLSRoute + SNI.
3. You chose to keep TCPRoutes at the time (reasonable for one broker).
4. **Then you asked for 3 brokers** — which is exactly the moment the port sprawl becomes real (you'd have needed `19094/29094/19095/29095` + matching Gateway listeners, hostPorts, kind mappings, and routes).

So it "came up again" because scaling brokers is *the* trigger that makes per-port painful, and SNI is the standard, scale-invariant answer. It's not Kafka-specific — it's the general pattern for exposing multiple TLS backends (databases, gRPC, MQTT, other brokers) through one gateway port. Your current setup now uses it: `kafka-scram` :9094 and `kafka-oauth` :9095, with all bootstraps/brokers separated purely by hostname.

One trade-off worth remembering: SNI routing **requires TLS** (there's no hostname to read on a plaintext connection), and it's **passthrough** — the gateway can't see or modify anything inside the stream (no L7 features), which is exactly what you want for an opaque protocol like Kafka.
