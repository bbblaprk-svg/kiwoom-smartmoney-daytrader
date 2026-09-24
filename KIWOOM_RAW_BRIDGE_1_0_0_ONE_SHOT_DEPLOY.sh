#!/usr/bin/env bash
set -Eeuo pipefail

RELEASE="KIWOOM_RAW_BRIDGE_1.0.0"
ROOT="/opt/kiwoom-raw-bridge"
RUNTIME="$ROOT/runtime.env"
READER_FILE="$ROOT/reader.path"
NETWORK="kiwoom-net"
IMAGE="kiwoom-raw-bridge:1.0.0"
CONTAINER="kiwoom-raw-bridge-live"
SOURCE="KIWOOM_RAW_BRIDGE_1_0_0_SOURCE.tar.gz"
DOCKERFILE="Dockerfile"

say(){ printf '%s\n' "$*"; }
fail(){ say "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "run with sudo bash"
[ -f "$SOURCE" ] || fail "$SOURCE missing"
[ -f "$DOCKERFILE" ] || fail "$DOCKERFILE missing"
command -v docker >/dev/null || fail "docker missing"

say "[1/8] GREENFIELD AUDIT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
tar -xzf "$SOURCE" -C "$TMP"
python3 "$TMP/verify.py"
python3 -m compileall -q "$TMP/kiwoom_raw_bridge"

say "[2/8] PRESERVE ONLY KIWOOM APPKEY + SECRETKEY"
# Read credentials without printing them. Existing decision/runtime logic is never copied.
APPKEY="${KIWOOM_APPKEY:-${PULSE_KIWOOM_APPKEY:-}}"
SECRETKEY="${KIWOOM_SECRETKEY:-${PULSE_KIWOOM_SECRETKEY:-}}"
for f in /opt/pulse-edge/.env /opt/kiwoom-raw-hub/runtime.env /opt/kiwoom-raw-gateway/runtime.env; do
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
print(secrets.token_urlsafe(36))
PY
)"
umask 077
cat > "$RUNTIME" <<EOF
KIWOOM_APPKEY=$APPKEY
KIWOOM_SECRETKEY=$SECRETKEY
RAW_READER_TOKEN=$READER_TOKEN
RAW_SCAN_SECONDS=30
RAW_WS_REFRESH_SECONDS=60
RAW_MAX_ITEMS_PER_VENUE=80
RAW_EVENTS_PER_SYMBOL=160
EOF
printf '/r/%s\n' "$READER_TOKEN" > "$READER_FILE"
chmod 600 "$RUNTIME" "$READER_FILE"
unset APPKEY SECRETKEY READER_TOKEN
say "CREDENTIAL_PRESERVE_PASS values_not_logged=true"

say "[3/8] BUILD FROM ZERO"
cd "$ROOT/source"
docker build --pull --no-cache -t "$IMAGE" .
docker run --rm "$IMAGE" python /app/verify.py

say "[4/8] ISOLATE FROM ALL OLD RAW/PULSE RUNTIMES"
docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
# Stop/remove only old market-data application containers. Caddy is deliberately preserved.
mapfile -t OLD < <(docker ps -a --format '{{.Names}}' | grep -E '^(kiwoom-raw-(hub|live|gateway|bridge)|pulse-edge)' || true)
for c in "${OLD[@]:-}"; do
  [ -n "$c" ] || continue
  docker rm -f "$c" >/dev/null 2>&1 || true
done
say "OLD_APP_RUNTIME_REMOVED CADDY_PRESERVED=true"

say "[5/8] START NEW RAW BRIDGE ONLY"
docker run -d \
  --name "$CONTAINER" \
  --restart unless-stopped \
  --network "$NETWORK" \
  --network-alias pulse-edge \
  --env-file "$RUNTIME" \
  --memory 900m \
  --cpus 1.5 \
  "$IMAGE" >/dev/null

say "[6/8] LOCAL HEALTH + NO HOST PORT"
for _ in $(seq 1 30); do
  if docker exec -i "$CONTAINER" python - <<'PY' >/dev/null 2>&1
import urllib.request
urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2).read()
PY
  then break; fi
  sleep 1
done
PORTS="$(docker port "$CONTAINER" || true)"
[ -z "$PORTS" ] || fail "host port unexpectedly published: $PORTS"
docker exec -i "$CONTAINER" python - <<'PY'
import json, urllib.request
j=json.loads(urllib.request.urlopen('http://127.0.0.1:8000/health',timeout=5).read())
assert j['release']=='KIWOOM_RAW_BRIDGE_1.0.0'
assert j['decision_engine']=='NONE'
assert j['orders_enabled'] is False
assert j['account_endpoints'] is False
print('LOCAL_HEALTH_PASS')
PY

say "[7/8] KIWOOM DATA PATH PROOF"
# Never print the reader token. Read it inside the container.
OK=0
for _ in $(seq 1 45); do
  if docker exec -i "$CONTAINER" python - <<'PY' >/tmp/kiwoom_bridge_probe.$$ 2>/dev/null
import json, os, urllib.request
T=os.environ['RAW_READER_TOKEN']
B=f'http://127.0.0.1:8000/r/{T}'
s=json.loads(urllib.request.urlopen(B+'/status',timeout=5).read())
k=json.loads(urllib.request.urlopen(B+'/rankings/KRX',timeout=5).read())
n=json.loads(urllib.request.urlopen(B+'/rankings/NXT',timeout=5).read())
kr=len((k.get('raw') or {}).get('turnover',{}).get('body',{}).get('trde_prica_upper',[]) or [])
nr=len((n.get('raw') or {}).get('turnover',{}).get('body',{}).get('trde_prica_upper',[]) or [])
print(json.dumps({'oauth_ok':s.get('oauth_ok'),'rest_ok':s.get('rest_ok'),'ws_connected':s.get('ws_connected'),'ws_login_ok':s.get('ws_login_ok'),'krx_turnover_rows':kr,'nxt_turnover_rows':nr,'real_counts':s.get('real_counts'),'real_age_sec':s.get('real_age_sec')},ensure_ascii=False))
assert s.get('oauth_ok') is True
assert s.get('rest_ok',{}).get('KRX') is True
assert s.get('rest_ok',{}).get('NXT') is True
assert s.get('ws_connected') is True
assert s.get('ws_login_ok') is True
assert kr > 0 and nr > 0
PY
  then OK=1; break; fi
  sleep 2
done
[ "$OK" -eq 1 ] || { docker logs --tail 120 "$CONTAINER" >&2; fail "Kiwoom OAuth/REST/WS-login data path not ready"; }
cat /tmp/kiwoom_bridge_probe.$$
rm -f /tmp/kiwoom_bridge_probe.$$

say "[8/8] FINAL SECURITY / SCOPE CHECK"
# Verify forbidden public docs and old public raw route are absent.
docker exec -i "$CONTAINER" python - <<'PY'
import urllib.error, urllib.request
for path in ('/docs','/openapi.json','/api/public/raw/health'):
    try:
        urllib.request.urlopen('http://127.0.0.1:8000'+path,timeout=3)
        raise SystemExit('unexpected public route '+path)
    except urllib.error.HTTPError as e:
        assert e.code == 404, (path,e.code)
print('PUBLIC_EXPOSURE_GATE_PASS')
PY

say "============================================================"
say "KIWOOM RAW BRIDGE DEPLOYED"
say "release=$RELEASE"
say "container=$CONTAINER"
say "reader_path_file=$READER_FILE"
say "scope=OAuth + market REST + realtime WS + RAW reader only"
say "decision_logic=NONE order_logic=NONE account_logic=NONE"
say "NOTE: REAL counts are factual status only; zero REAL is never labeled PASS."
say "============================================================"
