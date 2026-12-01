#!/usr/bin/env bash
# =========================================================
# Executado DENTRO da EC2 de build (via SSM) — não rode localmente.
# Uso: remote_build.sh <inference|processor|all>
# Requer: AWS_DEFAULT_REGION, SETUP_BUCKET, ECR_REPO
# =========================================================
set -euo pipefail
TARGET="${1:-all}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"     # contém iac-infra/ e exercises-dataset/
REGION="$AWS_DEFAULT_REGION"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

if [ "$TARGET" = "inference" ] || [ "$TARGET" = "all" ]; then
  echo "==> Build da Layer + handler da inference"
  cd "$ROOT/iac-infra/lambda"
  rm -rf zip && mkdir zip
  bash build_inference_zip.sh
  aws s3 cp zip/inference-layer.zip "s3://$SETUP_BUCKET/inference-layer.zip" --only-show-errors
  aws s3 cp zip/inference.zip       "s3://$SETUP_BUCKET/inference.zip"       --only-show-errors
  echo "✔ inference-layer.zip e inference.zip enviados"
fi

if [ "$TARGET" = "processor" ] || [ "$TARGET" = "all" ]; then
  echo "==> Build e push da imagem Docker do video-processor"
  REGISTRY="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"
  aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1 \
    || aws ecr create-repository --repository-name "$ECR_REPO" >/dev/null
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
  cd "$ROOT"
  docker build -q -f iac-infra/Dockerfile -t "$ECR_REPO" .
  docker tag "$ECR_REPO:latest" "$REGISTRY/$ECR_REPO:latest"
  docker push -q "$REGISTRY/$ECR_REPO:latest"
  echo "✔ Push concluído: $REGISTRY/$ECR_REPO:latest"
fi
