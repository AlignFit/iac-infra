"""
Lambda de Inferência — AlignFit

Fluxo:
  1. Recebe evento SQS disparado pelo EventBridge (objeto criado no bucket Trusted)
  2. Faz download do CSV de keypoints
  3. Calcula os mesmos atributos do treino (pessoa principal + medidas
     biomecânicas + coordenadas), com o código do pacote alignfit, que vai
     empacotado junto com este handler
  4. Carrega o modelo de classificação de exercício
  5. Identifica o exercício
  6. Carrega o modelo de execução específico do exercício
  7. Classifica a execução como correta ou errada
  8. Salva o resultado em JSON no bucket Results
"""

# =========================================================
# IMPORTS
# =========================================================

import os
import json
import tempfile
from datetime import datetime, timezone

import boto3
import joblib
import pandas as pd

# Mesmo código de atributos e de modelos usado no treino (exercises-dataset)
from alignfit.atributos import atributos_completos
import alignfit.modelos  # noqa: F401  (classes necessárias para abrir os .pkl)

# =========================================================
# AWS — via variáveis de ambiente (definidas no CFN)
# =========================================================

s3 = boto3.client("s3")

TRUSTED_BUCKET = os.environ.get("TRUSTED_BUCKET")
MODELS_BUCKET  = os.environ.get("MODELS_BUCKET")
RESULTS_BUCKET = os.environ.get("RESULTS_BUCKET")

# =========================================================
# MAPEAMENTO: nome do exercício → arquivo do modelo
# =========================================================

EXERCISE_MODEL_KEYS = {
    "agachamento":      "execucao-agachamento.pkl",
    "biceps":           "execucao-biceps.pkl",
    "elevacao_lateral": "execucao-elevacao-lateral.pkl",
    "desenvolvimento":  "execucao-desenvolvimento.pkl",
}

# =========================================================
# UTILITÁRIOS
# =========================================================

def download_model(key: str):
    """Faz download de um modelo do bucket Models com cache em /tmp."""
    cache_path = f"/tmp/{key}"

    if os.path.exists(cache_path):
        print(f"INFO | Modelo em cache | /tmp/{key}")
        return joblib.load(cache_path)

    s3.download_file(MODELS_BUCKET, key, cache_path)
    print(f"INFO | Modelo baixado | s3://{MODELS_BUCKET}/{key}")
    return joblib.load(cache_path)


def extract_features(df: pd.DataFrame) -> pd.DataFrame:
    """Atributos do vídeo: pessoa principal + medidas biomecânicas +
    coordenadas (409 colunas), exatamente como no treino."""
    return atributos_completos(df)


def descartar_keypoints(bucket: str, key: str):
    """Sem consentimento do usuário, o CSV de keypoints é apagado após a análise."""
    if "/com-consentimento/" in key:
        return
    s3.delete_object(Bucket=bucket, Key=key)
    print(f"INFO | Keypoints apagados (sem consentimento) | s3://{bucket}/{key}")


def save_result(file_id: str, result: dict):
    """Salva o resultado individual em results/{file_id}.json."""

    # ─── Resultado individual (usado pelo polling do frontend) ───
    result_key = f"results/{file_id}.json"

    s3.put_object(
        Bucket=RESULTS_BUCKET,
        Key=result_key,
        Body=json.dumps(result, ensure_ascii=False),
        ContentType="application/json",
    )

    print(f"INFO | Resultado salvo | s3://{RESULTS_BUCKET}/{result_key}")

    # O histórico não é mais um arquivo único (que perdia registros quando
    # duas Lambdas gravavam ao mesmo tempo): a Lambda get-history junta os
    # results/{file_id}.json na leitura.

# =========================================================
# HANDLER
# =========================================================

def lambda_handler(event, context):

    print("INFO | Evento de inferência recebido")

    for record in event["Records"]:

        body   = json.loads(record["body"])
        detail = body["detail"]

        bucket_name = detail["bucket"]["name"]
        object_key  = detail["object"]["key"]

        # O file_id é o UUID gerado no upload (nome do CSV sem extensão)
        csv_filename = os.path.basename(object_key)
        file_id      = csv_filename.replace(".mp4.csv", "").replace(".csv", "")

        print(f"INFO | Processando CSV | s3://{bucket_name}/{object_key}")
        print(f"INFO | File ID         | {file_id}")

        # -----------------------------------------------------
        # DOWNLOAD DO CSV
        # -----------------------------------------------------

        with tempfile.NamedTemporaryFile(suffix=".csv", delete=False) as tmp:
            s3.download_file(bucket_name, object_key, tmp.name)
            df = pd.read_csv(tmp.name)

        if df.empty:
            print(f"ERRO | CSV vazio para file_id={file_id}")
            save_result(file_id, {
                "file_id":  file_id,
                "status":   "error",
                "mensagem": "Nenhum keypoint detectado no vídeo.",
            })
            descartar_keypoints(bucket_name, object_key)
            continue

        # -----------------------------------------------------
        # EXTRAÇÃO DE FEATURES
        # -----------------------------------------------------

        X = extract_features(df)

        print(f"INFO | Features extraídas | shape={X.shape}")

        # -----------------------------------------------------
        # CLASSIFICAÇÃO DO EXERCÍCIO
        # -----------------------------------------------------

        exercise_model = download_model("classificador-exercicio.pkl")
        exercise_name  = str(exercise_model.predict(X)[0])

        print(f"INFO | Exercício identificado | {exercise_name}")

        # -----------------------------------------------------
        # CLASSIFICAÇÃO DA EXECUÇÃO
        # -----------------------------------------------------

        if exercise_name not in EXERCISE_MODEL_KEYS:
            print(f"AVISO | Exercício '{exercise_name}' sem modelo de execução treinado")
            save_result(file_id, {
                "file_id":    file_id,
                "status":     "partial",
                "exercicio":  exercise_name,
                "execucao":   None,
                "mensagem":   f"Exercício identificado, mas modelo de execução para '{exercise_name}' ainda não está disponível.",
            })
            descartar_keypoints(bucket_name, object_key)
            continue

        exec_model_key = EXERCISE_MODEL_KEYS[exercise_name]
        exec_model     = download_model(exec_model_key)

        execution_code = exec_model.predict(X)[0]
        execution      = "correta" if int(execution_code) == 0 else "errada"

        print(f"INFO | Execução classificada | {execution}")

        # -----------------------------------------------------
        # SALVAR RESULTADO
        # -----------------------------------------------------

        # Labels amigáveis para a mensagem ao usuário
        exercise_friendly = {
            "agachamento":      "Agachamento",
            "biceps":           "Rosca Direta",
            "elevacao_lateral": "Elevação Lateral",
            "desenvolvimento":  "Desenvolvimento de Ombro",
        }

        friendly_name = exercise_friendly.get(exercise_name, exercise_name)

        now = datetime.now(timezone.utc)

        result = {
            "file_id":   file_id,
            "status":    "success",
            "exercicio": exercise_name,
            "execucao":  execution,
            "mensagem":  (
                f"Exercício identificado: {friendly_name}. "
                f"Execução {'correta!' if execution == 'correta' else 'com erros. Revise a técnica do exercício.'}"
            ),
            "timestamp": now.isoformat(),
            "data":      now.strftime("%Y-%m-%d"),
            "hora":      now.strftime("%H:%M:%S"),
        }

        save_result(file_id, result)
        descartar_keypoints(bucket_name, object_key)

    print("INFO | Inferência finalizada")
