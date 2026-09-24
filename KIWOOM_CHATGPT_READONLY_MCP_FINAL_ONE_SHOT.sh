#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="1.0.1"
IMAGE="kiwoom-chatgpt-readonly-mcp:${VERSION}"
CONTAINER="kiwoom-chatgpt-readonly-mcp"
NETWORK="kiwoom-net"
CADDY_CONTAINER="kiwoom-caddy"
CADDYFILE="/home/ubuntu/kiwoom-caddy/Caddyfile"
WORK="/tmp/kiwoom-chatgpt-readonly-mcp-${VERSION}"
PRIMARY_HOST="3-38-25-20.nip.io"
ALT_HOST="3-38-25-20.sslip.io"

say(){ printf '\n=== %s ===\n' "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }

say "PRECHECK"
docker inspect kiwoom-public-reader >/dev/null 2>&1 || die "kiwoom-public-reader not found"
docker inspect "$CADDY_CONTAINER" >/dev/null 2>&1 || die "kiwoom-caddy not found"
docker network inspect "$NETWORK" >/dev/null 2>&1 || die "Docker network $NETWORK not found"
[[ -f "$CADDYFILE" ]] || die "Missing $CADDYFILE"

HTTP="$(curl -ksS -o /tmp/pre_status -w '%{http_code}' "https://${PRIMARY_HOST}/public/status" || true)"
[[ "$HTTP" == "200" ]] || die "/public/status is not HTTP 200 (got $HTTP)"
echo "Existing reader OK: HTTP 200"

say "CREATE MCP SOURCE"
rm -rf "$WORK"
mkdir -p "$WORK"

cat >"$WORK/server.py" <<'PY'
import os, re
from typing import Any
import httpx
from mcp.server.fastmcp import FastMCP

BACKEND = os.getenv("BACKEND_URL", "http://kiwoom-public-reader:8080").rstrip("/")
TIMEOUT = float(os.getenv("HTTP_TIMEOUT", "8"))

mcp = FastMCP(
    "Kiwoom ChatGPT Read-Only Market Data",
    instructions=(
        "Read-only Kiwoom market-data bridge. Use get_status first. "
        "KRX and NXT must remain separate. Never infer unavailable fields."
    ),
    host="0.0.0.0",
    port=8090,
    streamable_http_path="/mcp",
    stateless_http=True,
)

RO = {"readOnlyHint": True, "destructiveHint": False, "openWorldHint": False}
VENUES={"KRX","NXT"}
CODE_RE=re.compile(r"^[0-9A-Za-z._-]{1,20}$")

async def _get(path:str, params:dict|None=None)->Any:
    async with httpx.AsyncClient(timeout=TIMEOUT) as c:
        r=await c.get(f"{BACKEND}{path}", params=params)
        r.raise_for_status()
        return r.json()

def _venue(v:str)->str:
    v=str(v).upper().strip()
    if v not in VENUES: raise ValueError("venue must be KRX or NXT")
    return v

def _limit(n:int)->int:
    n=int(n)
    if not 1 <= n <= 100: raise ValueError("limit must be 1..100")
    return n

@mcp.tool(title="Get Kiwoom reader status", description="Read OAuth/REST health, freshness and universe counts.", annotations=RO)
async def get_status()->dict:
    return await _get("/public/status")

@mcp.tool(title="Get venue universe", description="Read one venue universe. KRX and NXT are separate.", annotations=RO)
async def get_universe(venue:str, limit:int=20)->dict:
    v=_venue(venue); lim=_limit(limit)
    return await _get(f"/public/universe/{v}", {"limit":lim})

@mcp.tool(title="Get one stock", description="Read one stock's raw market data from one venue.", annotations=RO)
async def get_stock(venue:str, code:str)->dict:
    v=_venue(venue); c=str(code).strip()
    if not CODE_RE.fullmatch(c): raise ValueError("invalid stock code")
    return await _get(f"/public/stock/{v}/{c}")

@mcp.tool(title="Get market snapshot", description="Read status plus KRX and NXT universes in one call.", annotations=RO)
async def get_market_snapshot(limit:int=5)->dict:
    lim=_limit(limit)
    return {
        "status": await _get("/public/status"),
        "KRX": await _get("/public/universe/KRX", {"limit":lim}),
        "NXT": await _get("/public/universe/NXT", {"limit":lim}),
    }

if __name__=="__main__":
    mcp.run(transport="streamable-http")
PY

cat >"$WORK/requirements.txt" <<'REQ'
mcp>=1.12,<2
httpx>=0.27,<1
REQ

cat >"$WORK/Dockerfile" <<'DOCKER'
FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY server.py .
RUN useradd --system --uid 10001 --create-home appuser
USER appuser
EXPOSE 8090
CMD ["python","/app/server.py"]
DOCKER

python3 -m py_compile "$WORK/server.py"
echo "Source syntax OK"

say "BUILD IMAGE"
docker build --pull -t "$IMAGE" "$WORK"

say "START MCP"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
docker run -d \
  --name "$CONTAINER" \
  --restart unless-stopped \
  --network "$NETWORK" \
  -e BACKEND_URL="http://kiwoom-public-reader:8080" \
  -e HTTP_TIMEOUT=8 \
  "$IMAGE" >/dev/null
sleep 4
docker ps --filter "name=^/${CONTAINER}$" --format 'MCP={{.Names}} STATUS={{.Status}}'
docker logs --tail 20 "$CONTAINER" || true

say "PATCH CADDY PERMANENT SOURCE"
BACKUP="${CADDYFILE}.backup.mcp.$(date +%Y%m%d_%H%M%S)"
sudo cp "$CADDYFILE" "$BACKUP"
echo "Backup: $BACKUP"

python3 - "$CADDYFILE" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=p.read_text()
if "reverse_proxy kiwoom-chatgpt-readonly-mcp:8090" not in s:
    anchor="    handle /public/* {"
    i=s.find(anchor)
    if i<0:
        raise SystemExit("Existing /public handle not found; refusing unsafe patch")
    block="""    handle /mcp* {
        reverse_proxy kiwoom-chatgpt-readonly-mcp:8090
    }

"""
    s=s[:i]+block+s[i:]
    p.write_text(s)
    print("Inserted /mcp route")
else:
    print("/mcp route already present")
PY

if ! grep -qF "${ALT_HOST} {" "$CADDYFILE"; then
sudo tee -a "$CADDYFILE" >/dev/null <<EOF

${ALT_HOST} {
    encode gzip
    handle /mcp* {
        reverse_proxy kiwoom-chatgpt-readonly-mcp:8090
    }
    handle /public/* {
        reverse_proxy kiwoom-public-reader:8080
    }
    respond "Not Found" 404
}
EOF
fi

say "VALIDATE CADDY"
docker run --rm \
  -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" \
  caddy:2-alpine \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

say "RESTART CADDY"
docker restart "$CADDY_CONTAINER" >/dev/null
sleep 7

say "VERIFY EXISTING REST"
for u in \
 "https://${PRIMARY_HOST}/public/status" \
 "https://${PRIMARY_HOST}/public/universe/KRX?limit=2" \
 "https://${PRIMARY_HOST}/public/universe/NXT?limit=2"
do
  c="$(curl -ksS -o /tmp/v.json -w '%{http_code}' "$u" || true)"
  echo "$c  $u"
  [[ "$c" == "200" ]] || die "REST verification failed: $u"
done

say "VERIFY MCP INITIALIZE"
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"deploy-check","version":"1.0"}}}'
MCP_HTTP="$(curl -ksS -o /tmp/mcp_body -w '%{http_code}' \
 -H 'Content-Type: application/json' \
 -H 'Accept: application/json, text/event-stream' \
 --data "$INIT" \
 "https://${PRIMARY_HOST}/mcp" || true)"
echo "MCP_HTTP=$MCP_HTTP"
head -c 1000 /tmp/mcp_body || true
echo
[[ "$MCP_HTTP" == "200" ]] || die "MCP initialize failed"

say "VERIFY ALTERNATE HOST"
ALT_HTTP="$(curl -ksS -o /tmp/alt -w '%{http_code}' "https://${ALT_HOST}/public/status" || true)"
echo "ALT_HTTPS_STATUS=$ALT_HTTP"
[[ "$ALT_HTTP" == "200" ]] && { head -c 500 /tmp/alt; echo; } || true

say "DONE"
echo "MCP: https://${PRIMARY_HOST}/mcp"
echo "ALT: https://${ALT_HOST}/public/status"
echo "TOOLS: get_status, get_universe, get_stock, get_market_snapshot"
echo "READ ONLY: no account/order/balance/credential/arbitrary-TR tools"
