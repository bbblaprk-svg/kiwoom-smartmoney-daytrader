FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt
COPY kiwoom_raw_hub /app/kiwoom_raw_hub
COPY verify.py /app/verify.py
RUN python -c "import fastapi,httpx,uvicorn,websockets; print('DEPENDENCY_IMPORT_PASS')" \
 && python /app/verify.py \
 && RAW_READER_TOKEN=build-smoke python -c "import kiwoom_raw_hub.client,kiwoom_raw_hub.main; print('RUNTIME_IMPORT_SMOKE_PASS')"
EXPOSE 8000
CMD ["uvicorn","kiwoom_raw_hub.main:app","--host","0.0.0.0","--port","8000","--workers","1","--no-access-log"]
