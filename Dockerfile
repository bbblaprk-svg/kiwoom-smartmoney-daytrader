FROM python:3.13-slim
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    RAW_RELEASE=KIWOOM_RAW_MARKET_GATEWAY_1.1.2
RUN addgroup --system gateway && adduser --system --ingroup gateway gateway
COPY KIWOOM_RAW_MARKET_GATEWAY_1_1_2_SOURCE.tar.gz /tmp/source.tar.gz
RUN tar -xzf /tmp/source.tar.gz -C /app && rm -f /tmp/source.tar.gz \
    && python -m pip install --no-cache-dir -r /app/requirements.txt \
    && python -m compileall -q /app/kiwoom_raw_gateway /app/verify.py \
    && PYTHONPATH=/app python /app/verify.py \
    && chown -R gateway:gateway /app
USER gateway
EXPOSE 8000
HEALTHCHECK --interval=20s --timeout=4s --start-period=20s --retries=3 CMD python -c "import json,urllib.request,sys;j=json.load(urllib.request.urlopen('http://127.0.0.1:8000/health',timeout=2));sys.exit(0 if j.get('ok') and j.get('mode')=='RAW_MARKET_DATA_ONLY' else 1)"
CMD ["uvicorn","kiwoom_raw_gateway.main:app","--host","0.0.0.0","--port","8000","--workers","1","--log-level","info","--no-access-log"]
