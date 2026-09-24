#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=/opt/kiwoom-chatgpt-direct-reader
NET=kiwoom-net
BRIDGE=kiwoom-chatgpt-direct-reader
TUNNEL=kiwoom-chatgpt-tunnel
IMG=kiwoom-chatgpt-direct-reader:1.0.0
SRC=KIWOOM_CHATGPT_DIRECT_READER_1_0_0_SOURCE.tar.gz
DOCKERFILE=Dockerfile
[ "$(id -u)" -eq 0 ] || { echo 'run with sudo bash'; exit 1; }
[ -f "$SRC" ] || { echo "$SRC missing"; exit 1; }
[ -f "$DOCKERFILE" ] || { echo "$DOCKERFILE missing"; exit 1; }
[ -f /opt/kiwoom-raw-reader/runtime.env ] || { echo 'raw reader runtime missing'; exit 1; }
mkdir -p "$ROOT/src"
rm -rf "$ROOT/src"/*
tar -xzf "$SRC" -C "$ROOT/src"
cp "$DOCKERFILE" "$ROOT/src/Dockerfile"
BRIDGE_TOKEN="$(python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(24))
PY
)"
umask 077
cp /opt/kiwoom-raw-reader/runtime.env "$ROOT/runtime.env"
printf '\nCHATGPT_BRIDGE_TOKEN=%s\nBRIDGE_CACHE_TTL=20\n' "$BRIDGE_TOKEN" >> "$ROOT/runtime.env"
unset BRIDGE_TOKEN
cd "$ROOT/src"
docker build --pull --no-cache -t "$IMG" .
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
docker rm -f "$BRIDGE" "$TUNNEL" >/dev/null 2>&1 || true
docker run -d --name "$BRIDGE" --restart unless-stopped --network "$NET" --env-file "$ROOT/runtime.env" --memory 220m --cpus .40 "$IMG" >/dev/null
for _ in $(seq 1 30); do
  if docker exec "$BRIDGE" python - <<'PY' >/dev/null 2>&1
import urllib.request
urllib.request.urlopen('http://127.0.0.1:8080/health',timeout=2).read()
PY
  then break; fi
  sleep 1
done
docker exec "$BRIDGE" python - <<'PY'
import json,os,urllib.request
T=os.environ['CHATGPT_BRIDGE_TOKEN']
for p in ('/health',f'/c/{T}/status',f'/c/{T}/universe/KRX?limit=1',f'/c/{T}/universe/NXT?limit=1'):
    json.loads(urllib.request.urlopen('http://127.0.0.1:8080'+p,timeout=20).read())
    print('PASS',p.split(T)[0]+'<TOKEN>' if T in p else p)
PY
# Temporary proof tunnel. Only this read-only sidecar is exposed; the real Reader token and Kiwoom credentials never leave the server.
docker run -d --name "$TUNNEL" --restart unless-stopped --network "$NET" cloudflare/cloudflared:latest tunnel --no-autoupdate --url "http://$BRIDGE:8080" >/dev/null
URL=''
for _ in $(seq 1 45); do
  URL="$(docker logs "$TUNNEL" 2>&1 | grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1 || true)"
  [ -n "$URL" ] && break
  sleep 1
done
[ -n "$URL" ] || { docker logs --tail 100 "$TUNNEL"; exit 1; }
TOKEN="$(sed -n 's/^CHATGPT_BRIDGE_TOKEN=//p' "$ROOT/runtime.env" | tail -1)"
printf '%s\n' "$URL" > "$ROOT/public.url"
printf '/c/%s\n' "$TOKEN" > "$ROOT/access.path"
chmod 600 "$ROOT/public.url" "$ROOT/access.path" "$ROOT/runtime.env"
echo '============================================================'
echo 'CHATGPT DIRECT READER TEST TUNNEL READY'
echo "PUBLIC_URL=$URL"
echo "ACCESS_PATH=/c/$TOKEN"
echo 'SCOPE=read-only market data; no Kiwoom keys; no Reader token; no account/order endpoints'
echo 'NOTE=ACCESS_PATH is disposable and rotates on every redeploy'
echo 'NEXT=send PUBLIC_URL and ACCESS_PATH to ChatGPT for direct read verification'
echo '============================================================'
