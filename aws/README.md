# AWS deployment

The container built by the root `Dockerfile` runs on [AWS App Runner](https://aws.amazon.com/apprunner/),
pulling its image from a private ECR repository. `bootstrap.sh` stands the whole
thing up and is safe to re-run.

```bash
./aws/bootstrap.sh
```

## What gets created

| Resource | Name | Purpose |
| --- | --- | --- |
| ECR repository | `langgraph-customer-triage` | Holds the image. Scan-on-push is enabled. |
| IAM role | `AppRunnerECRAccessRole` | Assumed by the App Runner **build** service to pull from private ECR. |
| IAM role | `AppRunnerTriageInstanceRole` | Assumed by the **running container**; scoped to read one secret. |
| Secrets Manager secret | `triage/anthropic-api-key` | The Anthropic API key. |
| App Runner service | `langgraph-customer-triage` | Runs the container, terminates TLS, serves a public URL. |

## Notes

**No account identifiers are committed.** `bootstrap.sh` resolves the account ID
from `sts get-caller-identity` and renders the `${AWS_ACCOUNT_ID}` /
`${SECRET_ARN}` placeholders at apply time. This repo is public.

**The API key is never in the image.** It lives in Secrets Manager and is
injected as `RuntimeEnvironmentSecrets`, which App Runner resolves at container
start. Baking it into a layer would leak it to anyone who pulled the image;
setting it as a plain environment variable would leave it readable in the
service configuration.

**Two roles, not one.** The access role and the instance role have different
trust principals (`build.apprunner.amazonaws.com` vs
`tasks.apprunner.amazonaws.com`) and neither can do the other's job. The
instance role is scoped to a single secret ARN rather than a wildcard, so
compromising the container does not expose every secret in the account.

**Images are built `linux/amd64`.** App Runner is amd64; an image built on an
Apple-silicon Mac defaults to arm64 and dies at startup with an `exec format
error` that says nothing about architecture. The CI workflow sidesteps this by
building on GitHub's amd64 runners.

## Continuous deployment

`.github/workflows/deploy.yml` rebuilds and redeploys on every push to `master`.
It authenticates with **OIDC** rather than stored access keys: GitHub presents a
signed token proving the workflow's identity, AWS exchanges it for credentials
that expire in an hour, and no long-lived secret is ever stored in the
repository. It needs two repository secrets:

- `AWS_DEPLOY_ROLE_ARN` — a role trusting GitHub's OIDC provider
- `APPRUNNER_SERVICE_ARN` — output at the end of `bootstrap.sh`

Because the service is created with `AutoDeploymentsEnabled: false`, rollouts
happen only when the workflow explicitly calls `start-deployment`.
