FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt
COPY bridge.py /app/bridge.py
EXPOSE 8080
CMD ["uvicorn","bridge:app","--host","0.0.0.0","--port","8080","--workers","1","--no-access-log"]
