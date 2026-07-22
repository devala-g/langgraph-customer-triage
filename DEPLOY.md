# Deploying to AWS

The Streamlit demo runs free on Streamlit Community Cloud. This document covers
the *other* deployment: the same container running on AWS, built and shipped by
CI. It exists because "it works on my laptop" and "it runs in someone else's
cloud account" are different skills, and the second one is the one enterprises
buy.

## Architecture

```
  git push (master)
        │
        ▼
  GitHub Actions ──── OIDC ────▶ AWS IAM role  (no long-lived keys stored)
        │
        │ docker build --platform linux/amd64
        ▼
  Amazon ECR  (private image registry)
        │
        │ aws apprunner start-deployment
        ▼
  AWS App Runner ──▶ HTTPS URL, managed TLS, autoscaling
        │
        └── ANTHROPIC_API_KEY injected from AWS Secrets Manager
```

**Why App Runner over ECS Fargate + ALB:** App Runner is Fargate underneath, but
it terminates TLS and hands back a working HTTPS URL without an Application Load
Balancer. An idle ALB costs ~$16–20/month on its own; App Runner can be paused
to near-zero. For a portfolio service that is mostly idle, that difference is the
whole hosting bill. Fargate + ALB is the right answer once traffic is real or you
need VPC-level control — see "Next steps."

**Why the image is built in CI, not locally:** this laptop is arm64 (Apple
Silicon); App Runner runs x86_64. Cross-building under emulation is slow enough
to be annoying. GitHub's runners are natively amd64, so CI builds the production
image and local Docker stays fast for iteration. Local and production
architectures are allowed to differ as long as one place owns the prod build.

---

## Prerequisites — these are yours to do

1. **An AWS account.** Create one at <https://aws.amazon.com>. This requires
   entering a payment card, so it has to be done by you, not by tooling.
2. **A billing alarm, before anything else.** Billing → Budgets → create a zero-
   spend or $10 budget with an email alert. Do this first; it is the difference
   between a $6 mistake and a $600 one.
3. **An IAM user for the CLI** (don't use the root account):
   IAM → Users → Create user → attach `AdministratorAccess` for now → Security
   credentials → Create access key → "Command Line Interface".
   Then locally:
   ```bash
   aws configure   # paste the key id + secret, region us-east-1, output json
   aws sts get-caller-identity   # should print your account id
   ```
   Tighten that policy down later; admin is fine while you're the only user.

---

## Step 1 — build and run it locally

```bash
colima start                      # starts the Docker daemon (once per reboot)
docker build -t triage-agent .
docker run --rm -p 8501:8501 --env-file .env triage-agent
```

Open <http://localhost:8501>. If the agent answers a ticket, the container is
correct and every later problem is an AWS problem, not an app problem. Keeping
those two failure domains separate is most of what makes a deploy debuggable.

## Step 2 — create the ECR repository

```bash
aws ecr create-repository \
  --repository-name langgraph-customer-triage \
  --image-scanning-configuration scanOnPush=true
```

## Step 3 — store the API key in Secrets Manager

Never bake a key into an image or paste it into a console env var.

```bash
aws secretsmanager create-secret \
  --name langgraph-triage/anthropic-api-key \
  --secret-string 'sk-ant-...'
```

Note the returned ARN — App Runner references the secret by ARN.

## Step 4 — first image push

The first push is manual so App Runner has something to point at. Every push
after this one is CI's job.

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="${ACCOUNT}.dkr.ecr.us-east-1.amazonaws.com"

aws ecr get-login-password --region us-east-1 \
  | docker login --username AWS --password-stdin "$REGISTRY"

docker build --platform linux/amd64 -t "$REGISTRY/langgraph-customer-triage:latest" .
docker push "$REGISTRY/langgraph-customer-triage:latest"
```

That local `--platform linux/amd64` build runs under emulation and is slow — it
is a one-time cost to bootstrap the service.

## Step 5 — create the App Runner service

Console → App Runner → Create service → Container registry → Amazon ECR → pick
the image. Settings that matter:

- **Port:** `8501`
- **CPU / memory:** 0.25 vCPU / 0.5 GB is enough
- **Environment secret:** `ANTHROPIC_API_KEY` → the Secrets Manager ARN
- **Health check:** HTTP, path `/_stcore/health`
- **Auto-deploy:** off (CI triggers deploys explicitly)

App Runner needs permission to read ECR and the secret; the console offers to
create both service roles — accept.

## Step 6 — wire up CI/CD

`.github/workflows/deploy.yml` authenticates with OIDC, so no AWS keys live in
GitHub. One-time AWS setup:

1. **Register GitHub as an identity provider:** IAM → Identity providers → Add →
   OpenID Connect. Provider URL `https://token.actions.githubusercontent.com`,
   audience `sts.amazonaws.com`.
2. **Create a deploy role** with this trust policy (substitute your account id):
   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": { "Federated": "arn:aws:iam::ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com" },
       "Action": "sts:AssumeRoleWithWebIdentity",
       "Condition": {
         "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
         "StringLike": { "token.actions.githubusercontent.com:sub": "repo:devala-g/langgraph-customer-triage:*" }
       }
     }]
   }
   ```
   The `sub` condition is the important line — without it *any* GitHub repo could
   assume this role. Attach `AmazonEC2ContainerRegistryPowerUser` and an inline
   policy allowing `apprunner:StartDeployment`.
3. **Add two GitHub repo secrets** (Settings → Secrets and variables → Actions):
   - `AWS_DEPLOY_ROLE_ARN` — the role ARN from step 2
   - `APPRUNNER_SERVICE_ARN` — from `aws apprunner list-services`

Push to `master` and the workflow builds, pushes, and rolls out.

---

## Cost

App Runner bills for provisioned memory continuously and vCPU only while
serving. At 0.25 vCPU / 0.5 GB an always-on service is roughly **$5–10/month**
idle. ECR storage for one image is cents.

```bash
aws apprunner pause-service  --service-arn <arn>   # stop compute billing
aws apprunner resume-service --service-arn <arn>
```

Pause it when you aren't demoing. To tear everything down:

```bash
aws apprunner delete-service --service-arn <arn>
aws ecr delete-repository --repository-name langgraph-customer-triage --force
aws secretsmanager delete-secret --secret-id langgraph-triage/anthropic-api-key \
  --force-delete-without-recovery
```

## Next steps

- Move to **ECS Fargate + ALB** when you want VPC control, private networking,
  or multiple services behind one load balancer.
- Define the infrastructure as code (**Terraform** or **CDK**) instead of console
  clicks, so the environment is reproducible and reviewable.
- Add a **smoke test** to the workflow that hits `/_stcore/health` after rollout
  and fails the run if the new revision doesn't answer.
