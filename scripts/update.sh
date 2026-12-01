#!/usr/bin/env bash
# =========================================================
# Atualizações com o ambiente JÁ EM PRODUÇÃO.
#
# Uso: ./scripts/update.sh <alvo> [<alvo> ...]
#
#   lambdas    → reempacota e atualiza upload-video e get-result
#   inference  → rebuild da Layer + inference.py na EC2, publica nova Layer
#                e atualiza a Lambda inference
#   processor  → rebuild da imagem Docker (YOLO) na EC2, push no ECR
#                e atualiza a Lambda video-processor
#   build      → inference + processor usando UMA única EC2 (mais rápido)
#   handler    → só o inference.py (sem rebuild da Layer, sem EC2)
#   models     → reenvia exercises-dataset/modelos/ para o bucket Model
#   infra      → reaplica os templates CFN (setup, storage, processing, api)
#   frontend   → recria a EC2 do frontend (git clone + build do repo atual)
#   all        → build + lambdas + models + infra + frontend
#
# Ex.: ./scripts/update.sh lambdas frontend
# =========================================================
source "$(dirname "$0")/common.sh"

[ $# -eq 0 ] && { sed -n 2,20p "$0"; exit 1; }
check_prereqs

do_lambdas()   { package_simple_lambdas; update_simple_lambdas; }

do_inference() {
  run_remote_build inference; cfn_delete "$BUILD_STACK"
  publish_inference_layer; update_inference_lambda
}

do_processor() {
  run_remote_build processor; cfn_delete "$BUILD_STACK"
  update_processor_lambda
}

do_build() {
  run_remote_build all; cfn_delete "$BUILD_STACK"
  publish_inference_layer; update_inference_lambda; update_processor_lambda
}

do_handler() {
  step "Enviando apenas o handler (inference.py + alignfit)"
  python "$(winpath "$IAC_DIR/lambda/empacotar_inference.py")" \
    "$(winpath "$DATASET_DIR/alignfit")" "$(winpath "$IAC_DIR/lambda/zip/inference.zip")"
  aws s3 cp "$(winpath "$IAC_DIR/lambda/zip/inference.zip")" "s3://$SETUP_BUCKET/inference.zip" --only-show-errors
  latest_layer_arn; update_inference_lambda
}

do_infra() {
  cfn_deploy setup.yml   "$SETUP_STACK"
  cfn_deploy storage.yml "$STORAGE_STACK"
  latest_layer_arn
  deploy_processing
  deploy_api
}

do_frontend() {
  # A EC2 do frontend não tem chave SSH nem SSM, então a forma automatizável é
  # a "Opção B" do README: mudar DeployVersion para recriar a instância.
  warn "O frontend é clonado do GitHub ($FRONTEND_REPO_URL) — faça git push das mudanças antes!"
  deploy_frontend "$(date +%Y%m%d%H%M%S)"
  warn "O IP público mudou — use a URL acima."
}

for target in "$@"; do
  case "$target" in
    lambdas)   do_lambdas ;;
    inference) do_inference ;;
    processor) do_processor ;;
    build)     do_build ;;
    handler)   do_handler ;;
    models)    upload_models ;;
    infra)     do_infra ;;
    frontend)  do_frontend ;;
    all)       do_build; do_lambdas; upload_models; do_infra; do_frontend ;;
    *) die "Alvo desconhecido: $target (veja ./scripts/update.sh sem argumentos)" ;;
  esac
done

ok "Atualização concluída: $*"
