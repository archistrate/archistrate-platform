# Shared mock OAuth (kind, local testing only)

A **stateless, product-agnostic** OAuth 2.0 / OIDC signing identity for the
local `kind` stack. It exists so we can exercise **real JWT validation**
(`type: oauth` on Kafka, JWT middleware in apps, ...) without running an identity
provider.

## What it is

- A **JWKS endpoint served directly by kgateway** — a `DirectResponse` + an
  `HTTPRoute` on the shared `archistrate-gateway`. **No pod, no nginx, no image.**
  Envoy returns the JSON inline the instant the gateway is programmed.
- A throwaway RSA keypair (`signing.key` / `signing.pub`) and a `mint-token.sh`
  helper that signs RS256 test tokens with it.

```
consumer ──GET /oauth/jwks──▶ kgateway (Envoy) ──inline──▶ { public keys }
   │                                                            ▲
   └── verifies token RS256 signature + iss/aud locally ────────┘
```

## In-cluster endpoint

```
http://archistrate-gateway.kgateway-system.svc.cluster.local/oauth/jwks
```

The `HTTPRoute` has no hostname (matches on path for any Host), so consumers can
fetch it via the gateway ClusterIP Service directly.

## Contract (every consumer agrees on these)

| Field | Value |
| --- | --- |
| issuer (`iss`) | `https://mock-oauth.kind.archistrate.dev` |
| audience (`aud`) | the consumer's `clientId` (Kafka uses `kafka-broker`) |
| username claim | `preferred_username` |
| `kid` / `alg` | `mock-oauth-key` / `RS256` |

## Why no Keycloak

A JWT validator only needs the **public keys (JWKS)** to check a token's
signature, plus string comparisons on `iss` and `aud`. It never calls a live IdP
at runtime. So a static JWKS + hand-minted tokens fully exercise
signature/issuer/audience validation. Keycloak (or any real IdP) adds live user
login, token *issuance*, key rotation, revocation, and admin/SSO/LDAP — none of
which the *validation* path needs for local testing.

## Reusability

This is deliberately **not** owned by Kafka. It lives in its own `mock-oauth`
namespace and any product points its `jwksEndpointUri` / issuer at the same
shared endpoint. Adding a consumer needs zero changes here (just mint tokens with
the right `aud`).

## Mint a test token

```bash
# default: aud=kafka-broker, preferred_username=app-user, 1h TTL
./mint-token.sh

# custom claims
./mint-token.sh --user alice --aud kafka-broker --sub app-1 --ttl 3600
```

Use it as the OAUTHBEARER token from a Kafka client, e.g.:

```properties
sasl.mechanism=OAUTHBEARER
security.protocol=SASL_SSL
sasl.jaas.config=org.apache.kafka.common.security.oauthbearer.OAuthBearerLoginModule required \
  oauth.access.token="<paste token>";
sasl.login.callback.handler.class=io.strimzi.kafka.oauth.client.JaasClientOauthLoginCallbackHandler
```

## Rotate the key

```bash
./mint-token.sh --rotate     # regenerates signing.key + rewrites manifests/jwks.yaml
```

Re-apply `manifests/` and restart consumers to pick up the new key.

## Deployment

Bootstrapped with the gateway in
[kind/scripts/deploy-kgateway.sh](../../../../../kind/scripts/deploy-kgateway.sh)
(`kubectl apply -k manifests/`), so the JWKS is live before any product starts —
Strimzi fails fast if `jwksEndpointUri` is unreachable at broker boot.

> **TEST-ONLY.** `signing.key` is a throwaway committed on purpose for turnkey
> local testing. It is never used in dev/prod and is not a secret.

## Stateless Design

`mock-oauth` is intentionally podless: it has only an `HTTPRoute` and a
`DirectResponse`.

The JWKS response is served by the kgateway data plane pod in
`kgateway-system`, not by a `Deployment` in `mock-oauth`.

Seeing zero pods in `mock-oauth` is expected and correct.
