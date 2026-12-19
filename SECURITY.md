# Security policy

## Reporting a vulnerability

Please **do not open a public issue** for a security problem. Report it privately through GitHub's
[private vulnerability reporting](https://github.com/archistrate/archistrate-platform/security/advisories/new)
(**Security → Report a vulnerability**). Include what is affected (file, chart, image or environment), how to
reproduce it, and the impact you expect.

You'll get an acknowledgement within 7 days. A fix or mitigation plan follows once the issue is confirmed. Credit is
given in the advisory unless you ask otherwise.

## Supported versions

There are no releases yet. Only the `main` branch is supported, and fixes land there.

## Scope

In scope:
* Manifests, Helm values, chart patches, ApplicationSets and the bootstrap chart under `infrastructure/`.
* Scripts under `scripts/` and `kind/`, and the GitHub Actions workflows.
* Platform-built images (`infrastructure/images/*/Dockerfile`) and the image/chart mirroring pipeline.
* Authentication and authorization designs ([infrastructure/AUTH.md](infrastructure/AUTH.md),
  [infrastructure/IDENTITIES.md](infrastructure/IDENTITIES.md)), e.g. a way around the actor-JWT or gateway checks.

Out of scope:
* Vulnerabilities in upstream products (Argo CD, Keycloak, kagent, …). Report those upstream. If our *configuration*
  makes an upstream issue exploitable, that is in scope.
* The **kind** environment's deliberately weak local settings: the per-machine local CA fallback for the
  gateway certificate, seeded test users and local dev secrets. They are documented, kind-only, and never
  used in `dev` or `prod` (see [AUTH.md §6](infrastructure/AUTH.md#6-kind-vs-devprod) and §8). A path by which one of
  them could reach `dev`/`prod` **is** in scope.
* Known gaps already listed in [AUTH.md §7](infrastructure/AUTH.md#7-known-gaps--hardening-backlog).

## Secrets

No credential belongs in this repository. Real secrets reach clusters through External Secrets (AWS Secrets Manager
in `dev`/`prod`) or local, gitignored vault files on kind. If you find a committed secret, report it as above.
