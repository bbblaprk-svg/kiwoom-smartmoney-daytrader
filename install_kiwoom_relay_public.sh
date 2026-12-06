#!/usr/bin/env bash
# kiwoom-relay AWS installer  (read-only Kiwoom REST/WS collector + HTTPS API)
# Usage:  sudo bash install_kiwoom_relay_public.sh      install / upgrade in place
#         이 파일에는 비밀이 없습니다. 공개 URL 에서 curl 로 받아 실행해도 됩니다.
#         sudo bash install_kiwoom_relay_public.sh --check    only look around, change nothing
#         sudo bash install_kiwoom_relay_public.sh --uninstall [--purge-data]
#         sudo bash install_kiwoom_relay_public.sh --show-token   print RELAY_TOKEN again
# Options: --host NAME  --port N  --systemd  --docker  --no-caddy  --reuse-keys  --yes
set -Eeuo pipefail

REL="KIWOOM_RELAY_AWS_1.0.0"
PAYLOAD_SHA256='5e5f341d964c906b8f9c37f424e51dfd6929f855c550d04a6ce93ba0d85c7c7d'

NAME="kiwoom-relay"
ROOT="${KR_ROOT:-}"                                   # test prefix only; empty on the real server
TESTMODE="${KR_TEST:-0}"
APP_DIR="$ROOT/opt/kiwoom-relay"
ENV_FILE="$APP_DIR/relay.env"
DATA_DIR="$APP_DIR/data"
MANIFEST="$APP_DIR/install.manifest"
UNIT_FILE="$ROOT/etc/systemd/system/$NAME.service"
SVC_USER="kiwoomrelay"
IMAGE="kiwoom-relay:1.0.0-aws"
NET_DEFAULT="kiwoom-net"                              # same docker network as the existing reader / caddy
CADDY_CONTAINER="kiwoom-caddy"
CADDYFILE_DEFAULT="/home/ubuntu/kiwoom-caddy/Caddyfile"
HOST="${KR_HOST:-kiwoom-relay.3-38-25-20.sslip.io}"
ALLOWLISTED_IP="${KR_ALLOW_IP:-3.38.25.20}"
DOCKER_PORT=8095                                      # container-internal only (nothing published); 8000/8080/8090/8091 are used by the other scripts
SYSTEMD_PORT_START=18950

MODE_ACTION="install"; PURGE=0; WANT_RUNTIME=""; NO_CADDY=0; REUSE_KEYS=0; ASSUME_YES=0; PORT_ARG=""
TOKEN_NEW=0; RELAY_TOK=""
RUNTIME=""; CADDY_KIND="none"; CADDYFILE=""; CADDY_DEST="/etc/caddy/Caddyfile"; CADDY_NET=""; PORT=""
PYBIN=""; PYBIN_ANY=""; HAVE_DOCKER=0; DOCKER_CADDY=0; HAVE_SYSTEMD=0; CREATED_USER=0; CADDY_STATUS="not configured"
APPK=""; SECK=""; WORK=""
MARK_BEGIN="# >>> kiwoom-relay (managed by install_kiwoom_relay.sh) >>>"
MARK_END="# <<< kiwoom-relay <<<"

say()  { printf '\n=== %s ===\n' "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '  [주의] %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
in_test() { [[ "$TESTMODE" == "1" ]]; }
cleanup() { [[ -n "$WORK" && -d "$WORK" ]] && rm -rf "$WORK"; return 0; }
trap cleanup EXIT
trap 'echo "ERROR: line $LINENO: command failed (exit $?)" >&2' ERR

# ------------------------------------------------------------------ helpers
root_cmd() { if in_test; then return 0; else "$@"; fi; }          # chown/useradd/... are skipped in test mode

ask_yn() {  # ask_yn "question" default(Y|N) -> 0 yes / 1 no
  local q="$1" d="$2" a=""
  if [[ "$ASSUME_YES" == "1" ]] || ! { [[ -r /dev/tty ]] && [[ -w /dev/tty ]]; } 2>/dev/null; then
    [[ "$d" == "Y" ]]; return
  fi
  read -r -p "  $q [$d] " a </dev/tty || a=""
  a="${a:-$d}"; [[ "$a" =~ ^[Yy] ]]
}

valid_secret() { [[ -n "$1" && "$1" =~ ^[A-Za-z0-9._~+/=-]{8,200}$ ]]; }

read_secret() {  # read_secret VARNAME "prompt"  (no echo, from the terminal)
  local __v="$1" __p="$2" __x=""
  if { [[ -r /dev/tty ]] && [[ -w /dev/tty ]]; } 2>/dev/null; then
    read -r -s -p "  $__p: " __x </dev/tty || true; printf '\n' >/dev/tty
  else
    die "터미널(tty)이 없어서 키를 입력받을 수 없습니다. KIWOOM_APP_KEY / KIWOOM_SECRET_KEY 환경변수로 넘겨주세요."
  fi
  printf -v "$__v" '%s' "$__x"
}

env_get() {  # env_get FILE KEY -> value (never printed unless caller prints)
  local f="$1" k="$2"
  [[ -f "$f" ]] || return 0
  sed -nE "s/^${k}=(.*)$/\1/p" "$f" | head -1 | sed -E "s/^['\"]//; s/['\"]\$//"
}

port_free() { "$PYBIN_ANY" - "$1" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", int(sys.argv[1]))); s.close()
except OSError:
    sys.exit(1)
PY
}

pick_port() {
  local p="$1" i
  for ((i = 0; i < 300; i++)); do
    if port_free "$p"; then echo "$p"; return 0; fi
    p=$((p + 1))
  done
  return 1
}

manifest_get() { env_get "$MANIFEST" "$1"; }
manifest_write() {
  umask 077
  cat >"$MANIFEST" <<EOF
version=$REL
runtime=$RUNTIME
port=$PORT
host=$HOST
caddy_kind=$CADDY_KIND
caddyfile=$CADDYFILE
caddy_dest=$CADDY_DEST
created_user=$CREATED_USER
installed_at=$(date '+%Y-%m-%d %H:%M:%S %Z')
EOF
  chmod 600 "$MANIFEST"
}

# ------------------------------------------------------------------ detection
detect() {
  PYBIN_ANY="$(command -v python3 || true)"
  [[ -n "$PYBIN_ANY" ]] || die "python3 가 없습니다 (apt-get install -y python3)"
  HAVE_DOCKER=0
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then HAVE_DOCKER=1; fi
  DOCKER_CADDY=0
  if [[ "$HAVE_DOCKER" == "1" ]] && docker inspect "$CADDY_CONTAINER" >/dev/null 2>&1; then DOCKER_CADDY=1; fi
  HAVE_SYSTEMD=0
  if command -v systemctl >/dev/null 2>&1 && { [[ -d /run/systemd/system ]] || in_test; }; then HAVE_SYSTEMD=1; fi

  # runtime: the existing stack is docker + a docker Caddy (kiwoom-caddy), so docker is the default when that exists.
  # (a host-side systemd service cannot be reached from inside the Caddy container without touching it)
  if [[ -n "$WANT_RUNTIME" ]]; then RUNTIME="$WANT_RUNTIME"
  elif [[ "$DOCKER_CADDY" == "1" ]]; then RUNTIME="docker"
  elif [[ "$HAVE_SYSTEMD" == "1" ]]; then RUNTIME="systemd"
  elif [[ "$HAVE_DOCKER" == "1" ]]; then RUNTIME="docker"
  else die "systemd 도, docker 도 쓸 수 없습니다."; fi
  if [[ "$RUNTIME" == "docker" && "$HAVE_DOCKER" != "1" ]]; then die "docker 를 쓸 수 없습니다 (docker info 실패)."; fi
  if [[ "$RUNTIME" == "systemd" && "$HAVE_SYSTEMD" != "1" ]]; then die "systemd 를 쓸 수 없습니다."; fi

  CADDY_KIND="none"; CADDYFILE=""
  if [[ "$NO_CADDY" == "1" ]]; then CADDY_STATUS="skipped (--no-caddy)"; return 0; fi
  if [[ "$RUNTIME" == "docker" && "$DOCKER_CADDY" == "1" ]]; then
    CADDY_KIND="docker"
    CADDYFILE="${KR_CADDYFILE:-$CADDYFILE_DEFAULT}"
    local mounts src dst
    mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}' "$CADDY_CONTAINER" 2>/dev/null || true)"
    while IFS='|' read -r src dst; do
      [[ -n "$src" ]] || continue
      if [[ "$src" == "$CADDYFILE" ]]; then CADDY_DEST="$dst"; break; fi
      if [[ -f "$src/Caddyfile" && "$dst" == "/etc/caddy" && ! -f "$CADDYFILE" ]]; then CADDYFILE="$src/Caddyfile"; CADDY_DEST="$dst/Caddyfile"; break; fi
      if [[ "$CADDYFILE" == "$src/"* && "$dst" == "/etc/caddy" ]]; then CADDY_DEST="$dst${CADDYFILE#"$src"}"; break; fi
    done <<<"$mounts"
    local nets; nets="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$CADDY_CONTAINER" 2>/dev/null || true)"
    if [[ " $nets " == *" $NET_DEFAULT "* ]]; then
      CADDY_NET="$NET_DEFAULT"
    else
      CADDY_NET="$(tr -s ' ' '\n' <<<"$nets" | grep -vE '^(bridge|host|none)$|^$' | head -1 || true)"
    fi
    [[ -f "$CADDYFILE" ]] || { warn "Caddyfile 을 찾지 못했습니다 ($CADDYFILE) -> HTTPS 설정은 건너뜁니다"; CADDY_KIND="none"; }
    [[ -n "$CADDY_NET" ]] || { warn "kiwoom-caddy 가 붙어 있는 사용자 네트워크를 찾지 못했습니다 -> HTTPS 설정은 건너뜁니다"; CADDY_KIND="none"; }
  elif [[ "$RUNTIME" == "systemd" ]]; then
    local cf="${KR_CADDYFILE:-/etc/caddy/Caddyfile}"
    if command -v caddy >/dev/null 2>&1 && [[ -f "$cf" ]]; then CADDY_KIND="host"; CADDYFILE="$cf"; fi
    [[ "$DOCKER_CADDY" == "1" ]] && warn "docker Caddy(kiwoom-caddy)는 호스트 systemd 서비스에 접근할 수 없어 --systemd 에서는 건드리지 않습니다."
  fi
  if [[ "$CADDY_KIND" == "none" ]]; then CADDY_STATUS="not found"; fi
  return 0
}

# ------------------------------------------------------------------ keys + env file
gather_keys() {
  say "키움 인증키"
  local ek es
  ek="$(env_get "$ENV_FILE" KIWOOM_APP_KEY)"; es="$(env_get "$ENV_FILE" KIWOOM_SECRET_KEY)"
  if [[ -n "${KIWOOM_APP_KEY:-}" && -n "${KIWOOM_SECRET_KEY:-}" ]]; then
    APPK="$KIWOOM_APP_KEY"; SECK="$KIWOOM_SECRET_KEY"; info "환경변수로 받은 키를 사용합니다 (값은 출력하지 않음)"
  elif valid_secret "$ek" && valid_secret "$es" && ask_yn "이미 저장된 키가 있습니다. 그대로 쓸까요?" Y; then
    APPK="$ek"; SECK="$es"; info "기존 relay.env 의 키를 유지합니다"
  else
    local rk="" rs="" rf
    for rf in "$ROOT/opt/kiwoom-raw-reader/runtime.env" "$ROOT/opt/kiwoom-chatgpt-direct-reader/runtime.env"; do
      rk="$(env_get "$rf" KIWOOM_APPKEY)"; rs="$(env_get "$rf" KIWOOM_SECRETKEY)"
      if valid_secret "$rk" && valid_secret "$rs"; then break; fi; rk=""; rs=""
    done
    if [[ -n "$rk" ]] && { [[ "$REUSE_KEYS" == "1" ]] || ask_yn "기존 Reader 설정($rf)에 있는 키움 키를 복사해서 쓸까요? (값은 화면에 안 나옵니다)" N; }; then
      APPK="$rk"; SECK="$rs"; info "기존 Reader 의 키를 복사해 사용합니다"
    else
      info "입력해도 화면에 표시되지 않습니다."
      read_secret APPK "KIWOOM_APP_KEY (앱키)"
      read_secret SECK "KIWOOM_SECRET_KEY (시크릿키)"
    fi
    rk=""; rs=""
  fi
  unset KIWOOM_APP_KEY KIWOOM_SECRET_KEY 2>/dev/null || true
  valid_secret "$APPK" || die "앱키 형식이 이상합니다 (공백/따옴표/특수문자 불가, 8자 이상)."
  valid_secret "$SECK" || die "시크릿키 형식이 이상합니다."
  info "키 입력 확인: 앱키 ${#APPK}자, 시크릿키 ${#SECK}자 (내용은 표시하지 않음)"
}


generate_or_keep_token() {
  local existing
  existing="$(env_get "$ENV_FILE" RELAY_TOKEN)"
  if [[ ${#existing} -ge 16 && "$existing" =~ ^[A-Za-z0-9._~+/-]+$ ]]; then
    RELAY_TOK="$existing"
    TOKEN_NEW=0
    info "기존 RELAY_TOKEN 을 유지합니다 (다시 보려면: sudo bash $0 --show-token)"
    return 0
  fi
  RELAY_TOK=""
  if [[ -n "${PYBIN_ANY:-}" ]]; then
    RELAY_TOK="$("$PYBIN_ANY" -c 'import secrets; print(secrets.token_urlsafe(36))')" || RELAY_TOK=""
  fi
  if [[ ${#RELAY_TOK} -lt 16 ]] && command -v openssl >/dev/null 2>&1; then
    RELAY_TOK="$(openssl rand -hex 24)"
  fi
  [[ ${#RELAY_TOK} -ge 16 ]] || die "RELAY_TOKEN 생성 실패 (python3 또는 openssl 필요)"
  TOKEN_NEW=1
  info "새 RELAY_TOKEN 을 생성해 환경 파일에 저장합니다 (설치가 끝나면 한 번만 출력합니다)"
}

print_token_once() {
  printf '\n============================================================\n'
  printf 'RELAY_TOKEN (박스에 붙여넣기용): %s\n' "$1"
  printf '============================================================\n'
}

do_show_token() {
  [[ -f "$ENV_FILE" ]] || die "설치된 환경 파일이 없습니다: $ENV_FILE  (먼저 설치하세요)"
  local t; t="$(env_get "$ENV_FILE" RELAY_TOKEN)"
  [[ ${#t} -ge 16 ]] || die "RELAY_TOKEN 이 없거나 너무 짧습니다"
  print_token_once "$t"
  info "공개 URL: https://$HOST"
  info "박스에서:  export RELAY_URL=https://$HOST RELAY_TOKEN='<위에서 복사>'"
  info "         python3 /workspace/kiwoom-rt/relay_pull.py --once"
}

write_env() {
  local bind dd
  if [[ "$RUNTIME" == "docker" ]]; then bind="0.0.0.0"; dd="/data"; else bind="127.0.0.1"; dd="$DATA_DIR"; fi
  mkdir -p "$APP_DIR"; chmod 755 "$APP_DIR"
  umask 077
  KR_APPK="$APPK" KR_SECK="$SECK" KR_TOK="$RELAY_TOK" KR_PORT="$PORT" KR_BIND="$bind" KR_DD="$dd" \
    "$PYBIN_ANY" - "$ENV_FILE" <<'PY'
import os, sys
path = sys.argv[1]
managed = {"KIWOOM_APP_KEY": os.environ["KR_APPK"], "KIWOOM_SECRET_KEY": os.environ["KR_SECK"],
           "RELAY_TOKEN": os.environ["KR_TOK"], "PORT": os.environ["KR_PORT"],
           "BIND_HOST": os.environ["KR_BIND"], "DATA_DIR": os.environ["KR_DD"], "TZ": "Asia/Seoul"}
defaults = {"WATCHLIST": "066570,083450,005930,000660", "WS_TYPES": "0B,0w,0F",
            "HOLIDAYS": "20261225,20261231,20270101"}
old = []
if os.path.exists(path):
    old = [l.rstrip("\n") for l in open(path, encoding="utf-8")]
have = {l.split("=", 1)[0] for l in old if "=" in l and not l.lstrip().startswith("#")}
out = [l for l in old if l.lstrip().startswith("#") or "=" not in l or l.split("=", 1)[0] not in managed]
for k, v in defaults.items():
    if k not in have:
        out.append("%s=%s" % (k, v))
for k, v in managed.items():
    out.append("%s=%s" % (k, v))
tmp = path + ".new"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
os.replace(tmp, path)
os.chmod(path, 0o600)
PY
  root_cmd chown root:root "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  info "환경 파일: $ENV_FILE (권한 600, root 소유; 키/토큰은 출력하지 않음)"
}

# ------------------------------------------------------------------ payload
emit_payload() {
cat <<'__KR_PAYLOAD__'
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
__KR_PAYLOAD__
}

unpack_payload() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/kiwoom-relay-inst.XXXXXX")"
  emit_payload | tr -d ' \r' | base64 -d >"$WORK/payload.tar.gz" 2>/dev/null || die "내장 파일 해독 실패 — 스크립트가 붙여넣기 중 잘렸을 수 있습니다. 다시 붙여넣어 주세요."
  local got; got="$(sha256sum "$WORK/payload.tar.gz" | awk '{print $1}')"
  [[ "$got" == "$PAYLOAD_SHA256" ]] || die "내장 파일 체크섬 불일치 (붙여넣기 중 손상?)."
  "$PYBIN_ANY" - "$WORK/payload.tar.gz" "$WORK/src" <<'PY'
import sys, tarfile, os
src, out = sys.argv[1:3]
os.makedirs(out)
with tarfile.open(src) as t:
    for m in t.getmembers():
        n = m.name
        if n.startswith("/") or ".." in n.split("/") or not (m.isfile() or m.isdir()):
            raise SystemExit("unsafe path in payload: %r" % n)
    try:
        t.extractall(out, filter="data")
    except TypeError:
        t.extractall(out)
PY
  [[ -f "$WORK/src/relay/main.py" ]] || die "payload 에 relay/main.py 가 없습니다."
  info "내장 코드 해독·체크섬 OK ($(find "$WORK/src" -type f | wc -l)개 파일)"
}

# ------------------------------------------------------------------ runtimes
find_python() {
  local c
  for c in python3.13 python3.12 python3.11 python3.10 python3; do
    command -v "$c" >/dev/null 2>&1 || continue
    if "$c" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then PYBIN="$(command -v "$c")"; return 0; fi
  done
  if command -v apt-get >/dev/null 2>&1 && ! in_test; then
    info "python3(>=3.10) 이 없어서 apt 로 설치합니다"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 python3-venv
    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then PYBIN="$(command -v python3)"; return 0; fi
  fi
  return 1
}

install_systemd() {
  say "systemd + venv 설치 (docker 사용 안 함)"
  find_python || die "python>=3.10 을 찾지 못했습니다. (Ubuntu 22.04+ 는 기본 3.10) 대신 --docker 로 실행해 보세요."
  info "python: $PYBIN ($("$PYBIN" -V 2>&1))"
  mkdir -p "$APP_DIR" "$DATA_DIR"
  if ! id "$SVC_USER" >/dev/null 2>&1; then
    root_cmd useradd --system --no-create-home --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$SVC_USER"
    CREATED_USER=1; info "시스템 사용자 생성: $SVC_USER"
  elif [[ "$(manifest_get created_user)" == "1" ]]; then CREATED_USER=1; fi

  # code (atomic swap, keep the old copy for one run)
  rm -rf "$APP_DIR/app.new" "$APP_DIR/app.prev"
  cp -a "$WORK/src" "$APP_DIR/app.new"
  [[ -d "$APP_DIR/app" ]] && mv "$APP_DIR/app" "$APP_DIR/app.prev"
  mv "$APP_DIR/app.new" "$APP_DIR/app"

  if [[ ! -x "$APP_DIR/venv/bin/python" ]]; then
    if ! "$PYBIN" -m venv "$APP_DIR/venv" 2>/dev/null; then
      if command -v apt-get >/dev/null 2>&1 && ! in_test; then
        info "python3-venv 설치"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-venv "python$("$PYBIN" -c 'import sys;print("%d.%d"%sys.version_info[:2])')-venv" 2>/dev/null \
          || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-venv
        rm -rf "$APP_DIR/venv"; "$PYBIN" -m venv "$APP_DIR/venv"
      else die "venv 생성 실패 (python3-venv 필요)"; fi
    fi
  fi
  "$APP_DIR/venv/bin/pip" install -q --disable-pip-version-check -r "$APP_DIR/app/requirements.txt"
  info "venv 의존성 설치 OK"
  ( cd "$APP_DIR/app" && "$APP_DIR/venv/bin/python" -m unittest tests.test_guard 2>&1 | tail -3 ) || die "읽기 전용 가드 테스트 실패"
  rm -rf "$APP_DIR/app/tests"
  root_cmd chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
  chmod 700 "$DATA_DIR"
  root_cmd chown -R root:root "$APP_DIR/app" "$APP_DIR/venv"

  if [[ -f "$UNIT_FILE" ]] && ! grep -q 'managed-by: install_kiwoom_relay.sh' "$UNIT_FILE"; then
    die "$UNIT_FILE 이 이미 있고 이 설치 스크립트가 만든 것이 아닙니다. 건드리지 않고 중단합니다."
  fi
  mkdir -p "$(dirname "$UNIT_FILE")"
  cat >"$UNIT_FILE" <<EOF
# managed-by: install_kiwoom_relay.sh
[Unit]
Description=Kiwoom read-only relay (kiwoom-relay)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
WorkingDirectory=$APP_DIR/app
EnvironmentFile=$ENV_FILE
Environment=PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
ExecStart=$APP_DIR/venv/bin/python -m relay.main
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DATA_DIR
MemoryMax=512M

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$UNIT_FILE"
  systemctl daemon-reload
  systemctl enable "$NAME.service" >/dev/null 2>&1 || true
  systemctl restart "$NAME.service"
  info "서비스 시작: $NAME.service (127.0.0.1:$PORT)"
}

install_docker() {
  say "docker 컨테이너 설치 (기존 kiwoom-* 컨테이너와 같은 방식)"
  local net="${CADDY_NET:-$NET_DEFAULT}"
  mkdir -p "$APP_DIR" "$DATA_DIR"
  rm -rf "$APP_DIR/src.new" "$APP_DIR/src.prev"
  cp -a "$WORK/src" "$APP_DIR/src.new"
  [[ -d "$APP_DIR/src" ]] && mv "$APP_DIR/src" "$APP_DIR/src.prev"
  mv "$APP_DIR/src.new" "$APP_DIR/src"
  # guard test with the host python (stdlib only) before building
  ( cd "$APP_DIR/src" && "$PYBIN_ANY" -m unittest tests.test_guard 2>&1 | tail -3 ) || die "읽기 전용 가드 테스트 실패"
  rm -rf "$APP_DIR/src/tests"
  root_cmd chown -R 10001 "$DATA_DIR"; chmod 700 "$DATA_DIR"

  if docker inspect "$NAME" >/dev/null 2>&1; then
    local lab; lab="$(docker inspect -f '{{index .Config.Labels "managed-by"}}' "$NAME" 2>/dev/null || true)"
    [[ "$lab" == "install_kiwoom_relay" ]] || die "컨테이너 '$NAME' 이 이미 있고 이 스크립트가 만든 것이 아닙니다. 건드리지 않고 중단합니다."
  fi
  docker network inspect "$net" >/dev/null 2>&1 || { docker network create "$net" >/dev/null; info "네트워크 생성: $net"; }
  info "이미지 빌드: $IMAGE"
  docker build -q --pull -t "$IMAGE" --label managed-by=install_kiwoom_relay "$APP_DIR/src" >/dev/null
  docker rm -f "$NAME" >/dev/null 2>&1 || true            # only our own container (label checked above)
  docker run -d --name "$NAME" --restart unless-stopped --network "$net" \
    --label managed-by=install_kiwoom_relay \
    --env-file "$ENV_FILE" -v "$DATA_DIR:/data" \
    --memory 512m --cpus 0.75 --log-opt max-size=10m --log-opt max-file=3 \
    "$IMAGE" >/dev/null
  info "컨테이너 시작: $NAME (네트워크 $net, 호스트 포트 게시 없음, 내부 포트 $PORT)"
}

# ------------------------------------------------------------------ talking to the relay (token never on a command line)
api_get() {  # api_get PATH [auth]
  local path="$1" auth="${2:-}"
  if [[ "$RUNTIME" == "docker" ]]; then
    docker exec -i "$NAME" python - "$path" "$auth" <<'PY'
import os, sys, urllib.request, urllib.error
path, auth = sys.argv[1], sys.argv[2]
req = urllib.request.Request("http://127.0.0.1:%s%s" % (os.environ["PORT"], path))
if auth:
    req.add_header("Authorization", "Bearer " + os.environ["RELAY_TOKEN"])
try:
    print(urllib.request.urlopen(req, timeout=40).read().decode())
except urllib.error.HTTPError as e:
    print(e.read().decode()); sys.exit(0)
PY
  else
    if [[ -n "$auth" ]]; then
      printf 'header = "Authorization: Bearer %s"\n' "$(env_get "$ENV_FILE" RELAY_TOKEN)" | curl -sS -m 40 -K - "http://127.0.0.1:$PORT$path"
    else
      curl -sS -m 10 "http://127.0.0.1:$PORT$path"
    fi
  fi
}

wait_health() {
  local i out
  for i in $(seq 1 40); do
    out="$(api_get /health 2>/dev/null || true)"
    if grep -Eq '"ok": *true' <<<"$out"; then printf '%s' "$out"; return 0; fi
    sleep 1
  done
  return 1
}

show_selftest() {
  local raw="$1"
  KR_R1="$APPK" KR_R2="$SECK" KR_ALLOW="$ALLOWLISTED_IP" "$PYBIN_ANY" -c '
import json, os, sys
raw = sys.stdin.read()
for k in ("KR_R1", "KR_R2"):
    v = os.environ.get(k)
    if v: raw = raw.replace(v, "***")
try: j = json.loads(raw)
except Exception: print("  selftest: 응답을 해석하지 못했습니다"); sys.exit(0)
err = str(j.get("error", ""))
print("  selftest: keys_configured=%s token_ok=%s rest_ok=%s outbound_ip=%s" % (j.get("keys_configured"), j.get("token_ok"), j.get("rest_ok"), j.get("outbound_ip")))
if j.get("rest_ok"):
    print("  RESULT: rest_ok  -> 키움 REST 정상 (이 서버 IP 등록됨)")
elif "8050" in err or "IP" in err:
    print("  RESULT: 8050 -> 이 서버의 아웃바운드 IP가 키움에 등록되어 있지 않습니다 (outbound_ip 를 등록하세요)")
else:
    print("  RESULT: 실패 -> %s" % err[:160])
ip = j.get("outbound_ip")
if ip and ip != os.environ.get("KR_ALLOW"):
    print("  [주의] outbound_ip(%s) 가 허용 IP(%s)와 다릅니다 -> 키움 IP 등록 확인 필요" % (ip, os.environ.get("KR_ALLOW")))
' <<<"$raw"
}

# ------------------------------------------------------------------ caddy (additive only)
block_text() {
  local upstream="$1"
  printf '%s\n%s {\n    encode gzip\n    reverse_proxy %s\n}\n%s\n' "$MARK_BEGIN" "$HOST" "$upstream" "$MARK_END"
}

caddy_edit() {  # caddy_edit add|remove FILE [upstream]   (edits IN PLACE: keeps the inode the container has mounted)
  KR_OP="$1" KR_HOSTNAME="$HOST" KR_UP="${3:-}" KR_B="$MARK_BEGIN" KR_E="$MARK_END" "$PYBIN_ANY" - "$2" <<'PY'
import os, re, sys
p = sys.argv[1]; op = os.environ["KR_OP"]; B = os.environ["KR_B"]; E = os.environ["KR_E"]
host = os.environ["KR_HOSTNAME"]; up = os.environ["KR_UP"]
s = open(p, encoding="utf-8").read()
pat = re.compile(r"\n?" + re.escape(B) + r".*?" + re.escape(E) + r"\n?", re.S)
has = pat.search(s) is not None
if op == "remove":
    if not has:
        print("NOCHANGE"); sys.exit(0)
    s = pat.sub("\n", s, count=1)
    open(p, "w", encoding="utf-8").write(s); print("REMOVED"); sys.exit(0)
block = "%s\n%s {\n    encode gzip\n    reverse_proxy %s\n}\n%s\n" % (B, host, up, E)
if has:
    cur = pat.search(s).group(0).strip("\n")
    if cur == block.strip("\n"):
        print("NOCHANGE"); sys.exit(0)
    s = pat.sub("\n" + block, s, count=1)
    open(p, "w", encoding="utf-8").write(s); print("REPLACED"); sys.exit(0)
if re.search(r"(?m)^\s*" + re.escape(host) + r"[\s,{]", s):
    print("HOSTEXISTS"); sys.exit(0)
if s and not s.endswith("\n"):
    s += "\n"
s += "\n" + block
open(p, "w", encoding="utf-8").write(s); print("ADDED")
PY
}

caddy_validate() {
  case "$CADDY_KIND" in
    docker)
      docker exec "$CADDY_CONTAINER" caddy validate --config "$CADDY_DEST" --adapter caddyfile >/dev/null 2>&1 \
        || docker run --rm -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 ;;
    host) caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 ;;
  esac
}

caddy_reload() {
  case "$CADDY_KIND" in
    docker)
      docker exec "$CADDY_CONTAINER" caddy reload --config "$CADDY_DEST" --adapter caddyfile >/dev/null 2>&1 \
        || { warn "caddy reload 실패 -> 기존 스크립트들처럼 컨테이너를 restart 합니다"; docker restart "$CADDY_CONTAINER" >/dev/null 2>&1; sleep 6; } ;;
    host) systemctl reload caddy >/dev/null 2>&1 || caddy reload --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 ;;
  esac
}

existing_site_code() { in_test && { echo 000; return 0; }; curl -ksS -m 8 -o /dev/null -w '%{http_code}' "https://3-38-25-20.nip.io/public/status" 2>/dev/null || echo 000; }

caddy_apply() {  # caddy_apply add|remove upstream
  local op="$1" up="${2:-}" bk res pre post
  [[ -f "$CADDYFILE" ]] || { CADDY_STATUS="Caddyfile 없음"; return 0; }
  bk="${CADDYFILE}.backup.kiwoom-relay.$(date +%Y%m%d_%H%M%S)"
  cp -p "$CADDYFILE" "$bk"
  info "Caddyfile 백업: $bk"
  pre="$(existing_site_code)"
  res="$(caddy_edit "$op" "$CADDYFILE" "$up")"
  case "$res" in
    NOCHANGE) info "Caddy: 변경 없음"; CADDY_STATUS="이미 설정됨"; rm -f "$bk"; return 0 ;;
    HOSTEXISTS) warn "Caddyfile 에 $HOST 사이트가 이미 있어서 건드리지 않았습니다."; CADDY_STATUS="호스트 중복 -> 수동 확인"; rm -f "$bk"; return 0 ;;
  esac
  info "Caddy 사이트 블록 $res (기존 블록은 수정하지 않음)"
  if ! caddy_validate; then
    cp -p "$bk" "$CADDYFILE"; warn "caddy validate 실패 -> 백업으로 되돌렸습니다."; CADDY_STATUS="실패(롤백됨)"; return 1
  fi
  caddy_reload || true
  post="$(existing_site_code)"
  if [[ "$pre" == "200" && "$post" != "200" ]]; then
    cp -p "$bk" "$CADDYFILE"; caddy_reload || true
    warn "기존 사이트(3-38-25-20.nip.io/public/status)가 $pre -> $post 로 바뀌어 롤백했습니다."; CADDY_STATUS="실패(롤백됨)"; return 1
  fi
  [[ "$op" == "add" ]] && CADDY_STATUS="설정됨 -> https://$HOST" || CADDY_STATUS="블록 제거됨"
  return 0
}

public_check() {
  [[ "$CADDY_KIND" == "none" || "$CADDY_STATUS" == 실패* ]] && return 0
  local i code="" tries="${KR_PUBLIC_TRIES:-12}"
  info "공개 HTTPS 확인 중 (인증서 발급에 최대 1분 걸릴 수 있음)..."
  for ((i = 1; i <= tries; i++)); do
    code="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "https://$HOST/health" 2>/dev/null || true)"
    [[ "$code" == "200" ]] && break
    sleep 5
  done
  if [[ "$code" == "200" ]]; then
    local c2; c2="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "https://$HOST/status" 2>/dev/null || true)"
    info "https://$HOST/health -> 200 OK ; 토큰 없는 /status -> $c2 (401 이면 정상)"
  else
    warn "https://$HOST/health 아직 응답 없음(코드 ${code:-없음}). DNS/인증서 발급 대기일 수 있습니다: 1~2분 뒤 다시 확인. 서비스 자체는 로컬에서 동작 중입니다."
  fi
}

# ------------------------------------------------------------------ actions
do_check() {
  say "점검만 (아무것도 바꾸지 않음)"
  detect
  info "runtime=$RUNTIME  docker=$HAVE_DOCKER  docker-caddy=$DOCKER_CADDY  systemd=$HAVE_SYSTEMD"
  info "caddy=$CADDY_KIND  Caddyfile=${CADDYFILE:-없음}  (컨테이너 안 경로: $CADDY_DEST, 네트워크: ${CADDY_NET:-없음})"
  info "host=$HOST  내부포트=$([[ "$RUNTIME" == docker ]] && echo "$DOCKER_PORT" || echo "자동선택($SYSTEMD_PORT_START~)")"
  [[ -f "$ENV_FILE" ]] && info "기존 설치 있음 ($ENV_FILE) -> 업그레이드로 동작" || info "기존 설치 없음"
}

do_install() {
  detect
  say "설치 계획  ($REL)"
  info "runtime=$RUNTIME  caddy=$CADDY_KIND  host=$HOST"
  if [[ -z "$PORT_ARG" ]]; then
    if [[ "$RUNTIME" == "docker" ]]; then PORT="$DOCKER_PORT"
    else
      local old; old="$(env_get "$ENV_FILE" PORT)"
      if [[ "$(manifest_get runtime)" == "systemd" && -n "$old" ]]; then PORT="$old"
      else PORT="$(pick_port "$SYSTEMD_PORT_START")" || die "빈 포트를 찾지 못했습니다."; fi
    fi
  else PORT="$PORT_ARG"; fi
  info "내부 포트=$PORT"
  local avail; avail="$(df -Pm "$(dirname "$APP_DIR")" 2>/dev/null | awk 'NR==2{print $4}')" || true
  [[ -n "${avail:-}" && "$avail" -lt 2048 ]] && warn "디스크 여유가 ${avail}MB 입니다 (데이터 최대 ~850MB 사용)."

  say "코드 해독"
  unpack_payload
  gather_keys
  generate_or_keep_token
  say "환경 파일"
  write_env
  if [[ "$RUNTIME" == "systemd" ]]; then install_systemd; else install_docker; fi
  manifest_write

  say "로컬 상태 확인"
  if ! wait_health >/dev/null; then
    if [[ "$RUNTIME" == "systemd" ]]; then journalctl -u "$NAME" -n 40 --no-pager 2>/dev/null | sed -E 's/(appkey|secret|token)[^ ]*/\1=***/Ig' >&2 || true
    else docker logs --tail 40 "$NAME" 2>&1 | sed -E 's/(appkey|secret|token)[^ ]*/\1=***/Ig' >&2 || true; fi
    die "릴레이가 40초 안에 시작하지 않았습니다 (위 로그 확인)."
  fi
  info "/health OK"

  if [[ "$CADDY_KIND" != "none" ]]; then
    say "HTTPS (Caddy, 추가만 함)"
    local up
    if [[ "$CADDY_KIND" == "docker" ]]; then up="$NAME:$PORT"; else up="127.0.0.1:$PORT"; fi
    caddy_apply add "$up" || true
    manifest_write
  else
    say "HTTPS"
    warn "Caddy 를 찾지 못했거나 건너뜀: 서비스는 로컬에서만 동작합니다."
    if [[ "$RUNTIME" == "systemd" ]]; then
      info "수동 설정 예: Caddyfile 에 아래 블록 추가 후 reload"
    else
      info "수동 설정 예: Caddyfile 에 아래 블록 추가 (Caddy 가 $NET_DEFAULT 네트워크에 있어야 함)"
    fi
    block_text "$([[ "$RUNTIME" == docker ]] && echo "$NAME:$PORT" || echo "127.0.0.1:$PORT")" | sed 's/^/      /'
  fi

  say "점검 결과"
  show_selftest "$(api_get /selftest auth 2>/dev/null || echo '{}')"
  public_check

  say "완료  $REL"
  info "runtime      : $RUNTIME"
  info "내부 주소     : $([[ "$RUNTIME" == docker ]] && echo "$NAME:$PORT (docker 네트워크 내부)" || echo "127.0.0.1:$PORT")"
  info "공개 URL      : $([[ "$CADDY_KIND" != none && "$CADDY_STATUS" != 실패* ]] && echo "https://$HOST" || echo "(없음 - Caddy 미설정/실패, 위 메시지 참고)")"
  info "Caddy        : $CADDY_STATUS"
  info "환경 파일     : $ENV_FILE (600)   데이터: $DATA_DIR"
  info "기존 서비스/컨테이너/Caddy 사이트 블록은 수정·삭제하지 않았습니다."
  info "로그 보기     : $([[ "$RUNTIME" == docker ]] && echo "docker logs --tail 50 $NAME" || echo "journalctl -u $NAME -n 50 --no-pager")"
  info "제거          : sudo bash $0 --uninstall   (수집 데이터까지 지우려면 --purge-data)"
  if [[ "$TOKEN_NEW" == "1" ]]; then
    print_token_once "$RELAY_TOK"
    info "위 값을 박스에 붙여넣으세요. 다시 보려면: sudo bash $0 --show-token"
  else
    info "RELAY_TOKEN 은 기존 값을 유지했습니다. 다시 보려면: sudo bash $0 --show-token"
  fi
}

do_uninstall() {
  say "제거 (이 스크립트가 만든 것만)"
  RUNTIME="$(manifest_get runtime)"; CADDY_KIND="$(manifest_get caddy_kind)"; CADDYFILE="$(manifest_get caddyfile)"
  CADDY_DEST="$(manifest_get caddy_dest)"; CADDY_DEST="${CADDY_DEST:-/etc/caddy/Caddyfile}"
  local h; h="$(manifest_get host)"; [[ -n "$h" ]] && HOST="$h"
  PYBIN_ANY="$(command -v python3 || true)"; [[ -n "$PYBIN_ANY" ]] || die "python3 가 없습니다"
  CREATED_USER="$(manifest_get created_user)"
  if [[ -z "$RUNTIME" ]]; then
    [[ -f "$UNIT_FILE" ]] && RUNTIME="systemd"
    command -v docker >/dev/null 2>&1 && docker inspect "$NAME" >/dev/null 2>&1 && RUNTIME="docker"
  fi
  [[ -n "$RUNTIME" || -d "$APP_DIR" ]] || { info "설치된 흔적이 없습니다."; return 0; }

  if [[ "$CADDY_KIND" != "none" && -n "$CADDYFILE" && -f "$CADDYFILE" ]] && grep -qF "$MARK_BEGIN" "$CADDYFILE"; then
    [[ "$CADDY_KIND" == "docker" ]] && ! docker inspect "$CADDY_CONTAINER" >/dev/null 2>&1 && CADDY_KIND="none"
    if [[ "$CADDY_KIND" != "none" ]]; then caddy_apply remove || warn "Caddy 블록 제거 실패(롤백됨) - 수동 확인 필요"; fi
  fi
  if [[ "$RUNTIME" == "systemd" || -f "$UNIT_FILE" ]]; then
    if [[ -f "$UNIT_FILE" ]] && grep -q 'managed-by: install_kiwoom_relay.sh' "$UNIT_FILE"; then
      systemctl stop "$NAME.service" 2>/dev/null || true
      systemctl disable "$NAME.service" >/dev/null 2>&1 || true
      rm -f "$UNIT_FILE"; systemctl daemon-reload 2>/dev/null || true; info "systemd 서비스 제거"
    fi
  fi
  if command -v docker >/dev/null 2>&1 && docker inspect "$NAME" >/dev/null 2>&1; then
    if [[ "$(docker inspect -f '{{index .Config.Labels "managed-by"}}' "$NAME" 2>/dev/null)" == "install_kiwoom_relay" ]]; then
      docker rm -f "$NAME" >/dev/null 2>&1 || true; docker rmi "$IMAGE" >/dev/null 2>&1 || true; info "컨테이너/이미지 제거"
    fi
  fi
  rm -rf "$APP_DIR/app" "$APP_DIR/app.new" "$APP_DIR/app.prev" "$APP_DIR/src" "$APP_DIR/src.new" "$APP_DIR/src.prev" "$APP_DIR/venv" "$ENV_FILE" "$MANIFEST"
  if [[ "$PURGE" == "1" ]]; then rm -rf "$APP_DIR"; info "데이터 포함 $APP_DIR 삭제"
  else rmdir "$APP_DIR" 2>/dev/null || info "수집 데이터는 남겨 둠: $DATA_DIR  (지우려면 --uninstall --purge-data)"; fi
  if [[ "$CREATED_USER" == "1" ]] && id "$SVC_USER" >/dev/null 2>&1; then root_cmd userdel "$SVC_USER" 2>/dev/null || true; info "사용자 $SVC_USER 삭제"; fi
  info "제거 완료. 기존 서비스/Caddy 사이트는 그대로입니다."
}

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --uninstall) MODE_ACTION="uninstall" ;;
      --check) MODE_ACTION="check" ;;
      --purge-data) PURGE=1 ;;
      --systemd) WANT_RUNTIME="systemd" ;;
      --docker) WANT_RUNTIME="docker" ;;
      --no-caddy) NO_CADDY=1 ;;
      --reuse-keys) REUSE_KEYS=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --show-token) MODE_ACTION="show-token" ;;
      --host) shift; HOST="${1:-}" ;;
      --port) shift; PORT_ARG="${1:-}" ;;
      -h|--help) sed -n '2,7p' "$0" 2>/dev/null || true; exit 0 ;;
      *) die "알 수 없는 옵션: $1" ;;
    esac
    shift
  done
  [[ "$HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "host 형식 오류: $HOST"
  [[ -z "$PORT_ARG" || "$PORT_ARG" =~ ^[0-9]{2,5}$ ]] || die "port 형식 오류"
  if [[ "$(id -u)" -ne 0 ]] && ! in_test; then die "root 권한이 필요합니다:  sudo bash $0 $*"; fi
  umask 022
  case "$MODE_ACTION" in
    check) do_check ;;
    uninstall) do_uninstall ;;
    show-token) do_show_token ;;
    install) do_install ;;
  esac
}

main "$@"
