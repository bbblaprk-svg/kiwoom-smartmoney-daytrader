#!/usr/bin/env bash
set -Eeuo pipefail

RELEASE="KIWOOM_RAW_READER_1.1.0"
ROOT="/opt/kiwoom-raw-reader"
RUNTIME="$ROOT/runtime.env"
READER_FILE="$ROOT/reader.path"
NETWORK="kiwoom-net"
IMAGE="kiwoom-raw-reader:1.1.0"
CONTAINER="kiwoom-raw-reader-live"
SOURCE="KIWOOM_RAW_READER_1_1_0_SOURCE.tar.gz"
DOCKERFILE="Dockerfile"

say(){ printf '%s\n' "$*"; }
fail(){ say "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "run with sudo bash"
[ -f "$SOURCE" ] || fail "$SOURCE missing"
[ -f "$DOCKERFILE" ] || fail "$DOCKERFILE missing"
command -v docker >/dev/null || fail "docker missing"

say "[1/9] GREENFIELD SOURCE AUDIT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tar -xzf "$SOURCE" -C "$TMP"
python3 "$TMP/verify.py"
python3 -m compileall -q "$TMP/kiwoom_raw_reader"

say "[2/9] PRESERVE ONLY KIWOOM APPKEY + SECRETKEY"
APPKEY="${KIWOOM_APPKEY:-${PULSE_KIWOOM_APPKEY:-}}"
SECRETKEY="${KIWOOM_SECRETKEY:-${PULSE_KIWOOM_SECRETKEY:-}}"
for f in /opt/kiwoom-raw-bridge/runtime.env /opt/kiwoom-raw-hub/runtime.env /opt/kiwoom-raw-gateway/runtime.env /opt/pulse-edge/.env; do
  [ -f "$f" ] || continue
  if [ -z "$APPKEY" ]; then
    APPKEY="$(sed -nE 's/^(KIWOOM_APPKEY|PULSE_KIWOOM_APPKEY)=(.*)$/\2/p' "$f" | head -1 | sed 's/^['"'"'"]//;s/['"'"'"]$//')"
  fi
  if [ -z "$SECRETKEY" ]; then
    SECRETKEY="$(sed -nE 's/^(KIWOOM_SECRETKEY|PULSE_KIWOOM_SECRETKEY)=(.*)$/\2/p' "$f" | head -1 | sed 's/^['"'"'"]//;s/['"'"'"]$//')"
  fi
done
[ -n "$APPKEY" ] || fail "Kiwoom APPKEY not found"
[ -n "$SECRETKEY" ] || fail "Kiwoom SECRETKEY not found"

mkdir -p "$ROOT/source"
chmod 700 "$ROOT"
rm -rf "$ROOT/source"/*
tar -xzf "$SOURCE" -C "$ROOT/source"
cp "$DOCKERFILE" "$ROOT/source/Dockerfile"

READER_TOKEN="$(python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(40))
PY
)"
umask 077
cat > "$RUNTIME" <<EOF
KIWOOM_APPKEY=$APPKEY
KIWOOM_SECRETKEY=$SECRETKEY
RAW_READER_TOKEN=$READER_TOKEN
RAW_SCAN_SECONDS=30
RAW_MAX_UNIVERSE=100
EOF
printf '/r/%s\n' "$READER_TOKEN" > "$READER_FILE"
chmod 600 "$RUNTIME" "$READER_FILE"
unset APPKEY SECRETKEY READER_TOKEN
say "CREDENTIAL_PRESERVE_PASS values_not_logged=true reader_token=ROTATED"

say "[3/9] BUILD FROM ZERO"
cd "$ROOT/source"
docker build --pull --no-cache -t "$IMAGE" .
docker run --rm "$IMAGE" python /app/verify.py

say "[4/9] NETWORK + CADDY PRESERVE"
docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
CADDY_PRESENT=false
docker ps --format '{{.Names}}' | grep -qx 'kiwoom-caddy' && CADDY_PRESENT=true || true
say "CADDY_PRESENT=$CADDY_PRESENT"

say "[5/9] REMOVE OLD APP RUNTIMES ONLY"
mapfile -t OLD < <(docker ps -a --format '{{.Names}}' | grep -E '^(kiwoom-raw-(reader|bridge|hub|gateway|live)|pulse-edge)' || true)
for c in "${OLD[@]:-}"; do
  [ -n "$c" ] || continue
  docker rm -f "$c" >/dev/null 2>&1 || true
done

say "[6/9] START REST-FIRST RAW READER"
docker run -d \
  --name "$CONTAINER" \
  --restart unless-stopped \
  --network "$NETWORK" \
  --network-alias pulse-edge \
  --env-file "$RUNTIME" \
  --memory 700m \
  --cpus 1.25 \
  "$IMAGE" >/dev/null

say "[7/9] LOCAL HEALTH + NO HOST PORT"
READY=0
for _ in $(seq 1 30); do
  if docker exec -i "$CONTAINER" python - <<'PY' >/dev/null 2>&1
import urllib.request
urllib.request.urlopen('http://127.0.0.1:8000/health',timeout=2).read()
PY
  then READY=1; break; fi
  sleep 1
done
[ "$READY" -eq 1 ] || { docker logs --tail 120 "$CONTAINER" >&2; fail "local health failed"; }
[ -z "$(docker port "$CONTAINER" || true)" ] || fail "host port unexpectedly published"

docker exec -i "$CONTAINER" python - <<'PY'
import json,urllib.request
j=json.loads(urllib.request.urlopen('http://127.0.0.1:8000/health',timeout=5).read())
assert j['release']=='KIWOOM_RAW_READER_1.1.0'
assert j['decision_engine']=='NONE'
assert j['orders_enabled'] is False
assert j['account_endpoints'] is False
print('LOCAL_HEALTH_PASS')
PY

say "[8/9] PROVE KRX + NXT REST RAW CHANNEL"
OK=0
for _ in $(seq 1 45); do
  if docker exec -i "$CONTAINER" python - <<'PY' >/tmp/kiwoom_reader_probe.$$ 2>/dev/null
import json,os,urllib.request
T=os.environ['RAW_READER_TOKEN']; B=f'http://127.0.0.1:8000/r/{T}'
s=json.loads(urllib.request.urlopen(B+'/status',timeout=8).read())
k=json.loads(urllib.request.urlopen(B+'/universe/KRX?limit=5',timeout=8).read())
n=json.loads(urllib.request.urlopen(B+'/universe/NXT?limit=5',timeout=8).read())
print(json.dumps({'release':s.get('release'),'oauth_ok':s.get('oauth_ok'),'rest_ok':s.get('rest_ok'),'scan_age_sec':s.get('scan_age_sec'),'krx_codes':len(k.get('codes') or []),'nxt_codes':len(n.get('codes') or []),'websocket_required':s.get('websocket_required')},ensure_ascii=False))
assert s.get('oauth_ok') is True
assert s.get('rest_ok',{}).get('KRX') is True
assert s.get('rest_ok',{}).get('NXT') is True
assert len(k.get('codes') or []) > 0
assert len(n.get('codes') or []) > 0
PY
  then OK=1; break; fi
  sleep 2
done
[ "$OK" -eq 1 ] || { docker logs --tail 150 "$CONTAINER" >&2; fail "KRX/NXT REST raw channel not ready"; }
cat /tmp/kiwoom_reader_probe.$$
rm -f /tmp/kiwoom_reader_probe.$$

# Verify one KRX stock raw bundle. This proves executions/orderbook/chart/flows can be requested on demand.
docker exec -i "$CONTAINER" python - <<'PY'
import json,os,urllib.request
T=os.environ['RAW_READER_TOKEN']; B=f'http://127.0.0.1:8000/r/{T}'
j=json.loads(urllib.request.urlopen(B+'/stock/KRX/005930',timeout=30).read())
raw=j.get('raw') or {}
required=('basic','executions','orderbook_10level','minute_1m','foreign_daily','institution_daily','time_price_strength')
assert all(x in raw for x in required)
ok=sum(1 for x in required if 'error' not in (raw.get(x) or {}))
print('KRX_STOCK_RAW_BUNDLE', 'channels_ok=',ok,'/',len(required))
assert ok >= 5
PY

say "[9/9] CADDY UPSTREAM + SECURITY SCOPE"
if docker ps --format '{{.Names}}' | grep -qx 'kiwoom-caddy'; then
  docker exec -i kiwoom-caddy sh -c 'wget -qO- http://pulse-edge:8000/health' >/tmp/kiwoom_caddy_probe.$$
  grep -q 'KIWOOM_RAW_READER_1.1.0' /tmp/kiwoom_caddy_probe.$$ || fail "Caddy upstream alias failed"
  rm -f /tmp/kiwoom_caddy_probe.$$
  say "CADDY_UPSTREAM_PASS"
else
  say "CADDY_UPSTREAM_SKIPPED caddy_not_running=true"
fi

docker exec -i "$CONTAINER" python - <<'PY'
import urllib.error,urllib.request
for p in ('/docs','/openapi.json','/api/public/raw/health'):
    try:
        urllib.request.urlopen('http://127.0.0.1:8000'+p,timeout=3)
        raise SystemExit('unexpected public route '+p)
    except urllib.error.HTTPError as e:
        assert e.code==404,(p,e.code)
print('PUBLIC_SCOPE_PASS')
PY

say "============================================================"
say "KIWOOM REST-FIRST RAW READER DEPLOYED"
say "release=$RELEASE"
say "container=$CONTAINER"
say "reader_path_file=$READER_FILE"
say "data_path=Kiwoom OAuth -> KRX/NXT REST RAW -> Reader -> external analyst"
say "websocket_dependency=NONE"
say "decision_logic=NONE order_logic=NONE account_logic=NONE"
say "============================================================"
