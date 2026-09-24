FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1
WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt
COPY kiwoom_raw_reader /app/kiwoom_raw_reader
COPY verify.py /app/verify.py
RUN python /app/verify.py && python -m compileall -q /app/kiwoom_raw_reader
EXPOSE 8000
CMD ["uvicorn","kiwoom_raw_reader.app:app","--host","0.0.0.0","--port","8000","--no-access-log","--workers","1"]
