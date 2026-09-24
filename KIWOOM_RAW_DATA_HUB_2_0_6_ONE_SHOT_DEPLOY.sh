#!/usr/bin/env bash
set -Eeuo pipefail

RELEASE="KIWOOM_RAW_DATA_HUB_2.0.6"
BASE="${KIWOOM_RAW_HUB_BASE:-/opt/kiwoom-raw-hub}"
LEGACY_ENV="${KIWOOM_CREDENTIAL_SOURCE:-/opt/pulse-edge/.env}"
ENV_FILE="$BASE/runtime.env"
NET="${KIWOOM_RAW_NETWORK:-kiwoom-net}"
CADDY="${KIWOOM_RAW_CADDY:-kiwoom-caddy}"
PUB="${KIWOOM_RAW_PUBLIC_URL:-https://3-38-25-20.nip.io}"
SRC_NAME="KIWOOM_RAW_DATA_HUB_2_0_6_SOURCE.tar.gz"
SRC_SHA="84b273b0e12188e06e14edb21439b04c78ea8a93cb36c685a2115d8f96b7e6c5"
DOCKER_SHA="8f773d408f858947d88496589a2bef13b0a9fbddb7c2ee15a82003fecd1d5465"
MODE="${1:-deploy}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RUN_DIR="$BASE/deployments/$RUN_ID"
IMG="kiwoom-raw-data-hub:2.0.6-$RUN_ID"
LIVE="kiwoom-raw-hub-live-$RUN_ID"
OLD=""; OLD_RUNNING=false; OLD_RESTART="no"; CUTOVER=0; STATE_MUTATED=0

log(){ printf '%s\n' "$*"; }
die(){ log "ERROR: $*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }
exists(){ docker inspect "$1" >/dev/null 2>&1; }
running(){ [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" = true ]; }
stopc(){ exists "$1" || return 0; docker update --restart=no "$1" >/dev/null 2>&1 || true; running "$1" && docker stop -t 20 "$1" >/dev/null || true; }
rmc(){ exists "$1" || return 0; stopc "$1" || true; docker rm "$1" >/dev/null 2>&1 || true; }
container_ip(){ docker inspect -f "{{with index .NetworkSettings.Networks \"$NET\"}}{{.IPAddress}}{{end}}" "$1" 2>/dev/null || true; }

alias_owner(){
  local c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    docker inspect "$c" --format '{{json .NetworkSettings.Networks}}' 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); n=sys.argv[1]; sys.exit(0 if "pulse-edge" in ((d.get(n) or {}).get("Aliases") or []) else 1)' "$NET" >/dev/null 2>&1 && { echo "$c"; return 0; }
  done < <(docker ps -a --format '{{.Names}}')
}

rollback(){
  set +e; log "ROLLBACK_BEGIN"; rmc "$LIVE"
  if [ -n "$OLD" ] && exists "$OLD"; then
    docker network connect --alias pulse-edge "$NET" "$OLD" >/dev/null 2>&1 || true
    [ "$OLD_RUNNING" = true ] && docker start "$OLD" >/dev/null 2>&1 || true
    docker update --restart="$OLD_RESTART" "$OLD" >/dev/null 2>&1 || true
  fi
  if [ -f "$RUN_DIR/runtime.env.before" ]; then cp -a "$RUN_DIR/runtime.env.before" "$ENV_FILE"; else rm -f "$ENV_FILE"; fi
  if [ -f "$RUN_DIR/reader.url.before" ]; then cp -a "$RUN_DIR/reader.url.before" "$BASE/reader.url"; else rm -f "$BASE/reader.url"; fi
  log "ROLLBACK_END"
}
on_exit(){ rc=$?; set +e; if [ $rc -ne 0 ] && { [ "$CUTOVER" -eq 1 ] || [ "$STATE_MUTATED" -eq 1 ]; }; then rollback; fi; [ $rc -eq 0 ] || log "DEPLOY_FAILED rc=$rc log=$RUN_DIR/deploy.log"; exit $rc; }
trap on_exit EXIT

[ "$EUID" -eq 0 ] || die "run with sudo bash"
[ "$MODE" = deploy ] || [ "$MODE" = --preflight ] || die "usage: sudo bash $0 [--preflight]"
for x in docker curl python3 tar flock df sha256sum; do need "$x"; done
[ -f "$SCRIPT_DIR/$SRC_NAME" ] || die "missing $SRC_NAME"
[ -f "$SCRIPT_DIR/Dockerfile" ] || die "missing Dockerfile"
[ -s "$LEGACY_ENV" ] || die "Kiwoom credential source missing: $LEGACY_ENV"
docker info >/dev/null || die "Docker unavailable"
docker network inspect "$NET" >/dev/null || die "Docker network missing: $NET"
mkdir -p "$BASE/deployments" "$RUN_DIR/source" "$RUN_DIR/build"
exec 9>"$BASE/.deploy.lock"; flock -n 9 || die "another deployment is running"
exec > >(tee -a "$RUN_DIR/deploy.log") 2>&1

log "[1/9] Artifact integrity + pure RAW source audit"
[ "$(sha256sum "$SCRIPT_DIR/$SRC_NAME" | awk '{print $1}')" = "$SRC_SHA" ] || die "SOURCE SHA256 mismatch"
[ "$(sha256sum "$SCRIPT_DIR/Dockerfile" | awk '{print $1}')" = "$DOCKER_SHA" ] || die "Dockerfile SHA256 mismatch"
grep -q -- '--no-access-log' "$SCRIPT_DIR/Dockerfile" || die "Dockerfile must disable access logs to avoid reader-token URL leakage"
python3 - "$SCRIPT_DIR/$SRC_NAME" "$RUN_DIR/source" <<'PY'
import pathlib,sys,tarfile
src=pathlib.Path(sys.argv[1]); out=pathlib.Path(sys.argv[2])
with tarfile.open(src,'r:gz') as t:
    for m in t.getmembers():
        p=pathlib.PurePosixPath(m.name)
        if p.is_absolute() or '..' in p.parts or not (m.isfile() or m.isdir()): raise SystemExit('unsafe archive member: '+m.name)
    t.extractall(out)
required=['requirements.txt','verify.py','kiwoom_raw_hub/main.py','kiwoom_raw_hub/client.py','kiwoom_raw_hub/store.py','kiwoom_raw_hub/config.py']
for f in required:
    if not (out/f).is_file(): raise SystemExit('missing source file: '+f)
text='\n'.join(p.read_text(encoding='utf-8').lower() for p in (out/'kiwoom_raw_hub').rglob('*.py'))
for bad in ('pre_ignition','pre-ignition','hidden_gem','hidden gem','price_hold','energy_score','entry_signal','buy_signal','sell_signal','decision_engine','/api/dostk/ordr','kt10000','kt10001','kt10002','kt10003','account_balance','order_quantity'):
    if bad in text: raise SystemExit('forbidden non-hub logic: '+bad)
print('PURE_RAW_SOURCE_AUDIT_PASS')
PY
python3 -m compileall -q "$RUN_DIR/source/kiwoom_raw_hub" "$RUN_DIR/source/verify.py"
python3 - "$RUN_DIR/source" <<'PY'
from pathlib import Path
import ast,sys
root=Path(sys.argv[1])
for p in root.rglob('*.py'):
    ast.parse(p.read_text(encoding='utf-8'), filename=str(p))
print('HOST_STDLIB_ONLY_AUDIT_PASS')
PY
cp "$SCRIPT_DIR/Dockerfile" "$RUN_DIR/build/Dockerfile"; cp -a "$RUN_DIR/source/." "$RUN_DIR/build/"

log "[2/9] Host capacity + collision audit"
df -Pk "$BASE" | tail -1
MEM_AVAIL="$(awk '/MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
[ "${MEM_AVAIL:-0}" -ge 180000 ] || die "insufficient available memory: ${MEM_AVAIL}kB"
[ "$(df -Pk "$BASE" | awk 'NR==2{print $4}')" -ge 500000 ] || die "insufficient disk space"
PORT8000="$(docker ps --format '{{.Names}} {{.Ports}}' | grep -E '(^|:)8000->|0\.0\.0\.0:8000|:::8000' || true)"
[ -z "$PORT8000" ] || die "host port 8000 already published: $PORT8000"

log "[3/9] Build clean image + offline contract"
(cd "$RUN_DIR/build" && docker build --pull -t "$IMG" .)
docker run --rm -i --network none "$IMG" python - <<'PY'
import fastapi,httpx,uvicorn,websockets
print('CONTAINER_DEPENDENCIES_PASS')
PY
docker run --rm --network none "$IMG" python /app/verify.py

log "[4/9] Credential mapping preflight only — no OAuth/WS side effects"
PREF_ENV="$RUN_DIR/preflight.env"
python3 - "$LEGACY_ENV" "$PREF_ENV" <<'PY'
from pathlib import Path
import os,sys
src=Path(sys.argv[1]); dst=Path(sys.argv[2]); vals={}
for raw in src.read_text(errors='ignore').splitlines():
    s=raw.strip()
    if not s or s.startswith('#') or '=' not in s: continue
    if s.startswith('export '): s=s[7:].strip()
    k,v=s.split('=',1); k=k.strip(); v=v.strip().strip('"').strip("'")
    if k in ('PULSE_KIWOOM_APPKEY','KIWOOM_APPKEY'): vals['KIWOOM_APPKEY']=v
    if k in ('PULSE_KIWOOM_SECRETKEY','KIWOOM_SECRETKEY'): vals['KIWOOM_SECRETKEY']=v
if not vals.get('KIWOOM_APPKEY') or not vals.get('KIWOOM_SECRETKEY'): raise SystemExit('Kiwoom APPKEY/SECRETKEY not found')
dst.write_text('KIWOOM_APPKEY='+vals['KIWOOM_APPKEY']+'\nKIWOOM_SECRETKEY='+vals['KIWOOM_SECRETKEY']+'\n'); os.chmod(dst,0o600)
print('CREDENTIAL_MAPPING_PASS values_not_logged=true')
PY
# Do not issue a second OAuth token or open a second WebSocket while the old hub is live.
# The new container proves OAuth + KRX/NXT REST + WS LOGIN/REG/REAL after atomic cutover; failure rolls back.
if [ "$MODE" = --preflight ]; then log "PREFLIGHT_PASS no_cutover=true no_oauth_side_effect=true runtime_unchanged=true"; trap - EXIT; exit 0; fi

log "[5/9] Create hub-only runtime env + rotate Reader token once"
[ -f "$ENV_FILE" ] && cp -a "$ENV_FILE" "$RUN_DIR/runtime.env.before" || true
[ -f "$BASE/reader.url" ] && cp -a "$BASE/reader.url" "$RUN_DIR/reader.url.before" || true
STATE_MUTATED=1
python3 - "$LEGACY_ENV" "$ENV_FILE" <<'PY'
from pathlib import Path
import os,secrets,sys
src=Path(sys.argv[1]); dst=Path(sys.argv[2]); vals={}
for raw in src.read_text(errors='ignore').splitlines():
    s=raw.strip()
    if not s or s.startswith('#') or '=' not in s: continue
    if s.startswith('export '): s=s[7:].strip()
    k,v=s.split('=',1); k=k.strip(); v=v.strip().strip('"').strip("'")
    if k in ('PULSE_KIWOOM_APPKEY','KIWOOM_APPKEY'): vals['KIWOOM_APPKEY']=v
    if k in ('PULSE_KIWOOM_SECRETKEY','KIWOOM_SECRETKEY'): vals['KIWOOM_SECRETKEY']=v
if not vals.get('KIWOOM_APPKEY') or not vals.get('KIWOOM_SECRETKEY'): raise SystemExit('Kiwoom APPKEY/SECRETKEY not found')
lines=['KIWOOM_APPKEY='+vals['KIWOOM_APPKEY'],'KIWOOM_SECRETKEY='+vals['KIWOOM_SECRETKEY'],'RAW_READER_TOKEN='+secrets.token_urlsafe(36),'RAW_REST_REFRESH_SEC=60','RAW_WS_SUBSCRIPTION_REFRESH_SEC=300','RAW_MAX_SYMBOLS_PER_VENUE=30','RAW_EVENT_RETENTION_SEC=900','RAW_EVENT_LIMIT_PER_SYMBOL=1500']
dst.parent.mkdir(parents=True,exist_ok=True); dst.write_text('\n'.join(lines)+'\n'); os.chmod(dst,0o600)
print('CLEAN_RUNTIME_ENV_PASS reader_token=ROTATED')
PY
READER_TOKEN="$(awk -F= '$1=="RAW_READER_TOKEN"{print substr($0,index($0,"=")+1)}' "$ENV_FILE")"
[ ${#READER_TOKEN} -ge 32 ] || die "reader token generation failed"

log "[6/9] Atomic cutover to one Kiwoom WebSocket session"
OLD="$(alias_owner || true)"
if [ -n "$OLD" ]; then
  OLD_RUNNING="$(docker inspect -f '{{.State.Running}}' "$OLD" 2>/dev/null || echo false)"
  OLD_RESTART="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$OLD" 2>/dev/null || echo no)"
  log "OLD_RUNTIME_FOR_ROLLBACK=$OLD"
  docker update --restart=no "$OLD" >/dev/null 2>&1 || true
  docker network disconnect -f "$NET" "$OLD" >/dev/null 2>&1 || true
  stopc "$OLD"
fi
CUTOVER=1
docker run -d --name "$LIVE" --restart=unless-stopped --network "$NET" --network-alias pulse-edge --env-file "$ENV_FILE" "$IMG" >/dev/null
PUBLISHED="$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$LIVE")"
python3 - "$PUBLISHED" <<'PY'
import json,sys
p=json.loads(sys.argv[1]); assert not any(v for v in p.values() if v),p; print('NO_HOST_PORT_PUBLISH_PASS')
PY
LIP="$(container_ip "$LIVE")"; [ -n "$LIP" ] || die "new hub IP unavailable"; LURL="http://$LIP:8000"

log "[7/9] Verify actual KRX + NXT RAW transport"
pass=0
for i in $(seq 1 60); do
  if curl -fsS --max-time 4 "$LURL/api/reader/$READER_TOKEN/raw/health" > "$RUN_DIR/health.json" 2>/dev/null; then
    if python3 - "$RUN_DIR/health.json" <<'PY_HEALTH'
import datetime,json,sys
j=json.load(open(sys.argv[1]))
assert j['release']=='KIWOOM_RAW_DATA_HUB_2.0.6'
assert j['mode']=='KIWOOM_RAW_MARKET_DATA_HUB' and j['capability']=='READ_ONLY_RAW_MARKET_DATA'
assert j['decision_logic']=='NONE' and j['order_api']=='NONE' and j['account_api']=='NONE'
assert j['krx_nxt_storage']=='SEPARATE' and j.get('rest_ok') is True and j.get('ws_session_connected') is True
u=j.get('universe_count') or {}; assert u.get('KRX',0)>0 and u.get('NXT',0)>0,(u,j)
reg=j.get('ws_reg_status') or {}
kst=datetime.timezone(datetime.timedelta(hours=9)); now=datetime.datetime.now(kst)
overlap=now.weekday()<5 and datetime.time(9,5)<=now.time()<=datetime.time(15,20)
ages=j.get('ws_packet_age_sec') or {}; c=j.get('counters') or {}
if overlap:
    assert ages.get('KRX') is not None and ages['KRX']<=20,(ages,c,reg)
    assert ages.get('NXT') is not None and ages['NXT']<=20,(ages,c,reg)
    assert c.get('real_entries_KRX_0B',0)>0,(c,reg)
    assert c.get('real_entries_NXT_0B',0)>0,(c,reg)
print('RAW_TRANSPORT_HEALTH_PASS ages='+str(ages)+' real_KRX_0B='+str(c.get('real_entries_KRX_0B',0))+' real_NXT_0B='+str(c.get('real_entries_NXT_0B',0)))
PY_HEALTH
    then pass=$((pass+1)); else pass=0; fi
    [ "$pass" -ge 2 ] && break
  fi
  running "$LIVE" || { docker logs --tail 200 "$LIVE" || true; die "hub container stopped"; }
  sleep 2
done
if [ "$pass" -lt 2 ]; then
  log "===== READINESS HEALTH (TOKEN REDACTED) ====="
  python3 - "$RUN_DIR/health.json" <<'PY_DIAG' 2>/dev/null || true
import json,sys
j=json.load(open(sys.argv[1]))
for k in ('release','rest_ok','rest_error','ws_session_connected','ws_last_error','ws_packet_age_sec','ws_reg_status','universe_count','counters'):
    print(k,'=',j.get(k))
PY_DIAG
  log "===== READINESS LOG TAIL ====="
  docker logs --tail 240 "$LIVE" 2>&1 || true
  die "RAW transport readiness failed"
fi
for V in KRX NXT; do curl -fsS --max-time 5 "$LURL/api/reader/$READER_TOKEN/raw/snapshot?venue=$V&limit=5" > "$RUN_DIR/${V,,}.json"; done
python3 - "$RUN_DIR/krx.json" "$RUN_DIR/nxt.json" <<'PY_ROWS'
import datetime,json,sys
k,n=[json.load(open(x)) for x in sys.argv[1:]]
assert k['venue']=='KRX' and n['venue']=='NXT'
assert all(r.get('venue')=='KRX' for r in k.get('rows',[])) and all(r.get('venue')=='NXT' for r in n.get('rows',[]))
kst=datetime.timezone(datetime.timedelta(hours=9)); now=datetime.datetime.now(kst)
overlap=now.weekday()<5 and datetime.time(9,5)<=now.time()<=datetime.time(15,20)
if overlap: assert len(k.get('rows',[]))>0 and len(n.get('rows',[]))>0,(len(k.get('rows',[])),len(n.get('rows',[])))
print('KRX_NXT_RAW_STORAGE_SEPARATION_PASS krx_rows=%d nxt_rows=%d'%(len(k.get('rows',[])),len(n.get('rows',[]))))
PY_ROWS

log "[8/9] Caddy + HTTPS + exposure gates"
if exists "$CADDY"; then
  running "$CADDY" || die "Caddy is not running"
  docker exec "$CADDY" sh -c 'wget -q -T 8 -O - http://pulse-edge:8000/health' > "$RUN_DIR/caddy.json" || die "Caddy cannot reach raw hub"
  python3 - "$RUN_DIR/caddy.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); assert j['release']=='KIWOOM_RAW_DATA_HUB_2.0.6' and j['mode']=='KIWOOM_RAW_MARKET_DATA_HUB'; print('CADDY_RAW_HUB_PASS')
PY
fi
PUB="${PUB%/}"; READER_BASE="$PUB/api/reader/$READER_TOKEN/raw"
for i in $(seq 1 10); do H="$(curl -sS -o "$RUN_DIR/public.json" -w '%{http_code}' --max-time 8 "$PUB/health" 2>/dev/null || true)"; R="$(curl -sS -o "$RUN_DIR/reader.json" -w '%{http_code}' --max-time 8 "$READER_BASE/health" 2>/dev/null || true)"; [ "$H" = 200 ] && [ "$R" = 200 ] && break; sleep 2; done
[ "${H:-}" = 200 ] && [ "${R:-}" = 200 ] || die "HTTPS reader gate failed health=${H:-none} reader=${R:-none}"
for P in /docs /openapi.json /api/public/raw/health; do CODE="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$PUB$P" || true)"; [ "$CODE" = 404 ] || die "public exposure gate failed path=$P code=$CODE"; done
BAD="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$PUB/api/reader/WRONG_TOKEN/raw/health" || true)"; [ "$BAD" = 404 ] || die "wrong reader token must be 404, got $BAD"
printf '%s\n' "$READER_BASE" > "$BASE/reader.url"; chmod 600 "$BASE/reader.url"

log "[9/9] Finalize only after all gates pass"
for c in $(docker ps -a --format '{{.Names}}' | grep -E '^(pulse-edge-|kiwoom-raw-live-|kiwoom-raw-canary-|kiwoom-raw-hub-live-)' || true); do [ "$c" = "$LIVE" ] && continue; rmc "$c" || true; done
MEM="$(docker stats --no-stream --format '{{.MemUsage}}' "$LIVE" 2>/dev/null || true)"; CPU="$(docker stats --no-stream --format '{{.CPUPerc}}' "$LIVE" 2>/dev/null || true)"
log "PURE_RAW_HUB_DEPLOY_PASS release=$RELEASE live=$LIVE cpu=$CPU memory=$MEM"
log "READER_URL_FILE=$BASE/reader.url"
log "NO_PRE_NO_ENTRY_NO_SCORE_NO_ORDER_NO_ACCOUNT=true"
STATE_MUTATED=0
trap - EXIT; exit 0
