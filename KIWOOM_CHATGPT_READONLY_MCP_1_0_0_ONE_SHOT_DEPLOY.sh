#!/usr/bin/env bash
set -Eeuo pipefail

VERSION="1.0.0"
SRC="KIWOOM_CHATGPT_READONLY_MCP_1_0_0_SOURCE.tar.gz"
DOCKERFILE="Dockerfile.KIWOOM_CHATGPT_READONLY_MCP_1_0_0"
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

[[ -f "$SRC" ]] || die "Missing $SRC in current directory"
[[ -f "$DOCKERFILE" ]] || die "Missing $DOCKERFILE in current directory"
[[ -f "$CADDYFILE" ]] || die "Missing host Caddyfile: $CADDYFILE"

say "PRECHECK - EXISTING READERS"
docker inspect kiwoom-public-reader >/dev/null 2>&1 || die "kiwoom-public-reader not found"
docker inspect "$CADDY_CONTAINER" >/dev/null 2>&1 || die "kiwoom-caddy not found"
docker network inspect "$NETWORK" >/dev/null 2>&1 || die "Docker network $NETWORK not found"

STATUS_CODE="$(curl -ksS -o /tmp/kiwoom_pre_status.json -w '%{http_code}' \
  "https://${PRIMARY_HOST}/public/status" || true)"
[[ "$STATUS_CODE" == "200" ]] || die "Existing /public/status is not HTTP 200 (got $STATUS_CODE)"
echo "Existing public reader: HTTP 200"

say "UNPACK"
rm -rf "$WORK"
mkdir -p "$WORK"
tar -xzf "$SRC" -C "$WORK"
test -f "$WORK/server.py"
test -f "$WORK/requirements.txt"
python3 -m py_compile "$WORK/server.py"
echo "Python syntax: OK"

say "BUILD"
cp "$DOCKERFILE" "$WORK/Dockerfile"
docker build --pull -t "$IMAGE" "$WORK"

say "START READ-ONLY MCP"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
docker run -d \
  --name "$CONTAINER" \
  --restart unless-stopped \
  --network "$NETWORK" \
  -e BACKEND_URL="http://kiwoom-public-reader:8080" \
  -e HTTP_TIMEOUT="8" \
  "$IMAGE" >/dev/null

sleep 4
docker ps --filter "name=^/${CONTAINER}$" --format 'MCP={{.Names}} STATUS={{.Status}}'
docker logs --tail 30 "$CONTAINER" || true

say "BACKUP CADDY SOURCE"
BACKUP="${CADDYFILE}.backup.mcp.$(date +%Y%m%d_%H%M%S)"
sudo cp "$CADDYFILE" "$BACKUP"
echo "Backup: $BACKUP"

say "PATCH PRIMARY CADDY SITE WITH /mcp"
python3 - "$CADDYFILE" "$PRIMARY_HOST" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
host = sys.argv[2]
s = path.read_text()

if "reverse_proxy kiwoom-chatgpt-readonly-mcp:8090" in s:
    print("Primary /mcp route already present")
    raise SystemExit(0)

anchor = "    handle /public/* {"
idx = s.find(anchor)
if idx < 0:
    raise SystemExit("Could not find existing public handle; refusing unsafe patch")

block = """    handle /mcp* {
        reverse_proxy kiwoom-chatgpt-readonly-mcp:8090
    }

"""
s = s[:idx] + block + s[idx:]
path.write_text(s)
print("Primary /mcp route inserted")
PY

say "ADD ALTERNATE STANDARD-HTTPS HOST FOR CHATGPT WEB FALLBACK"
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

say "VERIFY REST READ-ONLY PATHS"
for u in \
  "https://${PRIMARY_HOST}/public/status" \
  "https://${PRIMARY_HOST}/public/universe/KRX?limit=2" \
  "https://${PRIMARY_HOST}/public/universe/NXT?limit=2"
do
  code="$(curl -ksS -o /tmp/verify.json -w '%{http_code}' "$u" || true)"
  echo "$code  $u"
  [[ "$code" == "200" ]] || die "REST verification failed: $u"
done

say "VERIFY MCP INITIALIZE"
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"pulse-deploy-check","version":"1.0"}}}'

MCP_HTTP="$(curl -ksS \
  -D /tmp/mcp_headers \
  -o /tmp/mcp_body \
  -w '%{http_code}' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  --data "$INIT" \
  "https://${PRIMARY_HOST}/mcp" || true)"

echo "MCP_HTTP=$MCP_HTTP"
head -c 1200 /tmp/mcp_body || true
echo
[[ "$MCP_HTTP" == "200" ]] || die "MCP initialize did not return HTTP 200"

say "VERIFY ALTERNATE HOST"
ALT_HTTP="$(curl -ksS -o /tmp/alt_status -w '%{http_code}' \
  "https://${ALT_HOST}/public/status" || true)"
echo "ALT_HTTPS_STATUS=$ALT_HTTP"
if [[ "$ALT_HTTP" == "200" ]]; then
  head -c 500 /tmp/alt_status; echo
else
  echo "Alternate sslip.io host is optional; primary MCP is already deployed."
fi

say "DONE"
echo "Primary MCP endpoint : https://${PRIMARY_HOST}/mcp"
echo "Primary REST status  : https://${PRIMARY_HOST}/public/status"
echo "Alternate REST       : https://${ALT_HOST}/public/status"
echo
echo "READ-ONLY TOOLS:"
echo "  - get_status"
echo "  - get_universe(venue, limit)"
echo "  - get_stock(venue, code)"
echo "  - get_market_snapshot(limit)"
echo
echo "No account, balance, order, credential, or arbitrary-TR tool is exposed."
echo
echo "IMPORTANT: keep TCP 18080 open only until end-to-end verification is complete."
