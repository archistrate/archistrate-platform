# RustFS — kind S3 stand-in

The platform-shared **S3-compatible object store for kind**:
[RustFS](https://github.com/rustfs/rustfs) `1.0.7` (Apache-2.0, official chart
`rustfs/rustfs` `1.0.7`), delivered as the `kind-rustfs` ApplicationSet. Every
product that uses **AWS S3 in dev/prod** uses RustFS on kind with the **same
client configuration**. Only the endpoint, path-style addressing, the private
CA and the credential source differ. dev and prod have **no rustfs tier**:
they use real S3 buckets (Terraform `modules/platform`) with EKS Pod Identity.

> TL;DR of the decisions:
> - **Standalone, one drive, host-backed, never wiped.** One pod on worker3,
>   with a static Retain local PV on `local_mount/rustfs-data`. Each bucket is
>   a plain host directory. `kind/scripts/deploy-kind-argocd.sh` does **not**
>   wipe it, because it holds what must outlive the cluster (database backups).
>   Delete it by hand to start empty.
> - **HTTPS only, like S3.** The server certificate comes from cert-manager
>   (`platform-internal-ca`). Clients verify it with the trust-manager bundle
>   `platform-ca-bundle` (ConfigMap, or a Secret of the same name).
> - **Root keys = the AWS account root user.** They come from ESO
>   (`rustfs-root-credentials`) and are used only by the server and the
>   `rustfs-iam` Job.
> - **Workload identity = STS web identity, the kind analog of IRSA.** RustFS
>   trusts this cluster's ServiceAccount issuer (hidden OIDC provider `k8s`).
>   A pod mounts a projected ServiceAccount token (audience `rustfs-sts`), and
>   its AWS SDK calls `AssumeRoleWithWebIdentity` on the S3 endpoint for 1h
>   credentials. RustFS maps the token's `sub`
>   (`system:serviceaccount:<ns>:<sa>`) to the policy of that exact name. A
>   token for any other audience, or for an unmapped ServiceAccount, is
>   rejected. No keys exist.
> - **Static IAM users only where STS cannot work.** Polaris needs `AssumeRole`
>   to vend table-scoped credentials, and RustFS allows that only for permanent
>   users. The Argo Workflows executor cannot mount a projected token. Each
>   gets a least-privilege user, with its key in its own vault Secret
>   `rustfs-iam-<user>-local-vault`. The consumer's ESO identity may `get`
>   exactly that Secret
>   ([consumer-access.yaml](../../infrastructure/environments/kind/rustfs/manifests/consumer-access.yaml)).
> - **IAM as code.**
>   [iam.yaml](../../infrastructure/environments/kind/rustfs/manifests/iam.yaml)
>   `grants.txt` lists one principal per line (`sa:<ns>:<sa>` or `user:<name>`)
>   with its bucket, optional key prefixes, and `rw` or `rd` access. A
>   PostSync Job generates and applies the policies.
> - **Console = Keycloak SSO** at `https://rustfs.local`. Realm roles
>   `rustfs-admin` and `rustfs-viewer` map to RustFS policies of the same name
>   through the `microprofile-jwt` `groups` claim
>   ([platforms/keycloak](../keycloak/README.md#rustfs-console-sso-product-owned-client-kind-only)).
> - **Network: default-deny.** The S3 API (`:9000`) is reachable only from the
>   consumer namespaces; the console (`:9001`) only through kgateway.

## Endpoint

| | |
|---|---|
| S3 API (in-cluster only) | `https://rustfs-svc.rustfs.svc.cluster.local:9000` |
| CA | `platform-ca-bundle` (`ca.crt`) in namespaces labelled `platform.devenv/trust-bundle: "true"` |
| Addressing | path-style |
| Region | `us-east-1` |
| Console | `https://rustfs.local` (Keycloak SSO) |

## Consumers

| Principal | Bucket (prefixes) | Consumer | dev/prod equivalent |
|---|---|---|---|
| `sa:<ns>:<cluster>` ×6 | `cnpg-<cluster>` | CNPG Barman Cloud backups of `keycloak-db`, `kagent-db`, `grafana-db`, `polaris-db`, `substrate-db`, `agentregistry-db` (token via `projectedVolumeTemplate`) | (not wired yet: S3 bucket + Pod Identity per cluster) |
| `sa:ate-system:ate-api-server`, `sa:ate-system:atelet` | `ate-snapshots` | Agent Substrate snapshots (chart patch `objectstore-web-identity`) | `devenv-<env>-substrate-snapshots`, Pod Identity |
| `sa:opensearch:opensearch` | `opensearch-snapshots` | OpenSearch repository `platform-s3` (repository-s3 IRSA settings) | `devenv-<env>-opensearch-snapshots`, Pod Identity |
| `sa:spark:spark` | `lakehouse` | Spark drivers + executors: Delta, event logs, checkpoints (S3A) | `devenv-<env>-spark-lakehouse`, Pod Identity |
| `sa:spark:spark-history-server` | `lakehouse` (`spark-events/`, read + delete) | Spark History Server | same, Pod Identity |
| `user:polaris` | `lakehouse` | Polaris: Iceberg metadata + vended table-scoped credentials (`AssumeRole` + session policy) | Polaris pod role → catalog role |
| `user:argo-workflows` | `argo-workflows-artifacts` | Argo Workflows artifacts + archived logs | `devenv-<env>-argo-workflows-artifacts`, Pod Identity |

## Database backups and restore

Every app-owned CNPG cluster archives WAL continuously and takes a base backup
at creation and daily, through the Barman Cloud plugin, to its own bucket.
`scripts/bootstrap/cnpg-backups.sh` gives each cluster lifetime its own archive
folder (`<cluster>-<UTC timestamp>`), restores clusters on bootstrap, and
restores on command. See
[platforms/postgres](../postgres/README.md#backups-and-restore-kind).

## Onboarding a consumer

Prefer web identity:

1. Add `sa:<namespace>:<serviceaccount> <bucket> <prefixes|*> <rw|rd>` to
   `grants.txt` in `manifests/iam.yaml`, and the namespace to the allow-list in
   `manifests/networking.yaml`.
2. In the workload's pod spec, add a projected `serviceAccountToken` volume
   (`audience: rustfs-sts`, `expirationSeconds: 3600`) and these variables for
   the AWS SDK:
   - `AWS_WEB_IDENTITY_TOKEN_FILE`: the token path
   - `AWS_ROLE_ARN`: any `arn:aws:iam::000000000000:role/<name>`. The SDK
     requires one; RustFS authorizes by `sub`.
   - `AWS_ENDPOINT_URL_STS`: `https://rustfs-svc.rustfs.svc.cluster.local:9000`
   - `AWS_REGION`: `us-east-1`
   - The CA: `AWS_CA_BUNDLE`, or for Java the JKS `truststore.jks` in
     `platform-ca-bundle`.

   Label the namespace `platform.devenv/trust-bundle: "true"`. Configure the
   S3 client exactly as for AWS, plus the endpoint and path-style access.

Static key (only if the client cannot use STS web identity):

1. Add `user:<name> ...` to `grants.txt` and the user to `IAM_USERS` in
   [deploy-rustfs.sh](../../scripts/bootstrap/deploy-rustfs.sh).
2. Add the vault Secret `rustfs-iam-<name>-local-vault` to the
   `rustfs-iam-users` ExternalSecret and the reader Role in
   `manifests/external-secrets.yaml`.
3. Grant the consumer's ESO identity in `manifests/consumer-access.yaml`.
4. Ship `<tier>/manifests/rustfs-credentials.yaml`: ServiceAccount
   `external-secrets-rustfs`, SecretStore `rustfs-iam`, and an ExternalSecret
   (access key = the user name).

## Operations

```bash
# (Re)seed the vault Secrets (root keys, console client secret, IAM users).
scripts/bootstrap/deploy-rustfs.sh kind

# Ad-hoc admin with the rc CLI and the root keys (the pod label passes the
# NetworkPolicy).
kubectl -n rustfs run rc --rm -it --restart=Never --image=ghcr.io/senglehardt/images/rc:v0.1.38 \
  --labels=app=rustfs-iam --env=HOME=/tmp --command -- sh
#   rc alias set root https://rustfs-svc.rustfs.svc.cluster.local:9000 <root-access-key> <root-secret-key> --insecure
#   rc admin user list root
```

The vault Secrets survive a kind recreate (`scripts/bootstrap/local-vaults.sh`).
Even with fresh keys the persisted data stays usable: RustFS reads its root
keys from the environment, and the `rustfs-iam` Job re-sets every user's secret
key from the vault on its next sync.

## Not verified live (check on first deploy)

Verified offline (Docker, RustFS 1.0.7, a Kubernetes-shaped test issuer):
- web-identity STS with the AWS CLI and boto3's default chain;
- `sub`-named policies and prefix-scoped grants;
- audience and unmapped-ServiceAccount rejection;
- `AssumeRole` + session policy for a permanent user (Polaris vending);
- the `rustfs-iam` Job.

Check on the first deploy:
- **Discovery:** RustFS discovery of the kind API server issuer
  (`service-account-jwks-uri`, anonymous discovery binding, cluster CA in
  `rustfs-oidc-ca`). `deploy-rustfs.sh` must run after RustFS exists to add the
  cluster CA.
- **Java and Go SDKs:** `AWS_ENDPOINT_URL_STS` for the Java SDK (Spark,
  OpenSearch uses `-Daws.stsEndpointOverride`) and the Go SDK (Substrate).
- **Barman restores:** the CNPG recovery Job pod getting `/projected` (backups
  run in instance pods, which do).
- **Polaris vending** through RustFS STS, end to end with Spark.
- **Console SSO:** RustFS outbound trust for `https://iam.local`, the console
  OIDC round trip, and the kgateway `BackendTLSPolicy` re-encrypt.
