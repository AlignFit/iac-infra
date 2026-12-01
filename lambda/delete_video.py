import json
import os
import re

import boto3

# =========================================================
# delete-video — o usuário revoga a autorização de uso do vídeo
#
# Chamada pelo botão "Apagar meu vídeo" na tela de resultado.
# Remove o vídeo guardado (bucket Raw) e os keypoints extraídos
# dele (bucket Client). O resultado da análise é mantido.
# =========================================================

s3 = boto3.client("s3")

RAW_BUCKET    = os.environ.get("RAW_BUCKET")
CLIENT_BUCKET = os.environ.get("CLIENT_BUCKET")

UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

CORS_HEADERS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "DELETE,OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
}


def resposta(status, corpo):
    return {"statusCode": status, "headers": CORS_HEADERS, "body": json.dumps(corpo, ensure_ascii=False)}


def lambda_handler(event, context):

    if event.get("httpMethod") == "OPTIONS":
        return {"statusCode": 200, "headers": CORS_HEADERS, "body": ""}

    if not RAW_BUCKET or not CLIENT_BUCKET:
        return resposta(500, {"error": "Buckets não configurados"})

    file_id = (event.get("pathParameters") or {}).get("file_id", "")
    if not UUID.match(file_id):
        return resposta(400, {"error": "Código da análise inválido"})

    chaves = [
        (RAW_BUCKET, f"videos/com-consentimento/{file_id}.mp4"),
        (CLIENT_BUCKET, f"datasets/com-consentimento/{file_id}.mp4.csv"),
    ]
    for bucket, chave in chaves:
        # delete_object não falha se o objeto já não existir
        s3.delete_object(Bucket=bucket, Key=chave)
        print(f"INFO | Apagado a pedido do usuário | s3://{bucket}/{chave}")

    return resposta(200, {"file_id": file_id, "apagado": True})
