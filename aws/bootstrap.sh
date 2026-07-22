#!/usr/bin/env bash
#
# Stands up the AWS side of this project: an ECR repository for the image, the
# two IAM roles App Runner needs, the API key in Secrets Manager, and the
# App Runner service itself.
#
# Idempotent — every step checks for the resource before creating it, so this is
# safe to re-run after a partial failure.
#
# Account ID is resolved at runtime rather than committed, so nothing here
# hardcodes an identifier for a public repo.
#
# Usage:  ./aws/bootstrap.sh
# Assumes: aws CLI configured, docker running, .env holds ANTHROPIC_API_KEY.

set -euo pipefail

AWS_REGION="${AWS_REGION:-us-east-1}"
REPO_NAME="langgraph-customer-triage"
SECRET_NAME="triage/anthropic-api-key"
ACCESS_ROLE="AppRunnerECRAccessRole"
INSTANCE_ROLE="AppRunnerTriageInstanceRole"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
echo "==> Account ${AWS_ACCOUNT_ID}, region ${AWS_REGION}"


# ---- ECR --------------------------------------------------------------------
if aws ecr describe-repositories --repository-names "$REPO_NAME" \
     --region "$AWS_REGION" >/dev/null 2>&1; then
  echo "==> ECR repository already exists"
else
  echo "==> Creating ECR repository"
  aws ecr create-repository \
    --repository-name "$REPO_NAME" \
    --region "$AWS_REGION" \
    --image-scanning-configuration scanOnPush=true >/dev/null
fi


# ---- IAM roles --------------------------------------------------------------
# Two distinct roles, and the split matters: the access role is assumed by the
# App Runner *build* service to pull the image out of a private ECR, while the
# instance role is assumed by the *running container* and is what lets it read
# the API key. Neither can do the other's job.

if aws iam get-role --role-name "$ACCESS_ROLE" >/dev/null 2>&1; then
  echo "==> Access role already exists"
else
  echo "==> Creating access role (ECR pull)"
  aws iam create-role \
    --role-name "$ACCESS_ROLE" \
    --assume-role-policy-document "file://${HERE}/iam/apprunner-ecr-trust.json" \
    --description "Lets App Runner pull images from private ECR" >/dev/null
  aws iam attach-role-policy \
    --role-name "$ACCESS_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSAppRunnerServicePolicyForECRAccess
fi

if aws iam get-role --role-name "$INSTANCE_ROLE" >/dev/null 2>&1; then
  echo "==> Instance role already exists"
else
  echo "==> Creating instance role (runtime)"
  aws iam create-role \
    --role-name "$INSTANCE_ROLE" \
    --assume-role-policy-document "file://${HERE}/iam/apprunner-instance-trust.json" \
    --description "Runtime role for the triage service; reads its API key from Secrets Manager" >/dev/null
fi


# ---- Secret -----------------------------------------------------------------
# The key is read straight out of .env into a shell variable and handed to the
# AWS API. It is never echoed, and never baked into the image — anyone who
# pulled the image could read a layer, but nobody can read this.
if aws secretsmanager describe-secret --secret-id "$SECRET_NAME" \
     --region "$AWS_REGION" >/dev/null 2>&1; then
  echo "==> Secret already exists"
else
  echo "==> Creating secret from .env"
  KEY="$(grep '^ANTHROPIC_API_KEY=' "${ROOT}/.env" | cut -d= -f2- | tr -d '"'\''' | tr -d '[:space:]')"
  if [ -z "$KEY" ]; then
    echo "ERROR: ANTHROPIC_API_KEY not found in ${ROOT}/.env" >&2
    exit 1
  fi
  aws secretsmanager create-secret \
    --name "$SECRET_NAME" \
    --description "Anthropic API key for the LangGraph triage demo" \
    --secret-string "$KEY" \
    --region "$AWS_REGION" >/dev/null
  unset KEY
fi

# Resolved rather than hardcoded: Secrets Manager appends a random six-character
# suffix to every secret ARN, so it cannot be known ahead of time.
SECRET_ARN="$(aws secretsmanager describe-secret --secret-id "$SECRET_NAME" \
  --region "$AWS_REGION" --query ARN --output text)"

# Scoped to this one secret rather than a wildcard, so a compromise of the
# running container does not become read access to every secret in the account.
echo "==> Scoping instance role to the secret"
sed "s|\${SECRET_ARN}|${SECRET_ARN}|g" "${HERE}/iam/secret-read-policy.json" \
  > /tmp/secret-read-policy.rendered.json
aws iam put-role-policy \
  --role-name "$INSTANCE_ROLE" \
  --policy-name ReadTriageAnthropicKey \
  --policy-document file:///tmp/secret-read-policy.rendered.json
rm -f /tmp/secret-read-policy.rendered.json


# ---- Image ------------------------------------------------------------------
# --platform is not optional: App Runner is amd64, and an image built on an
# Apple-silicon Mac defaults to arm64 and fails at runtime with an exec format
# error that gives no hint about architecture.
echo "==> Building and pushing image"
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

SHA="$(git -C "$ROOT" rev-parse --short HEAD)"
docker build --platform linux/amd64 \
  -t "${REGISTRY}/${REPO_NAME}:${SHA}" \
  -t "${REGISTRY}/${REPO_NAME}:latest" "$ROOT"
docker push "${REGISTRY}/${REPO_NAME}:${SHA}"
docker push "${REGISTRY}/${REPO_NAME}:latest"


# ---- App Runner service -----------------------------------------------------
if aws apprunner list-services --region "$AWS_REGION" \
     --query "ServiceSummaryList[?ServiceName=='${REPO_NAME}'].ServiceArn" \
     --output text 2>/dev/null | grep -q .; then
  echo "==> Service already exists; triggering a new deployment instead"
  ARN="$(aws apprunner list-services --region "$AWS_REGION" \
    --query "ServiceSummaryList[?ServiceName=='${REPO_NAME}'].ServiceArn" --output text)"
  aws apprunner start-deployment --service-arn "$ARN" --region "$AWS_REGION" >/dev/null
else
  echo "==> Creating App Runner service"
  sed -e "s|\${AWS_ACCOUNT_ID}|${AWS_ACCOUNT_ID}|g" \
      -e "s|\${AWS_REGION}|${AWS_REGION}|g" \
      -e "s|\${SECRET_ARN}|${SECRET_ARN}|g" \
      "${HERE}/apprunner-service.json" > /tmp/apprunner-service.rendered.json
  aws apprunner create-service \
    --cli-input-json file:///tmp/apprunner-service.rendered.json \
    --region "$AWS_REGION" >/dev/null
  rm -f /tmp/apprunner-service.rendered.json
fi

echo "==> Done. Service URL:"
aws apprunner list-services --region "$AWS_REGION" \
  --query "ServiceSummaryList[?ServiceName=='${REPO_NAME}'].ServiceUrl" --output text
