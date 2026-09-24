#!/usr/bin/env bash
set -Eeuo pipefail

RELEASE="KIWOOM_RAW_MARKET_GATEWAY_1.1.2"
BASE="${KIWOOM_RAW_BASE:-/opt/kiwoom-raw-gateway}"
ENV_SOURCE="${KIWOOM_RAW_ENV_SOURCE:-/opt/pulse-edge/.env}"
ENV_FILE="$BASE/runtime.env"
NET="${KIWOOM_RAW_NETWORK:-kiwoom-net}"
CADDY="${KIWOOM_RAW_CADDY:-kiwoom-caddy}"
PUB="${KIWOOM_RAW_PUBLIC_URL:-https://3-38-25-20.nip.io}"
REQUIRE_PUBLIC="${KIWOOM_RAW_REQUIRE_PUBLIC:-true}"
SRC_NAME="KIWOOM_RAW_MARKET_GATEWAY_1_1_2_SOURCE.tar.gz"
DF_NAME="Dockerfile"
EXPECTED_SRC_SHA="196bd2d4d9dc02b90568f0c6d8e53b9ff7271c271123935c830c47e1b7c2d91d"
EXPECTED_DF_SHA="9485a3a929afd94c388080c2942ac74c78f1581cd644ef47ae41b7d343bdd1dd"
MODE="${1:-deploy}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RUN_DIR="$BASE/deployments/$RUN_ID"
IMG="kiwoom-raw-gateway:1.1.2-$RUN_ID"
CANARY="kiwoom-raw-canary-$RUN_ID"
LIVE="kiwoom-raw-live-$RUN_ID"
OLD=""
OLD_RUNNING=false
OLD_RESTART="no"
CUTOVER=0
SUCCESS=0

log(){ printf '%s\n' "$*"; }
die(){ log "ERROR: $*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }
exists(){ docker inspect "$1" >/dev/null 2>&1; }
running(){ [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" = true ]; }
stopc(){ exists "$1" || return 0; docker update --restart=no "$1" >/dev/null 2>&1 || true; running "$1" && docker stop -t 25 "$1" >/dev/null || true; }
rmc(){ exists "$1" || return 0; stopc "$1" || true; docker rm "$1" >/dev/null 2>&1 || true; }
container_ip(){ docker inspect -f "{{with index .NetworkSettings.Networks \"$NET\"}}{{.IPAddress}}{{end}}" "$1" 2>/dev/null || true; }

resolve_artifact(){
  local label="$1" canonical="$2" pattern="$3" exact="$SCRIPT_DIR/$2"; local -a a=()
  if [ -f "$exact" ]; then printf '%s\n' "$exact"; return 0; fi
  mapfile -t a < <(find "$SCRIPT_DIR" -maxdepth 1 -type f -name "$pattern" -print | sort)
  [ "${#a[@]}" -eq 1 ] || die "$label missing or ambiguous; expected $canonical, candidates=${#a[@]}"
  printf '%s\n' "${a[0]}"
}

alias_owners(){
  local c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    docker inspect "$c" --format '{{json .NetworkSettings.Networks}}' 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); n=sys.argv[1]; sys.exit(0 if "pulse-edge" in ((d.get(n) or {}).get("Aliases") or []) else 1)' "$NET" >/dev/null 2>&1 && echo "$c"
  done < <(docker ps -a --format '{{.Names}}')
}

rollback(){
  set +e
  log "ROLLBACK_BEGIN"
  rmc "$LIVE"
  if [ -n "$OLD" ] && exists "$OLD"; then
    docker network connect --alias pulse-edge "$NET" "$OLD" >/dev/null 2>&1 || true
    [ "$OLD_RUNNING" = true ] && docker start "$OLD" >/dev/null 2>&1 || true
    docker update --restart="$OLD_RESTART" "$OLD" >/dev/null 2>&1 || true
  fi
  [ -f "$RUN_DIR/runtime.env.before" ] && cp -a "$RUN_DIR/runtime.env.before" "$ENV_FILE" || true
  [ -f "$RUN_DIR/reader.url.before" ] && cp -a "$RUN_DIR/reader.url.before" "$BASE/reader.url" || true
  log "ROLLBACK_END"
}
on_exit(){
  rc=$?; set +e; rmc "$CANARY"
  if [ $rc -ne 0 ] && [ "$CUTOVER" -eq 1 ]; then
    rollback
  elif [ $rc -ne 0 ]; then
    [ -f "$RUN_DIR/runtime.env.before" ] && cp -a "$RUN_DIR/runtime.env.before" "$ENV_FILE" || true
    [ -f "$RUN_DIR/reader.url.before" ] && cp -a "$RUN_DIR/reader.url.before" "$BASE/reader.url" || true
  fi
  [ $rc -eq 0 ] || log "DEPLOY_FAILED rc=$rc log=$RUN_DIR/deploy.log"
  exit $rc
}
trap on_exit EXIT

for x in docker curl python3 sha256sum awk grep sed flock df find tar; do need "$x"; done
[ "$EUID" -eq 0 ] || die "run with: sudo bash $0 [--preflight]"
[ "$MODE" = deploy ] || [ "$MODE" = --preflight ] || die "usage: sudo bash $0 [--preflight]"
mkdir -p "$BASE/deployments" "$RUN_DIR/build" "$RUN_DIR/source"
exec 9>"$BASE/.deploy.lock"; flock -n 9 || die "another raw-gateway deployment is running"
exec > >(tee -a "$RUN_DIR/deploy.log") 2>&1

log "[0/10] GREENFIELD RAW MARKET GATEWAY $RELEASE"
log "Old candidate/scoring/history/UI data will NOT be mounted or imported."

log "[1/10] Artifact integrity + source contract"
DF_PATH="$(resolve_artifact Dockerfile "$DF_NAME" 'Dockerfile*')"
SRC_PATH="$(resolve_artifact SOURCE "$SRC_NAME" 'KIWOOM_RAW_MARKET_GATEWAY_1_1_2_SOURCE*.gz')"
REAL_SRC="$(sha256sum "$SRC_PATH"|awk '{print $1}')"; REAL_DF="$(sha256sum "$DF_PATH"|awk '{print $1}')"
[ "$REAL_SRC" = "$EXPECTED_SRC_SHA" ] || die "source SHA mismatch expected=$EXPECTED_SRC_SHA actual=$REAL_SRC"
[ "$REAL_DF" = "$EXPECTED_DF_SHA" ] || die "Dockerfile SHA mismatch expected=$EXPECTED_DF_SHA actual=$REAL_DF"
cp "$DF_PATH" "$RUN_DIR/build/Dockerfile"; cp "$SRC_PATH" "$RUN_DIR/build/$SRC_NAME"
python3 - "$SRC_PATH" "$RUN_DIR/source" <<'PY'
import pathlib,sys,tarfile
src=pathlib.Path(sys.argv[1]); out=pathlib.Path(sys.argv[2]); seen=set()
with tarfile.open(src,'r:gz') as t:
    for m in t.getmembers():
        p=pathlib.PurePosixPath(m.name)
        if p.is_absolute() or '..' in p.parts or str(p) in seen or not (m.isfile() or m.isdir()): raise SystemExit('unsafe archive member: '+m.name)
        seen.add(str(p))
    t.extractall(out,filter='data')
for req in ['requirements.txt','verify.py','kiwoom_raw_gateway/main.py','kiwoom_raw_gateway/client.py','kiwoom_raw_gateway/state.py','kiwoom_raw_gateway/config.py']:
    if not (out/req).is_file(): raise SystemExit('archive missing '+req)
run='\n'.join(p.read_text(encoding='utf-8') for p in (out/'kiwoom_raw_gateway').glob('*.py'))
for bad in ('/api/dostk/ordr','kt10000','kt10001','kt10002','kt10003','/api/public/raw'):
    if bad in run: raise SystemExit('forbidden capability/path: '+bad)
main=(out/'kiwoom_raw_gateway/main.py').read_text(encoding='utf-8')
if 'docs_url=None' not in main or 'openapi_url=None' not in main: raise SystemExit('FastAPI docs/openapi must be disabled')
print('ARCHIVE_NO_ORDER_NO_PUBLIC_RAW_PASS files='+str(len(seen)))
PY
python3 -m compileall -q "$RUN_DIR/source/kiwoom_raw_gateway" "$RUN_DIR/source/verify.py"
PYTHONPATH="$RUN_DIR/source" python3 "$RUN_DIR/source/verify.py"

log "[2/10] Build secret-minimal runtime env + safe Reader-token rotation"
[ -s "$ENV_SOURCE" ] || die "credential source missing: $ENV_SOURCE"
[ -f "$ENV_FILE" ] && cp -a "$ENV_FILE" "$RUN_DIR/runtime.env.before" || true
[ -f "$BASE/reader.url" ] && cp -a "$BASE/reader.url" "$RUN_DIR/reader.url.before" || true
python3 - "$ENV_SOURCE" "$ENV_FILE" "$MODE" <<'PY'
from pathlib import Path
import sys,os,secrets
src=Path(sys.argv[1]); dst=Path(sys.argv[2]); mode=sys.argv[3]
raw=src.read_bytes().splitlines(); keep=[]; present=set()
for ln in raw:
    st=ln.lstrip()
    if not st or st.startswith(b'#') or b'=' not in st: continue
    k=st.split(b'=',1)[0].strip()
    if k in (b'PULSE_KIWOOM_APPKEY',b'PULSE_KIWOOM_SECRETKEY'):
        keep.append(st); present.add(k)
missing=[x.decode() for x in (b'PULSE_KIWOOM_APPKEY',b'PULSE_KIWOOM_SECRETKEY') if x not in present]
if missing: raise SystemExit('missing Kiwoom credentials: '+','.join(missing))
reader=None
if mode == '--preflight' and dst.exists():
    for ln in dst.read_bytes().splitlines():
        if ln.startswith(b'RAW_READER_TOKEN='):
            v=ln.split(b'=',1)[1].strip().decode('ascii','ignore')
            if len(v)>=32: reader=v
# Actual 1.1.2 deployment rotates the Reader token because the 1.1.0 token
# was displayed during troubleshooting. No user input is required.
if not reader: reader=secrets.token_urlsafe(32)
fixed=[
 b'RAW_RELEASE=KIWOOM_RAW_MARKET_GATEWAY_1.1.2',b'RAW_FEED_ENABLED=true',b'RAW_SCAN_INTERVAL_SEC=60',
 b'RAW_ROTATION_INTERVAL_SEC=6',b'RAW_WS_MAX_ITEMS=30',b'RAW_ANCHOR_PER_VENUE=8',b'RAW_CANDIDATE_CAP_PER_VENUE=120',
 b'RAW_EVENT_RETAIN_SEC=900',b'RAW_EVENT_MAX_PER_SYMBOL=1200',b'RAW_STALE_MS=20000',b'RAW_PUBLIC_LIMIT_MAX=200',
 b'RAW_WS_TYPES=0B,0D,0w',b'RAW_ALLOW_PROGRAM_WS=true',('RAW_READER_TOKEN='+reader).encode()
]
dst.parent.mkdir(parents=True,exist_ok=True); dst.write_bytes(b'\n'.join(keep+fixed)+b'\n'); os.chmod(dst,0o600)
print('RUNTIME_ENV_PASS credentials_preserved=2 reader_token=' + ('PRESERVED_FOR_PREFLIGHT' if mode=='--preflight' else 'ROTATED_FOR_DEPLOY') + ' nonsecret_overrides='+str(len(fixed)-1))
PY
READER_TOKEN="$(python3 - "$ENV_FILE" <<'PYTOKEN'
from pathlib import Path
import sys
for ln in Path(sys.argv[1]).read_text().splitlines():
    if ln.startswith('RAW_READER_TOKEN='):
        v=ln.split('=',1)[1].strip()
        if len(v)<32: raise SystemExit(2)
        print(v); break
else: raise SystemExit(3)
PYTOKEN
)"
[ -n "$READER_TOKEN" ] || die "reader token missing after env build"

FREE_KB="$(df -Pk "$BASE"|awk 'NR==2{print $4}')"; [ "$FREE_KB" -ge 614400 ] || die "disk free below 600MB"
docker info >/dev/null || die "Docker unavailable"
docker network inspect "$NET" >/dev/null || die "network missing: $NET"
if exists "$CADDY"; then running "$CADDY" || die "Caddy not running: $CADDY"; fi
mapfile -t OWNERS < <(alias_owners); [ "${#OWNERS[@]}" -le 1 ] || die "multiple pulse-edge alias owners: ${OWNERS[*]}"
OLD="${OWNERS[0]:-}"
if [ -n "$OLD" ]; then OLD_RUNNING="$(docker inspect -f '{{.State.Running}}' "$OLD")"; OLD_RESTART="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$OLD")"; log "PREVIOUS_RUNTIME=$OLD running=$OLD_RUNNING (kept only for rollback)"; fi

log "[3/10] Docker build + embedded offline contract"
(cd "$RUN_DIR/build" && docker build --pull -t "$IMG" .)
docker run --rm --network none -e RAW_FEED_ENABLED=false "$IMG" python /app/verify.py

log "[4/10] Secret-safe Kiwoom OAuth + read-only KRX REST preflight"
docker run --rm -i --network "$NET" --env-file "$ENV_FILE" "$IMG" python - <<'PY'
import asyncio
from kiwoom_raw_gateway.client import KiwoomReadOnlyClient
async def main():
    c=KiwoomReadOnlyClient()
    try:
        await c.token(); print('KIWOOM_OAUTH=PASS')
        x=await c.rest('ka10032','/api/dostk/rkinfo',{'mrkt_tp':'000','mang_stk_incls':'0','stex_tp':'1'})
        assert isinstance((x.get('body') or {}).get('trde_prica_upper',[]),list)
        print('KIWOOM_READONLY_REST_KRX=PASS')
    finally: await c.close()
asyncio.run(main())
PY

log "[5/10] Feed-OFF canary"
docker run -d --name "$CANARY" --restart=no --network "$NET" --env-file "$ENV_FILE" -e RAW_FEED_ENABLED=false "$IMG" >/dev/null
CIP="$(container_ip "$CANARY")"; [ -n "$CIP" ] || die "canary IP missing"
for i in $(seq 1 45); do
  if curl -fsS --max-time 3 "http://$CIP:8000/api/reader/$READER_TOKEN/raw/health" >"$RUN_DIR/canary.json" 2>/dev/null; then break; fi
  running "$CANARY" || { docker logs --tail 100 "$CANARY"||true; die "canary stopped"; }; sleep 1
done
python3 - "$RUN_DIR/canary.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); assert j['ok'] and j['mode']=='RAW_MARKET_DATA_ONLY' and j['orders_enabled'] is False and j['feed_enabled'] is False,j
print('CANARY_CONTRACT_PASS')
PY
legacy_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 3 "http://$CIP:8000/api/public/raw/health" || true)"
docs_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 3 "http://$CIP:8000/docs" || true)"
[ "$legacy_code" = 404 ] || die "legacy public raw route must be 404, got $legacy_code"
[ "$docs_code" = 404 ] || die "FastAPI docs must be 404, got $docs_code"
log "DEDICATED_READER_CANARY_PASS public_raw=404 docs=404"
rmc "$CANARY"
if [ "$MODE" = --preflight ]; then log "PREFLIGHT_PASS (no cutover)"; SUCCESS=1; trap - EXIT; exit 0; fi

log "[6/10] Cutover: detach old logic, start new raw gateway"
CUTOVER=1
if [ -n "$OLD" ]; then docker update --restart=no "$OLD" >/dev/null 2>&1 || true; docker network disconnect -f "$NET" "$OLD" >/dev/null 2>&1 || true; stopc "$OLD"; fi
docker run -d --name "$LIVE" --restart=unless-stopped --network "$NET" --network-alias pulse-edge --env-file "$ENV_FILE" "$IMG" >/dev/null
LIP="$(container_ip "$LIVE")"; [ -n "$LIP" ] || die "live IP missing"; LURL="http://$LIP:8000"

log "[7/10] Live OAuth/REST/SINGLE-WebSocket readiness (venue time-multiplex)"
ready=0; stable=0
for i in $(seq 1 120); do
  if curl -fsS --max-time 3 "$LURL/api/reader/$READER_TOKEN/raw/health" >"$RUN_DIR/live-health.json" 2>/dev/null; then
    if python3 - "$RUN_DIR/live-health.json" <<'PYREADY'
import json,sys,datetime
j=json.load(open(sys.argv[1])); assert j['mode']=='RAW_MARKET_DATA_ONLY' and j['orders_enabled'] is False
assert j.get('rest_ok') is True and j.get('ws_session_connected') is True,j
a=j.get('active_subscription') or {}; assert len(a.get('KRX') or [])>0 and len(a.get('NXT') or [])>0,j
ages=j.get('ws_packet_age_ms_by_venue') or {}
kst=datetime.timezone(datetime.timedelta(hours=9)); now=datetime.datetime.now(kst)
overlap=now.weekday()<5 and datetime.time(9,5) <= now.time() <= datetime.time(15,20)
if overlap:
    assert ages.get('KRX') is not None and ages['KRX'] <= 30000,('KRX REAL packet stale',ages,j)
    assert ages.get('NXT') is not None and ages['NXT'] <= 30000,('NXT REAL packet stale',ages,j)
else:
    open_window=now.weekday()<5 and datetime.time(8,0) <= now.time() <= datetime.time(20,0)
    if open_window: assert any(v is not None and v<=30000 for v in ages.values()),('no recent REAL packet',ages,j)
print('LIVE_DATA_TRANSPORT_SAMPLE_PASS overlap='+str(overlap)+' ages='+str(ages))
PYREADY
    then stable=$((stable+1)); else stable=0; fi
    if [ "$stable" -ge 3 ]; then ready=1; break; fi
  fi
  running "$LIVE" || { docker logs --tail 200 "$LIVE"||true; die "live stopped"; }; sleep 2
done
[ "$ready" -eq 1 ] || { cat "$RUN_DIR/live-health.json" 2>/dev/null||true; docker logs --tail 220 "$LIVE"||true; die "live single-websocket transport readiness failed"; }
log "LIVE_DATA_TRANSPORT_PASS stable_samples=$stable single_ws=true multiplex=KRX_NXT"
curl -fsS --max-time 5 "$LURL/api/reader/$READER_TOKEN/raw/rankings?venue=KRX" >"$RUN_DIR/krx-rankings.json"
python3 - "$RUN_DIR/krx-rankings.json" <<'PYRANK'
import json,sys
j=json.load(open(sys.argv[1])); assert j['mode']=='RAW_MARKET_DATA_ONLY' and j['venue']=='KRX' and j['krx_nxt_mixed'] is False,j
print('KRX_SEPARATION_CONTRACT_PASS')
PYRANK

log "[8/10] Caddy stable-alias route"
if exists "$CADDY"; then
  docker exec "$CADDY" sh -c 'if command -v wget >/dev/null 2>&1; then wget -q -T 8 -O - http://pulse-edge:8000/health; elif command -v curl >/dev/null 2>&1; then curl -fsS --max-time 8 http://pulse-edge:8000/health; else busybox wget -q -T 8 -O - http://pulse-edge:8000/health; fi' >"$RUN_DIR/caddy-health.json" || die "Caddy cannot reach pulse-edge:8000"
  python3 - "$RUN_DIR/caddy-health.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); assert j['release']=='KIWOOM_RAW_MARKET_GATEWAY_1.1.2' and j['mode']=='RAW_MARKET_DATA_ONLY',j
print('CADDY_ALIAS_PASS')
PY
fi

log "[9/10] EXTERNAL HTTPS HARD GATE: public health + dedicated reader; legacy public raw must stay closed"
case "$PUB" in https://*) ;; *) die "KIWOOM_RAW_PUBLIC_URL must be https://... for external reader hard gate";; esac
[ "$REQUIRE_PUBLIC" = true ] || die "KIWOOM_RAW_REQUIRE_PUBLIC must remain true for certified deployment"
PUB="${PUB%/}"
READER_BASE="$PUB/api/reader/$READER_TOKEN/raw"
public=0
hcode=""; scode=""; legacy=""; badreader=""
for i in $(seq 1 12); do
  hcode="$(curl -sS -o "$RUN_DIR/public-health.json" -w '%{http_code}' --max-time 8 "$PUB/health" 2>/dev/null || true)"
  scode="$(curl -sS -o "$RUN_DIR/reader-snapshot.json" -w '%{http_code}' --max-time 8 "$READER_BASE/snapshot?limit=5" 2>/dev/null || true)"
  legacy="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$PUB/api/public/raw/health" 2>/dev/null || true)"
  badreader="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$PUB/api/reader/invalid-reader-token/raw/health" 2>/dev/null || true)"
  if [ "$hcode" = 200 ] && [ "$scode" = 200 ] && [ "$legacy" = 404 ] && [ "$badreader" = 404 ]; then public=1; break; fi
  sleep 2
done
[ "$public" -eq 1 ] || die "EXTERNAL_HTTPS_HARD_GATE failed: health=${hcode:-none} reader=${scode:-none} legacy=${legacy:-none} badreader=${badreader:-none}"
curl -fsS --max-time 8 "$READER_BASE/snapshot?venue=KRX&limit=5" >"$RUN_DIR/reader-krx.json"
curl -fsS --max-time 8 "$READER_BASE/snapshot?venue=NXT&limit=5" >"$RUN_DIR/reader-nxt.json"
python3 - "$RUN_DIR/public-health.json" "$RUN_DIR/reader-snapshot.json" "$RUN_DIR/reader-krx.json" "$RUN_DIR/reader-nxt.json" <<'PYHARD'
import json,sys,time,datetime
h,s,k,n=[json.load(open(x)) for x in sys.argv[1:5]]
for name,j in [('health',h),('snapshot',s),('krx',k),('nxt',n)]:
    assert j.get('ok') is True,(name,j)
    assert j.get('release')=='KIWOOM_RAW_MARKET_GATEWAY_1.1.2',(name,j)
    assert j.get('mode')=='RAW_MARKET_DATA_ONLY',(name,j)
    assert j.get('decision_engine')=='NONE',(name,j)
    assert j.get('orders_enabled') is False,(name,j)
    assert j.get('account_data_exposed') is False,(name,j)
    assert j.get('krx_nxt_mixed') is False,(name,j)
    t=float(j.get('server_time_epoch') or 0); assert t and abs(time.time()-t)<30,(name,'stale external response',t)
assert s.get('reader_scope')=='RAW_MARKET_DATA_ONLY' and isinstance(s.get('rows'),list),s
assert k.get('venue')=='KRX' and n.get('venue')=='NXT',(k,n)
kst=datetime.timezone(datetime.timedelta(hours=9)); now=datetime.datetime.now(kst)
overlap=now.weekday()<5 and datetime.time(9,5) <= now.time() <= datetime.time(15,20)
if overlap:
    assert len(k.get('rows') or [])>0,('KRX external rows=0',k)
    assert len(n.get('rows') or [])>0,('NXT external rows=0',n)
    assert any(r.get('data_status')=='LIVE' for r in k['rows']),('KRX no LIVE rows',k)
    assert any(r.get('data_status')=='LIVE' for r in n['rows']),('NXT no LIVE rows',n)
print('EXTERNAL_DEDICATED_READER_HARD_GATE_PASS total='+str(len(s.get('rows') or []))+' krx='+str(len(k.get('rows') or []))+' nxt='+str(len(n.get('rows') or []))+' overlap='+str(overlap))
PYHARD
printf '%s\n' "$READER_BASE" > "$BASE/reader.url"
chmod 600 "$BASE/reader.url"
log "READER_URL_SAVED=$BASE/reader.url (root-only; token not printed in deploy log)"

log "[10/10] Short stability/resource guard"
for i in $(seq 1 12); do
  curl -fsS --max-time 4 "$LURL/api/reader/$READER_TOKEN/raw/health" >"$RUN_DIR/stability-health.json" || die "health lost during warmup"
  python3 - "$RUN_DIR/stability-health.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); assert j.get('ws_session_connected') is True,j
ages=j.get('ws_packet_age_ms_by_venue') or {}; assert any(v is not None and v<=30000 for v in ages.values()),j
PY
  running "$LIVE" || die "live container stopped during warmup"
  sleep 5
done
CLOSES="$(docker logs "$LIVE" 2>&1 | grep -c 'remote clean close' || true)"
[ "$CLOSES" -le 1 ] || die "websocket close/reconnect loop detected count=$CLOSES"
MEM="$(docker stats --no-stream --format '{{.MemUsage}}' "$LIVE" 2>/dev/null||true)"; CPU="$(docker stats --no-stream --format '{{.CPUPerc}}' "$LIVE" 2>/dev/null||true)"
log "STABILITY_PASS cpu=$CPU memory=$MEM shared_ws_close_count=$CLOSES"
log "DEPLOY_PASS release=$RELEASE live=$LIVE old_backup=${OLD:-none}"
log "PUBLIC_HEALTH=$PUB/health"
log "DEDICATED_READER_URL_FILE=$BASE/reader.url"
log "LEGACY_PUBLIC_RAW=DISABLED_404"
SUCCESS=1
trap - EXIT
exit 0
