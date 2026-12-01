# =========================================================
# IMPORTS
# =========================================================

from ultralytics import YOLO

import os
import cv2
import json
import boto3
import pandas as pd

# =========================================================
# AWS — via variáveis de ambiente (definidas no CFN)
# =========================================================

s3 = boto3.client("s3")

RAW_BUCKET     = os.environ.get("RAW_BUCKET")
TRUSTED_BUCKET = os.environ.get("TRUSTED_BUCKET")

# =========================================================
# CONFIGURAÇÕES
# =========================================================

# Modelo YOLO Pose (deve estar na raiz da imagem Docker)
MODEL_PATH = "/var/task/yolov8n-pose.pt"

# Processar 1 frame a cada N frames
FRAME_SKIP = 5

# =========================================================
# KEYPOINTS
# =========================================================

KEYPOINT_NAMES = {
    0: "nariz",
    1: "olho_esquerdo",
    2: "olho_direito",
    3: "orelha_esquerda",
    4: "orelha_direita",
    5: "ombro_esquerdo",
    6: "ombro_direito",
    7: "cotovelo_esquerdo",
    8: "cotovelo_direito",
    9: "pulso_esquerdo",
    10: "pulso_direito",
    11: "quadril_esquerdo",
    12: "quadril_direito",
    13: "joelho_esquerdo",
    14: "joelho_direito",
    15: "tornozelo_esquerdo",
    16: "tornozelo_direito"
}

# =========================================================
# CARREGAR MODELO — no cold start da Lambda
# =========================================================

print("INFO | Carregando YOLO Pose")

model = YOLO(MODEL_PATH)

print("INFO | Modelo carregado")

# =========================================================
# PROCESSAMENTO
# =========================================================

def process_video(video_path, consentido=False):

    video_name = os.path.basename(video_path)

    output_csv = f"/tmp/{video_name}.csv"

    if not os.path.exists(video_path):
        print(f"ERRO | Video nao encontrado | {video_path}")
        raise FileNotFoundError(f"Video nao encontrado: {video_path}")

    cap = cv2.VideoCapture(video_path)

    if not cap.isOpened():
        raise RuntimeError(f"Nao foi possivel abrir o video: {video_path}")

    all_data = []

    frame_id = 0

    print(f"INFO | Processando video | {video_name}")

    # =====================================================
    # PROCESSAR FRAMES
    # =====================================================

    while cap.isOpened():

        success, frame = cap.read()

        if not success:
            break

        # =================================================
        # PULAR FRAMES
        # =================================================

        if frame_id % FRAME_SKIP != 0:
            frame_id += 1
            continue

        height, width = frame.shape[:2]

        # =================================================
        # INFERÊNCIA YOLO
        # =================================================

        results = model(frame, verbose=False)

        result = results[0]

        # =================================================
        # VERIFICAR KEYPOINTS
        # =================================================

        if result.keypoints is None or len(result.keypoints.xy) == 0:
            frame_id += 1
            continue

        # =================================================
        # KEYPOINTS DE TODAS AS PESSOAS, IGUAL AO TREINO
        # Coordenadas normalizadas, sem filtro de confiança, uma linha
        # por pessoa (person_id). A escolha da pessoa principal é feita
        # na inferência pelo mesmo código do treino
        # (alignfit.atributos.selecionar_pessoa_principal).
        # =================================================

        for person_id, person_keypoints in enumerate(result.keypoints.xy.cpu().numpy()):
            row = {
                "video":     video_name,
                "frame":     frame_id,
                "person_id": person_id,
            }
            for kp_id, (x, y) in enumerate(person_keypoints):
                body_part = KEYPOINT_NAMES[kp_id]
                row[f"{body_part}_x"] = float(x / width)
                row[f"{body_part}_y"] = float(y / height)
            all_data.append(row)

        frame_id += 1

    # =====================================================
    # FINALIZAR VÍDEO
    # =====================================================

    cap.release()

    # =====================================================
    # VALIDAR DADOS
    # =====================================================

    if not all_data:
        raise ValueError(
            f"Nenhum keypoint detectado no video: {video_name}. "
            "Verifique se o corpo está visível no vídeo."
        )

    # =====================================================
    # CRIAR DATAFRAME
    # =====================================================

    df = pd.DataFrame(all_data)

    # =====================================================
    # SALVAR CSV
    # =====================================================

    df.to_csv(output_csv, index=False)

    # =====================================================
    # ENVIAR CSV PARA TRUSTED
    # =====================================================

    # A pasta acompanha o consentimento: sem consentimento, os keypoints são
    # apagados pela Lambda de inferência logo após a análise.
    pasta = "com-consentimento" if consentido else "sem-consentimento"
    trusted_key = f"datasets/{pasta}/{video_name}.csv"

    s3.upload_file(output_csv, TRUSTED_BUCKET, trusted_key)

    # =====================================================
    # CLEANUP TEMPORÁRIO
    # =====================================================

    try:
        os.remove(video_path)
        os.remove(output_csv)
    except OSError:
        pass

    # =====================================================
    # FINALIZAÇÃO
    # =====================================================

    print(f"INFO | Video processado       | {video_name}")
    print(f"INFO | Frames com keypoints   | {len(df)}")
    print(f"INFO | CSV enviado            | s3://{TRUSTED_BUCKET}/{trusted_key}")

    return trusted_key

# =========================================================
# HANDLER
# =========================================================

def lambda_handler(event, context):

    print("INFO | Evento recebido")

    for record in event["Records"]:

        body = json.loads(record["body"])

        detail = body["detail"]

        bucket_name = detail["bucket"]["name"]
        object_key  = detail["object"]["key"]

        video_name  = os.path.basename(object_key)
        local_video = f"/tmp/{video_name}"

        print(f"INFO | Download video | s3://{bucket_name}/{object_key}")

        s3.download_file(bucket_name, object_key, local_video)

        try:
            process_video(local_video, "/com-consentimento/" in object_key)
        except Exception as e:
            print(f"ERRO | Falha ao processar {video_name} | {e}")
            raise  # Re-raise para acionar a DLQ após 3 tentativas

        # Sem consentimento: o vídeo é apagado logo após a extração dos
        # keypoints. Com consentimento: permanece em videos/com-consentimento/
        # para validação posterior pela equipe. (Se o processamento falhar,
        # a regra de ciclo de vida do bucket Raw apaga o vídeo em 1 dia.)
        if "/com-consentimento/" not in object_key:
            s3.delete_object(Bucket=bucket_name, Key=object_key)
            print(f"INFO | Video apagado (sem consentimento) | s3://{bucket_name}/{object_key}")

    print("INFO | Processamento finalizado")
