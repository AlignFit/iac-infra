#!/usr/bin/env bash
# =========================================================
# Funções compartilhadas por deploy.sh e update.sh
# Funciona em Linux, macOS e Git Bash (Windows).
# =========================================================
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IAC_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"
WORKSPACE_DIR="$(cd "$IAC_DIR/.." && pwd)"          # pasta que contém iac-infra/ e exercises-dataset/
DATASET_DIR="${DATASET_DIR:-$WORKSPACE_DIR/exercises-dataset}"

export AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

# ── Nomes das stacks / recursos ──────────────────────────
SETUP_STACK="SetupAlignFitStack"
STORAGE_STACK="StorageAlignFitStack"
BUILD_STACK="BuildAlignFitStack"
PROCESSING_STACK="ProcessingAlignFitStack"
API_STACK="ApiAlignFitStack"
FRONTEND_STACK="FrontendAlignFitStack"
TRAINING_STACK="TrainingAlignFitStack"

ECR_REPO="align-fit-processor"
LAYER_NAME="inference-deps"
FRONTEND_REPO_URL="${FRONTEND_REPO_URL:-https://github.com/AlignFit/align-fit-web.git}"
TRAINING_REPO_URL="${TRAINING_REPO_URL:-https://github.com/AlignFit/exercises-dataset.git}"
JUPYTER_PASSWORD="${JUPYTER_PASSWORD:-alignfit2026}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ── Log ──────────────────────────────────────────────────
c_blue=$'\e[34m'; c_green=$'\e[32m'; c_yellow=$'\e[33m'; c_red=$'\e[31m'; c_off=$'\e[0m'
step() { echo; echo "${c_blue}==> $*${c_off}"; }
ok()   { echo "${c_green}✔ $*${c_off}"; }
warn() { echo "${c_yellow}⚠ $*${c_off}"; }
die()  { echo "${c_red}✘ $*${c_off}" >&2; exit 1; }

# Converte caminho local para o formato que o aws.exe entende no Windows
winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else echo "$1"; fi; }

# Remove \r das saídas do aws.exe no Windows
awsq() { aws "$@" | tr -d '\r'; }

# ── Pré-requisitos ───────────────────────────────────────
check_prereqs() {
  command -v aws >/dev/null || die "AWS CLI não encontrada"
  command -v tar >/dev/null || die "tar não encontrado"
  ACCOUNT_ID="$(awsq sts get-caller-identity --query Account --output text)" \
    || die "Credenciais AWS inválidas/expiradas (AWS Academy: atualize ~/.aws/credentials)"
  SETUP_BUCKET="setup-bucket-$ACCOUNT_ID"
  RAW_BUCKET="raw-s3-$ACCOUNT_ID"
  MODEL_BUCKET="model-s3-$ACCOUNT_ID"
  RESULT_BUCKET="result-s3-$ACCOUNT_ID"
  ECR_URI="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPO"
  ok "Conta $ACCOUNT_ID | região $AWS_REGION"
}

# ── CloudFormation ───────────────────────────────────────
stack_exists() {
  aws cloudformation describe-stacks --stack-name "$1" >/dev/null 2>&1
}

stack_output() {   # stack_output <stack> <OutputKey>
  awsq cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

stack_param() {    # stack_param <stack> <ParameterKey>
  awsq cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Parameters[?ParameterKey=='$2'].ParameterValue" --output text
}

cfn_deploy() {     # cfn_deploy <template.yml> <stack> [Param=Valor ...]
  local tpl="$1" stack="$2"; shift 2
  step "Deploy da stack $stack ($tpl)"
  local args=(cloudformation deploy --template-file "$(winpath "$IAC_DIR/$tpl")"
              --stack-name "$stack" --capabilities CAPABILITY_NAMED_IAM
              --no-fail-on-empty-changeset)
  [ $# -gt 0 ] && args+=(--parameter-overrides "$@")
  aws "${args[@]}"
  ok "Stack $stack OK"
}

cfn_delete() {
  stack_exists "$1" || return 0
  step "Removendo stack $1"
  aws cloudformation delete-stack --stack-name "$1"
  aws cloudformation wait stack-delete-complete --stack-name "$1"
  ok "Stack $1 removida"
}

# ── Empacotamento ────────────────────────────────────────
make_zip() {       # make_zip <arquivo_origem> <zip_destino>
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")"; rm -f "$dst"
  if command -v zip >/dev/null 2>&1; then
    zip -j -q "$dst" "$src"
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command \
      "Compress-Archive -Path '$(winpath "$src")' -DestinationPath '$(winpath "$dst")' -Force" >/dev/null
  else
    die "Nem 'zip' nem PowerShell disponíveis para gerar $dst"
  fi
}

# ── Lambdas simples (upload_video + get_result + get_history) ─
package_simple_lambdas() {
  step "Empacotando e enviando upload_video.zip, get_result.zip, get_history.zip e delete_video.zip"
  for fn in upload_video get_result get_history delete_video; do
    make_zip "$IAC_DIR/lambda/$fn.py" "$IAC_DIR/lambda/zip/$fn.zip"
    aws s3 cp "$(winpath "$IAC_DIR/lambda/zip/$fn.zip")" "s3://$SETUP_BUCKET/$fn.zip" --only-show-errors
  done
  ok "ZIPs enviados para s3://$SETUP_BUCKET"
}

update_simple_lambdas() {
  step "Atualizando código das Lambdas upload-video e get-result"
  aws lambda update-function-code --function-name upload-video \
    --s3-bucket "$SETUP_BUCKET" --s3-key upload_video.zip >/dev/null
  aws lambda update-function-code --function-name get-result \
    --s3-bucket "$SETUP_BUCKET" --s3-key get_result.zip >/dev/null
  local fn zip
  for fn in get-history delete-video; do
    zip="${fn//-/_}.zip"
    if aws lambda get-function --function-name "$fn" >/dev/null 2>&1; then
      aws lambda update-function-code --function-name "$fn"         --s3-bucket "$SETUP_BUCKET" --s3-key "$zip" >/dev/null
      aws lambda wait function-updated --function-name "$fn"
    fi
  done
  aws lambda wait function-updated --function-name upload-video
  aws lambda wait function-updated --function-name get-result
  ok "upload-video, get-result, get-history e delete-video atualizadas"
}

# ── Dados (modelos) ──────────────────────────────────────
upload_models() {
  step "Enviando modelos para s3://$MODEL_BUCKET"
  [ -d "$DATASET_DIR/modelos" ] || die "Pasta de modelos não encontrada: $DATASET_DIR/modelos"
  aws s3 cp "$(winpath "$DATASET_DIR/modelos")" "s3://$MODEL_BUCKET/" --recursive \
    --exclude "arquivo/*" --exclude "*.md" --only-show-errors
  ok "Modelos enviados"
}

# ── EC2 de build (via SSM, sem acesso interativo) ───────
# run_remote_build <inference|processor|all>
# Sobe a EC2 de build, envia o código, roda remote_build.sh e remove a EC2.
run_remote_build() {
  local target="$1"
  [ -f "$DATASET_DIR/yolo/yolov8n-pose.pt" ] || [ "$target" = "inference" ] \
    || die "Modelo YOLO não encontrado: $DATASET_DIR/yolo/yolov8n-pose.pt"

  step "Empacotando código-fonte para a EC2 de build"
  local bundle="$TMP_DIR/build-bundle.tar.gz"
  local files=(iac-infra/Dockerfile iac-infra/lambda iac-infra/scripts/remote_build.sh "$(basename "$DATASET_DIR")/alignfit")
  [ "$target" != "inference" ] && files+=("$(basename "$DATASET_DIR")/yolo/yolov8n-pose.pt")
  tar -czf "$bundle" -C "$WORKSPACE_DIR" --exclude='iac-infra/lambda/zip' --exclude='__pycache__' "${files[@]}"
  aws s3 cp "$(winpath "$bundle")" "s3://$SETUP_BUCKET/build/build-bundle.tar.gz" --only-show-errors

  cfn_deploy build.yml "$BUILD_STACK"
  [ "${KEEP_BUILD:-0}" = "1" ] || trap 'cfn_delete "$BUILD_STACK"; rm -rf "$TMP_DIR"' EXIT
  local iid; iid="$(stack_output "$BUILD_STACK" InstanceId)"

  step "Aguardando a EC2 $iid registrar no SSM"
  for i in $(seq 1 60); do
    local st; st="$(awsq ssm describe-instance-information \
      --filters "Key=InstanceIds,Values=$iid" --query 'InstanceInformationList[0].PingStatus' --output text)"
    [ "$st" = "Online" ] && break
    [ "$i" = 60 ] && die "Instância não ficou Online no SSM (verifique LabInstanceProfile)"
    sleep 10
  done
  ok "SSM Online"

  step "Executando build remoto ($target) — pode levar 15-30 min"
  local params="$TMP_DIR/ssm-params.json"
  cat > "$params" <<EOF
{
  "executionTimeout": ["5400"],
  "commands": [
    "set -e",
    "until [ -f /home/ec2-user/ready.txt ]; do echo 'aguardando UserData...'; sleep 10; done",
    "rm -rf /opt/alignfit && mkdir -p /opt/alignfit && cd /opt/alignfit",
    "aws s3 cp s3://$SETUP_BUCKET/build/build-bundle.tar.gz . --region $AWS_REGION",
    "tar -xzf build-bundle.tar.gz",
    "export AWS_DEFAULT_REGION=$AWS_REGION SETUP_BUCKET=$SETUP_BUCKET ECR_REPO=$ECR_REPO",
    "bash iac-infra/scripts/remote_build.sh $target"
  ]
}
EOF
  local cid; cid="$(awsq ssm send-command --instance-ids "$iid" \
    --document-name AWS-RunShellScript --timeout-seconds 600 \
    --parameters "file://$(winpath "$params")" --query Command.CommandId --output text)"

  local status=""
  while true; do
    status="$(awsq ssm get-command-invocation --command-id "$cid" --instance-id "$iid" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$status" in Pending|InProgress|Delayed) printf '.'; sleep 20 ;; *) break ;; esac
  done
  echo
  awsq ssm get-command-invocation --command-id "$cid" --instance-id "$iid" \
    --query StandardOutputContent --output text | tail -n 25
  if [ "$status" != "Success" ]; then
    awsq ssm get-command-invocation --command-id "$cid" --instance-id "$iid" \
      --query StandardErrorContent --output text | tail -n 40
    die "Build remoto falhou (status: $status). Use KEEP_BUILD=1 para manter a EC2 e depurar."
  fi
  ok "Build remoto concluído"
}

# ── Layer + handler da Lambda inference ─────────────────
publish_inference_layer() {
  step "Publicando nova versão da Layer $LAYER_NAME"
  LAYER_ARN="$(awsq lambda publish-layer-version --layer-name "$LAYER_NAME" \
    --content "S3Bucket=$SETUP_BUCKET,S3Key=inference-layer.zip" \
    --compatible-runtimes python3.12 --query LayerVersionArn --output text)"
  ok "Layer: $LAYER_ARN"
}

latest_layer_arn() {
  LAYER_ARN="$(awsq lambda list-layer-versions --layer-name "$LAYER_NAME" \
    --query 'LayerVersions[0].LayerVersionArn' --output text)"
  [ -n "$LAYER_ARN" ] && [ "$LAYER_ARN" != "None" ] || die "Nenhuma versão da Layer $LAYER_NAME publicada"
}

update_inference_lambda() {
  step "Atualizando Lambda inference (código + Layer)"
  aws lambda update-function-code --function-name inference \
    --s3-bucket "$SETUP_BUCKET" --s3-key inference.zip >/dev/null
  aws lambda wait function-updated --function-name inference
  aws lambda update-function-configuration --function-name inference --layers "$LAYER_ARN" >/dev/null
  aws lambda wait function-updated --function-name inference
  ok "inference atualizada com $LAYER_ARN"
}

update_processor_lambda() {
  step "Atualizando Lambda video-processor com a imagem mais recente"
  local digest; digest="$(awsq ecr describe-images --repository-name "$ECR_REPO" \
    --image-ids imageTag=latest --query 'imageDetails[0].imageDigest' --output text)"
  aws lambda update-function-code --function-name video-processor \
    --image-uri "$ECR_URI@$digest" >/dev/null
  aws lambda wait function-updated --function-name video-processor
  ok "video-processor -> $digest"
}

# ── Processing / API / Frontend ─────────────────────────
deploy_processing() {
  cfn_deploy processing.yml "$PROCESSING_STACK" \
    "EcrImageUri=$ECR_URI:latest" \
    "SetupBucket=$SETUP_BUCKET" \
    "InferenceLayerArn=$LAYER_ARN"
}

deploy_api() {
  cfn_deploy api.yml "$API_STACK" "SetupBucket=$SETUP_BUCKET"
}

api_urls() {
  UPLOAD_API_URL="$(stack_output "$API_STACK" UploadApiUrl)"
  RESULT_API_URL="$(stack_output "$API_STACK" ResultApiUrl)"
  RESULT_API_URL="${RESULT_API_URL%/\{file_id\}}"     # remove o placeholder /{file_id}
}

deploy_frontend() {   # deploy_frontend [DeployVersion]
  api_urls
  local version="${1:-}"
  local params=("UploadApiUrl=$UPLOAD_API_URL" "ResultApiUrl=$RESULT_API_URL" "GitRepoUrl=$FRONTEND_REPO_URL")
  [ -n "$version" ] && params+=("DeployVersion=$version")
  cfn_deploy frontend.yml "$FRONTEND_STACK" "${params[@]}"
  ok "Frontend: $(stack_output "$FRONTEND_STACK" FrontendUrl) (aguarde ~3-5 min para o build no UserData)"
}

deploy_training() {
  local history_url
  history_url="$(stack_output "$API_STACK" HistoryApiUrl 2>/dev/null || true)"
  cfn_deploy training.yml "$TRAINING_STACK" \
    "GitRepoUrl=$TRAINING_REPO_URL" "JupyterPassword=$JUPYTER_PASSWORD" "HistoryApiUrl=$history_url"
  aws cloudformation describe-stacks --stack-name "$TRAINING_STACK" --query "Stacks[0].Outputs" --output table
}
