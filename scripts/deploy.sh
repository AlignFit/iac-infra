#!/usr/bin/env bash
# =========================================================
# Deploy COMPLETO do AlignFit (do zero), na ordem do README:
#   setup → storage → modelos/CSV → ZIPs simples → build EC2
#   (Layer + Docker/ECR) → processing → api → frontend [→ training]
#
# Uso:
#   ./scripts/deploy.sh                  # deploy completo
#   ./scripts/deploy.sh --with-training  # + EC2 Jupyter/Grafana
#   ./scripts/deploy.sh --skip-build     # reaproveita Layer/imagem já existentes
#
# Variáveis opcionais: AWS_REGION, FRONTEND_REPO_URL, TRAINING_REPO_URL,
#   JUPYTER_PASSWORD, DATASET_DIR, KEEP_BUILD=1 (não apaga a EC2 de build)
# =========================================================
source "$(dirname "$0")/common.sh"

WITH_TRAINING=0; SKIP_BUILD=0
for a in "$@"; do
  case "$a" in
    --with-training) WITH_TRAINING=1 ;;
    --skip-build)    SKIP_BUILD=1 ;;
    -h|--help) sed -n 2,15p "$0"; exit 0 ;;
    *) die "Opção desconhecida: $a" ;;
  esac
done

START=$(date +%s)
check_prereqs

# 1-2. Buckets
cfn_deploy setup.yml   "$SETUP_STACK"
cfn_deploy storage.yml "$STORAGE_STACK"

# Dados iniciais
upload_models

# 3. Lambdas simples
package_simple_lambdas

# 4. Build na EC2 (Layer da inference + imagem Docker do YOLO)
if [ "$SKIP_BUILD" = "1" ]; then
  warn "Pulando build — usando a última Layer e a imagem :latest do ECR"
  latest_layer_arn
else
  run_remote_build all
  publish_inference_layer
  cfn_delete "$BUILD_STACK"     # libera a EC2 o quanto antes
fi

# 5. Processing (se a stack já existia, força o código novo nas Lambdas)
PROCESSING_EXISTED=0; stack_exists "$PROCESSING_STACK" && PROCESSING_EXISTED=1
deploy_processing
if [ "$PROCESSING_EXISTED" = "1" ]; then
  update_inference_lambda
  update_processor_lambda
fi

# 6. API
API_EXISTED=0; stack_exists "$API_STACK" && API_EXISTED=1
deploy_api
[ "$API_EXISTED" = "1" ] && update_simple_lambdas

# 7. Frontend
deploy_frontend

# 8. Training (opcional)
[ "$WITH_TRAINING" = "1" ] && deploy_training

api_urls
echo
ok "Deploy completo em $(( ($(date +%s) - START) / 60 )) min"
echo "  Upload API : $UPLOAD_API_URL"
echo "  Result API : $RESULT_API_URL"
echo "  Frontend   : $(stack_output "$FRONTEND_STACK" FrontendUrl)"
warn "Dica: envie um vídeo curto para 'aquecer' a Lambda YOLO antes da demonstração."
