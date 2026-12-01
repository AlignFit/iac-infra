# =========================================================
# Imagem Docker para a Lambda video-processor
# =========================================================

FROM public.ecr.aws/lambda/python:3.11

# ── Atualizar pip
RUN pip install --upgrade pip setuptools wheel

# ── Todas as dependências em UM único pip install.
# Com vários "pip install --target" separados, cada um resolve as dependências
# sozinho e pode deixar no /var/task versões misturadas de numpy (o pandas
# quebrava com "C extension: None not built"). Num único comando o pip
# resolve tudo junto, com numpy fixo em 1.26.4.
RUN pip install --no-cache-dir --only-binary=:all:     --target "${LAMBDA_TASK_ROOT}"     --extra-index-url https://download.pytorch.org/whl/cpu     "numpy==1.26.4"     "scipy==1.11.4"     "torch==2.2.2"     "torchvision==0.17.2"     "matplotlib==3.8.4"     "seaborn==0.13.2"     "psutil>=5.9.8"     "py-cpuinfo>=9.0.0"     "tqdm>=4.64.0"     "requests>=2.23.0"     "pyyaml>=5.3.1"     "pillow>=7.1.2"     "opencv-python-headless==4.10.0.84"     "pandas==2.2.3"     "boto3==1.35.0"

# ── ultralytics sem dependências (todas já instaladas acima)
RUN pip install --no-cache-dir --no-deps     --target "${LAMBDA_TASK_ROOT}"     "ultralytics==8.3.0"

# Diretórios graváveis para o matplotlib e o ultralytics (só /tmp é gravável)
ENV MPLCONFIGDIR=/tmp YOLO_CONFIG_DIR=/tmp

# Falha o build (e não a Lambda) se algum import quebrar
RUN cd "${LAMBDA_TASK_ROOT}" && python -c "import numpy, pandas, cv2, torch, ultralytics; print('imports ok', numpy.__version__, pandas.__version__)"

# ── Copiar o handler da Lambda
COPY iac-infra/lambda/user_dataset_generator.py ${LAMBDA_TASK_ROOT}/user_dataset_generator.py

# ── Copiar o modelo YOLO Pose
COPY exercises-dataset/yolo/yolov8n-pose.pt ${LAMBDA_TASK_ROOT}/yolov8n-pose.pt

# ── Definir o handler
CMD ["user_dataset_generator.lambda_handler"]
