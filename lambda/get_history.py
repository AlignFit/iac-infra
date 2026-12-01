import json
import os

import boto3

# =========================================================
# get-history — histórico de análises (usado pelo Grafana)
#
# Junta, na leitura, os arquivos results/{file_id}.json gravados
# pela Lambda de inferência. Substitui o antigo results/historico.json,
# que era reescrito a cada análise e perdia registros quando duas
# análises terminavam ao mesmo tempo.
# =========================================================

s3 = boto3.client("s3")

RESULTS_BUCKET = os.environ.get("RESULTS_BUCKET")
PREFIX = "results/"

CORS_HEADERS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET,OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
}


def listar_resultados():
    paginador = s3.get_paginator("list_objects_v2")
    for pagina in paginador.paginate(Bucket=RESULTS_BUCKET, Prefix=PREFIX):
        for obj in pagina.get("Contents", []):
            chave = obj["Key"]
            # ignora subpastas e o antigo arquivo único de histórico
            if chave.count("/") != 1 or not chave.endswith(".json") or chave.endswith("historico.json"):
                continue
            yield chave


def lambda_handler(event, context):

    if event.get("httpMethod") == "OPTIONS":
        return {"statusCode": 200, "headers": CORS_HEADERS, "body": ""}

    if not RESULTS_BUCKET:
        return {
            "statusCode": 500,
            "headers": CORS_HEADERS,
            "body": json.dumps({"error": "RESULTS_BUCKET não configurado"}),
        }

    historico = []
    for chave in listar_resultados():
        try:
            corpo = s3.get_object(Bucket=RESULTS_BUCKET, Key=chave)["Body"].read()
            historico.append(json.loads(corpo.decode("utf-8")))
        except Exception as e:
            print(f"AVISO | Resultado ignorado | {chave} | {e}")

    # análises concluídas, da mais antiga para a mais recente
    historico.sort(key=lambda r: r.get("timestamp") or "")

    return {
        "statusCode": 200,
        "headers": {**CORS_HEADERS, "Content-Type": "application/json"},
        "body": json.dumps(historico, ensure_ascii=False),
    }
