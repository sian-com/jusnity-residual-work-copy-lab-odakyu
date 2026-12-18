FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -r -g 10001 appuser && useradd -r -u 10001 -g appuser -s /sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py seed_workspace.py ./
# 作業用サーバー役のファイル置き場（名前付きボリュームの初回作成時に、この所有者が引き継がれる）
RUN mkdir -p /srv/workspace && chown -R appuser:appuser /app /srv/workspace

USER appuser
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
