#!/usr/bin/env bash
# ============================================================
# esim-node 入口脚本
# 启动时: 生成/复用 UUID、reality 密钥、自签证书
#        -> 渲染 sing-box config.json (vless-reality + hysteria2)
#        -> 渲染 nginx.conf (TCP 443 按 SNI 分流: reality / 订阅 HTTP)
#        -> 输出节点链接与订阅 -> 启动 nginx + sing-box
#
# 端口模型:
#   TCP ${LISTEN_PORT} -> nginx ssl_preread
#        ├─ 无 SNI / 明文 HTTP      -> 127.0.0.1:8080  (GET ${SUB_PATH} 返回 base64 订阅)
#        └─ 带 SNI (a-trust.at 等)  -> 127.0.0.1:${REALITY_PORT} sing-box vless-reality
#   UDP ${HY2_PORT}    -> sing-box hysteria2
# ============================================================
set -euo pipefail

DOMAIN="${DOMAIN:-a-trust.at}"          # 免流白名单域名: TLS SNI / 证书 CN / hy2 伪装站
NODE_NAME="${NODE_NAME:-esim}"          # 节点链接 # 后面的备注名(建议 ASCII)
STATE_DIR="${STATE_DIR:-/etc/sing-box}" # 持久化目录
SERVER_IP="${SERVER_IP:-}"              # 留空则自动探测本机公网 IPv4
LISTEN_PORT="${LISTEN_PORT:-443}"       # 容器内 nginx TCP 监听端口 (reality + 订阅)
PUBLIC_PORT="${PUBLIC_PORT:-$LISTEN_PORT}" # 对外显示的 TCP 端口 (平台映射外部端口 != 容器端口时用)
SUB_PATH="${SUB_PATH:-/sub}"            # 订阅路径, 如 /sub
REALITY_PORT="${REALITY_PORT:-9443}"    # sing-box reality 内部端口 (只听 127.0.0.1)
HY2_PORT="${HY2_PORT:-443}"             # 容器内 UDP 监听端口 (hysteria2)
HY2_PUBLIC_PORT="${HY2_PUBLIC_PORT:-$HY2_PORT}" # 对外显示的 UDP 端口 (平台映射外部端口 != 容器端口时用)
LISTEN="${LISTEN:-::}"                  # hysteria2 监听地址; VPS 禁用 IPv6 时设为 0.0.0.0
SB_BIN="${SB_BIN:-/usr/local/bin/sing-box}"
SB_DRY_RUN="${SB_DRY_RUN:-0}"           # 1 = 只生成配置和链接, 不启动进程(调试用)

# 可选: 用环境变量固定身份 (不能挂 volume 的平台用, 重启后节点不变)
UUID="${UUID:-}"                             # 固定 UUID
REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY:-}" # 固定 reality 私钥(base64url), 公钥自动推导
REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY:-}"   # 可选: 手动指定公钥
SHORT_ID="${SHORT_ID:-}"                     # 固定 short_id(hex); 不填且用环境变量固定身份时默认空
HY2_CERT_B64="${HY2_CERT_B64:-}"             # 可选: 固定 hy2 自签证书(base64), 需和 HY2_KEY_B64 一起给
HY2_KEY_B64="${HY2_KEY_B64:-}"               # 可选: 固定 hy2 私钥(base64)

log() { printf '[esim-node] %s\n' "$*"; }

case "$SUB_PATH" in
  /*) ;;
  *) SUB_PATH="/${SUB_PATH}" ;;
esac

mkdir -p "$STATE_DIR"

# ---------- 1. 身份状态 ----------
# 优先级: 环境变量 > 持久化目录里的文件 > 首次随机生成
# 不能挂 volume 时, 把 UUID / REALITY_PRIVATE_KEY / SHORT_ID / HY2_CERT_B64+HY2_KEY_B64
# 写进环境变量, 每次重启生成的链接就完全一致
ENV_IDENTITY=0
if [[ -n "$UUID" || -n "$REALITY_PRIVATE_KEY" ]]; then ENV_IDENTITY=1; fi
log "identity source: uuid=$([[ -n "$UUID" ]] && echo env || echo auto) reality=$([[ -n "$REALITY_PRIVATE_KEY" ]] && echo env || echo auto) short_id=$([[ -n "$SHORT_ID" ]] && echo env || echo auto) hy2_cert=$([[ -n "$HY2_CERT_B64" ]] && echo env || echo auto)"

if [[ -n "$UUID" ]]; then
  : # 用环境变量
elif [[ -s "$STATE_DIR/uuid" ]]; then
  UUID="$(tr -d '\r\n' < "$STATE_DIR/uuid")"
else
  UUID="$("$SB_BIN" generate uuid | tr -d '\r\n')"
  printf '%s\n' "$UUID" > "$STATE_DIR/uuid"
fi

# 从 reality 私钥推导公钥 (X25519 PKCS8 -> SPKI), 这样只需要给 REALITY_PRIVATE_KEY
derive_reality_pub() {
  local priv="$1" b64 der
  b64="$(printf '%s' "$priv" | tr '_-' '/+')"
  while [ $(( ${#b64} % 4 )) -ne 0 ]; do b64="${b64}="; done
  der="/tmp/esim-reality-priv.der"
  { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'; printf '%s' "$b64" | base64 -d; } > "$der"
  openssl pkey -inform DER -in "$der" -pubout -outform DER 2>/dev/null \
    | tail -c 32 | base64 | tr '+/' '-_' | tr -d '=\r\n'
  rm -f "$der"
}

if [[ -n "$REALITY_PRIVATE_KEY" ]]; then
  REALITY_PRIV="$REALITY_PRIVATE_KEY"
  if [[ -n "$REALITY_PUBLIC_KEY" ]]; then
    REALITY_PUB="$REALITY_PUBLIC_KEY"
  else
    REALITY_PUB="$(derive_reality_pub "$REALITY_PRIV")"
  fi
elif [[ -s "$STATE_DIR/reality.key" && -s "$STATE_DIR/reality.pub" ]]; then
  REALITY_PRIV="$(tr -d '\r\n' < "$STATE_DIR/reality.key")"
  REALITY_PUB="$(tr -d '\r\n' < "$STATE_DIR/reality.pub")"
else
  kp="$("$SB_BIN" generate reality-keypair)"
  REALITY_PRIV="$(printf '%s\n' "$kp" | awk -F': ' '/^PrivateKey:/{print $2}' | tr -d '\r\n')"
  REALITY_PUB="$(printf '%s\n' "$kp" | awk -F': ' '/^PublicKey:/{print $2}' | tr -d '\r\n')"
  printf '%s\n' "$REALITY_PRIV" > "$STATE_DIR/reality.key"
  printf '%s\n' "$REALITY_PUB" > "$STATE_DIR/reality.pub"
fi
if [[ -z "$REALITY_PRIV" || -z "$REALITY_PUB" ]]; then
  log "ERROR: reality 密钥无效 (检查 REALITY_PRIVATE_KEY / REALITY_PUBLIC_KEY)"
  exit 1
fi

if [[ -n "$SHORT_ID" ]]; then
  : # 用环境变量
elif [[ -s "$STATE_DIR/short_id" ]]; then
  SHORT_ID="$(tr -d '\r\n' < "$STATE_DIR/short_id")"
elif [[ "$ENV_IDENTITY" == "1" ]]; then
  SHORT_ID=""   # 环境变量固定身份 + 无卷: 默认空 short_id, 保证链接不变
else
  SHORT_ID="$(openssl rand -hex 4)"
  printf '%s\n' "$SHORT_ID" > "$STATE_DIR/short_id"
fi

# 自签证书(CN=DOMAIN)。所有协议都靠 insecure/跳过校验 + 证书指纹, 不需要真证书
if [[ -n "$HY2_CERT_B64" && -n "$HY2_KEY_B64" ]]; then
  printf '%s' "$HY2_CERT_B64" | base64 -d > "$STATE_DIR/cert.pem"
  printf '%s' "$HY2_KEY_B64"  | base64 -d > "$STATE_DIR/key.pem"
elif [[ ! -s "$STATE_DIR/cert.pem" || ! -s "$STATE_DIR/key.pem" ]]; then
  openssl ecparam -genkey -name prime256v1 -out "$STATE_DIR/key.pem" 2>/dev/null
  openssl req -new -x509 -days 3650 -key "$STATE_DIR/key.pem" -out "$STATE_DIR/cert.pem" \
    -subj "/CN=${DOMAIN}" 2>/dev/null
fi
FINGERPRINT="$(openssl x509 -noout -fingerprint -sha256 -in "$STATE_DIR/cert.pem" \
  | cut -d'=' -f2 | tr -d '\r\n' | sed 's/:/%3A/g')"

# ---------- 2. 探测公网 IP(每次启动都做, 换 IP 后重启即可更新链接) ----------
detect_ip() {
  local ip url
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ipv4.ip.sb"; do
    ip="$(curl -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}
if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP="$(detect_ip || true)"
fi
if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP="127.0.0.1"
  log "WARN: 公网 IP 探测失败, 链接里的 IP 先用 127.0.0.1, 请用 -e SERVER_IP=你的VPS_IP 指定"
fi

# ---------- 3. 渲染 sing-box 配置 ----------
CONFIG="$STATE_DIR/config.json"
cat > "$CONFIG" <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "127.0.0.1",
      "listen_port": ${REALITY_PORT},
      "users": [ { "uuid": "${UUID}", "flow": "xtls-rprx-vision" } ],
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "reality": {
          "enabled": true,
          "handshake": { "server": "${DOMAIN}", "server_port": 443 },
          "private_key": "${REALITY_PRIV}",
          "short_id": [ "${SHORT_ID}" ]
        }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "${LISTEN}",
      "listen_port": ${HY2_PORT},
      "users": [ { "password": "${UUID}" } ],
      "masquerade": "https://${DOMAIN}",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "alpn": [ "h3" ],
        "certificate_path": "${STATE_DIR}/cert.pem",
        "key_path": "${STATE_DIR}/key.pem"
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

"$SB_BIN" check -c "$CONFIG"

# ---------- 4. 渲染 nginx 配置 (443 TCP 分流) ----------
NGINX_CONF="$STATE_DIR/nginx.conf"
cat > "$NGINX_CONF" <<EOF
worker_processes auto;
pid /tmp/esim-nginx.pid;
error_log /dev/stderr warn;
include /etc/nginx/modules-enabled/*.conf;

events { worker_connections 1024; }

stream {
    # 无 SNI(明文 HTTP / 直接 IP 访问) -> 订阅 HTTP 服务; 其余 TLS(SNI=a-trust.at) -> reality
    map \$ssl_preread_server_name \$esim_backend {
        ""      127.0.0.1:8080;
        default 127.0.0.1:${REALITY_PORT};
    }
    server {
        listen ${LISTEN_PORT};
        ssl_preread on;
        proxy_pass \$esim_backend;
        proxy_connect_timeout 5s;
        proxy_timeout 3600s;
    }
}

http {
    access_log off;
    client_body_temp_path /tmp/esim-nginx-client;
    proxy_temp_path /tmp/esim-nginx-proxy;
    fastcgi_temp_path /tmp/esim-nginx-fastcgi;
    uwsgi_temp_path /tmp/esim-nginx-uwsgi;
    scgi_temp_path /tmp/esim-nginx-scgi;
    server {
        listen 127.0.0.1:8080;
        server_name _;
        location = ${SUB_PATH} { alias ${STATE_DIR}/sub.txt; default_type text/plain; }
        location = /sub.txt { alias ${STATE_DIR}/sub.txt; default_type text/plain; }
        location / { return 404; }
    }
}
EOF

# ---------- 5. 生成节点链接与订阅 ----------
VLESS_URL="vless://${UUID}@${SERVER_IP}:${PUBLIC_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DOMAIN}&fp=firefox&pbk=${REALITY_PUB}&sid=${SHORT_ID}&type=tcp&headerType=none#${NODE_NAME}-reality"
HY2_URL="hysteria2://${UUID}@${SERVER_IP}:${HY2_PUBLIC_PORT}/?sni=${DOMAIN}&insecure=1&pinSHA256=${FINGERPRINT}&alpn=h3&obfs=none#${NODE_NAME}-hy2"

cat > "$STATE_DIR/url.txt" <<EOF
${VLESS_URL}

${HY2_URL}
EOF
base64 -w0 "$STATE_DIR/url.txt" > "$STATE_DIR/sub.txt"

SUB_URL="http://${SERVER_IP}:${PUBLIC_PORT}${SUB_PATH}"

cat <<EOF

==================== esim-node 已就绪 ====================
免流域名(SNI) : ${DOMAIN}
服务器 IP     : ${SERVER_IP}
端口          : TCP ${PUBLIC_PORT} (reality + 订阅) | UDP ${HY2_PUBLIC_PORT} (hysteria2)   容器内监听: TCP ${LISTEN_PORT} / UDP ${HY2_PORT}
订阅地址      : ${SUB_URL}   (明文 HTTP, 返回 base64; 也可用 /sub.txt)
订阅文件      : ${STATE_DIR}/sub.txt

[reality]
${VLESS_URL}

[hy2]
${HY2_URL}
==========================================================
EOF

if [[ "$SB_DRY_RUN" == "1" ]]; then
  log "SB_DRY_RUN=1, 跳过启动 nginx / sing-box"
  exit 0
fi

# ---------- 6. 启动 nginx (TCP 443 分流) + sing-box (PID 1) ----------
log "启动 nginx: TCP ${LISTEN_PORT} -> SNI: reality(127.0.0.1:${REALITY_PORT}) / 其余: 订阅 HTTP(127.0.0.1:8080)"
nginx -c "$NGINX_CONF" -g "daemon off;" &
NGINX_PID=$!
sleep 0.5
if ! kill -0 "$NGINX_PID" 2>/dev/null; then
  log "ERROR: nginx 启动失败, 请检查上面的日志"
  exit 1
fi

log "启动 sing-box ..."
exec "$SB_BIN" run -c "$CONFIG"
