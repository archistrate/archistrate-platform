# prod environment (EKS) — deployment runbook

The `prod` environment is the **EKS/cloud** sibling of `kind`. It deploys the same
product set via the same ApplicationSet GitOps pipeline, but swaps kind's local
fakes for AWS-native, enterprise patterns. **kind is untouched** — this doc and
tree only concern prod (and, by extension, prod).

## What's here (parity with kind)

Every real kind product is present (kind-only test helpers `mock-oauth` and
`deprecated` are intentionally omitted):

```
environments/prod/
├── applicationsets/      prod-{shared-infra,postgres,keycloak,kafka,kagent,agentgateway,argo-workflows}.yaml
├── bootstrap/values.yaml Argo CD overlay (HA, Keycloak SSO, ECR image, *.example.com)
├── external-secrets/     ESO operator + shared AWS Secrets Manager ClusterSecretStore
├── postgres/             CloudNativePG operator (cluster-wide)
├── keycloak/             operator + dedicated CNPG DB + realm (two-project split)
├── kafka/                Strimzi operator + KRaft cluster (OAuth listener)
├── kagent/               controller + UI + oauth2-proxy + dedicated CNPG DB
├── agentgateway/         East/West AI gateway + Keycloak JWT policy
└── argo-workflows/       Workflows + Events + dedicated CNPG archive DB
```

## How prod differs from kind

| Concern | kind | prod (EKS) |
| --- | --- | --- |
| Secrets backend | kubernetes-provider `SecretStore` over an in-cluster mock vault (seeded by scripts) | **AWS Secrets Manager** via a shared `aws-secrets-manager` **ClusterSecretStore** (EKS Pod Identity) |
| Storage | static local-path PVs pinned to workers | **gp3** EBS, dynamically provisioned (Retain for roots of trust) |
| Image registry | GHCR mirror (`ghcr.io/senglehardt/images/...`) | **ECR** (`<account>.dkr.ecr.us-east-1.amazonaws.com/devenv-prod/...`) |
| Image pull auth | kubelet `config.json` | node IAM role (`AmazonEC2ContainerRegistryReadOnly`) |
| Hostnames | `*.local` + `/etc/hosts` | `*.example.com` (Route53 + ACM/CA-signed TLS) |
| Argo CD OIDC | self-signed prod cert (`insecure.skip.verify`) | CA-signed cert, no skip-verify |
| Argo Workflows SSO | local dev client secret, `insecureSkipVerify: true` | client secret from AWS SM via ESO, CA-signed cert |
| Argo Workflows artifacts | none | **S3** (`devenv-prod-argo-workflows-artifacts`) via EKS Pod Identity |

Because ESO uses one **ClusterSecretStore**, prod drops all the per-namespace
`SecretStore`/`ServiceAccount`/reader-`Role` plumbing kind needs — each
`ExternalSecret` references the cluster store directly.

## Prerequisites (before `deploy-argo-cd.sh prod`)

1. **Provision the substrate** (see [`terraform/README.md`](../../terraform/README.md)):
   ```bash
   cd infrastructure/terraform/environments/prod
   terraform init && terraform apply
   aws eks update-kubeconfig --name devenv-prod --region us-east-1
   ```
2. **Mirror images into ECR** — push every tag the prod values reference into the
   ECR repos Terraform created (`devenv-prod/<image>`). (A prod/prod analog of
   `scripts/staging/mirror-images.sh`; wire an ECR target before go-live.)
3. **Install kgateway + the Kubernetes Gateway API CRDs** out-of-band (the prod
   analog of `kind/scripts/deploy-kgateway.sh`), plus the AWS Load Balancer
   Controller / ExternalDNS so the `distributed-gateway` gets a real LB + DNS.
4. **Create the AWS Secrets Manager secrets** ESO reads (JSON documents). These
   are the prod replacement for kind's mock vault — **never commit their values**:

   | Secret name | JSON keys |
   | --- | --- |
   | `devenv-prod/keycloak` | `db-username`, `db-password`, `db-superuser-username`, `db-superuser-password`, `admin-username`, `admin-password`, `operator-client-id`, `operator-client-secret` |
   | `devenv-prod/kafka` | `client-secret` |
   | `devenv-prod/kagent` | `OPENAI_API_KEY`, `oidc-client-secret`, `oidc-cookie-secret` |
   | `devenv-prod/agentgateway` | `client-secret`, `ui-oidc-client-secret` (UI SSO — feeds both the `agentgateway-ui` Keycloak client and the oauth2-proxy), `ui-cookie-secret` (16/24/32 bytes) |
   | `devenv-prod/argo-workflows` | `oidc-client-secret` (Argo Workflows UI SSO — feeds both the Keycloak client and `argo-server-sso`), `webhook-token` (bearer token for the public Argo Events webhook) |

   Example:
   ```bash
   aws secretsmanager create-secret --name devenv-prod/kagent \
     --secret-string '{"OPENAI_API_KEY":"sk-...","oidc-client-secret":"...","oidc-cookie-secret":"..."}'
   ```
5. **Argo CD OIDC client secret** — seed `oidc.keycloak.clientSecret` into
   `argocd-secret` at bootstrap (from `devenv-prod/keycloak` or a dedicated entry),
   matching the `argocd` client in `keycloak/manifests/realm-import.yaml`. The
   placeholder in `bootstrap/values.yaml` must be replaced for real SSO.
6. **Argo Workflows SSO + artifacts.** The UI logs in via the product-owned
   `argo-workflows` Keycloak client (`argo-workflows/manifests/keycloak-client.yaml`)
   at `https://workflows.example.com/argo-workflows`; admins need the
   `argo-workflows-admin` realm role (group `argo-workflows-admins`, created by
   the realm import — add it by hand if the realm already existed, see
   [platforms/argo-workflows/README.md](../../../platforms/argo-workflows/README.md#sso-keycloak-oidc)).
   Artifacts go to the S3 bucket `devenv-prod-argo-workflows-artifacts`, created
   by Terraform together with the Pod Identity roles for the `argo-workflows`
   (read/write) and `argo-workflows-server` (read) ServiceAccounts.
7. **Argo Events webhook security.** `https://events.example.com/trigger` is
   publicly reachable; the `webhook` EventSource rejects requests without
   `Authorization: Bearer <webhook-token>`. Generate a strong random token
   (`openssl rand -hex 32`), store it only in `devenv-prod/argo-workflows`, share
   it only with callers that must trigger workflows, and rotate it if leaked.
   Without the key the EventSource stays unhealthy and networking never syncs. See
   [platforms/argo-workflows/README.md](../../../platforms/argo-workflows/README.md#webhook-eventsource--security).

## Deploy

```bash
scripts/bootstrap/deploy-argo-cd.sh prod
```

This installs Argo CD via the bootstrap chart (overlay
`environments/prod/bootstrap/values.yaml`) and hands over to the static
ApplicationSets. From there it is pure GitOps — `git push` + sync. Toggle a
product with `applicationSets.include` in the bootstrap overlay; branch-test with
`ARGOCD_TARGET_REVISION=<branch>` exactly as on kind (see
[`UPGRADING.md`](../../UPGRADING.md)).

## Still placeholder (wire before go-live)

- `*.example.com` → your real domain; the ECR account id `111122223333` →
  your account; `us-east-1` → your region.
- AWS LB Controller IAM policy → the pinned upstream `iam_policy.json`.
- ESO secret values, ACM/CA certificates, Route53 hosted zone.
- **Argo Workflows / Argo Events `ServiceMonitor`s are off** (`controller.metrics.serviceMonitor.enabled`
  in `argo-workflows/argo-events-values.yaml`; `controller.serviceMonitor.enabled` in
  `argo-workflows-values.yaml`). Turning one on **requires Prometheus** — the Prometheus
  Operator CRDs (`monitoring.coreos.com`, e.g. `kube-prometheus-stack`) must be installed
  first, or the Argo CD sync fails. The Terraform AMP managed scraper does not install them
  and ignores `ServiceMonitor`s (use `prometheus.io/*` pod annotations instead). See
  [terraform/TODO.md](../../terraform/TODO.md).
