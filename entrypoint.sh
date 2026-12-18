#!/usr/bin/env bash
# ============================================================
# esim-node 入口脚本
# 启动时: 生成/复用 UUID、reality 密钥、自签证书 -> 渲染 config.json
#        -> 输出节点链接与订阅 -> 前台运行 sing-box (PID 1)
# ============================================================
set -euo pipefail

DOMAIN="${DOMAIN:-a-trust.at}"          # 免流白名单域名: TLS SNI / 证书 CN / hy2 伪装站
NODE_NAME="${NODE_NAME:-esim}"          # 节点链接 # 后面的备注名(建议 ASCII)
STATE_DIR="${STATE_DIR:-/etc/sing-box}" # 持久化目录
SERVER_IP="${SERVER_IP:-}"              # 留空则自动探测本机公网 IPv4
REALITY_PORT="${REALITY_PORT:-443}"     # TCP
HY2_PORT="${HY2_PORT:-443}"             # UDP
TUIC_PORT="${TUIC_PORT:-8443}"          # UDP
ANYTLS_PORT="${ANYTLS_PORT:-8444}"      # TCP
SB_BIN="${SB_BIN:-/usr/local/bin/sing-box}"
LISTEN="${LISTEN:-::}"                  # 监听地址；VPS 禁用 IPv6 时设为 0.0.0.0
SB_DRY_RUN="${SB_DRY_RUN:-0}"           # 1 = 只生成配置和链接，不启动 sing-box(调试用)

log() { printf '[esim-node] %s\n' "$*"; }

mkdir -p "$STATE_DIR"

# ---------- 1. 持久化状态: 只在首次启动时生成 ----------
if [[ ! -s "$STATE_DIR/uuid" ]]; then
  "$SB_BIN" generate uuid | tr -d '\r\n' > "$STATE_DIR/uuid"
  echo >> "$STATE_DIR/uuid"
fi
UUID="$(tr -d '\r\n' < "$STATE_DIR/uuid")"

if [[ ! -s "$STATE_DIR/reality.key" || ! -s "$STATE_DIR/reality.pub" ]]; then
  kp="$("$SB_BIN" generate reality-keypair)"
  printf '%s\n' "$kp" | awk -F': ' '/^PrivateKey:/{print $2}' | tr -d '\r' > "$STATE_DIR/reality.key"
  printf '%s\n' "$kp" | awk -F': ' '/^PublicKey:/{print $2}' | tr -d '\r' > "$STATE_DIR/reality.pub"
fi
REALITY_PRIV="$(tr -d '\r\n' < "$STATE_DIR/reality.key")"
REALITY_PUB="$(tr -d '\r\n' < "$STATE_DIR/reality.pub")"

if [[ ! -s "$STATE_DIR/short_id" ]]; then
  openssl rand -hex 4 | tr -d '\r\n' > "$STATE_DIR/short_id"
  echo >> "$STATE_DIR/short_id"
fi
SHORT_ID="$(tr -d '\r\n' < "$STATE_DIR/short_id")"

# 自签证书(CN=DOMAIN)。所有协议都靠 insecure/跳过校验 + 证书指纹, 不需要真证书
if [[ ! -s "$STATE_DIR/cert.pem" || ! -s "$STATE_DIR/key.pem" ]]; then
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
      "listen": "${LISTEN}",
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
    },
    {
      "type": "tuic",
      "tag": "tuic",
      "listen": "${LISTEN}",
      "listen_port": ${TUIC_PORT},
      "users": [ { "uuid": "${UUID}", "password": "${UUID}" } ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "alpn": [ "h3" ],
        "certificate_path": "${STATE_DIR}/cert.pem",
        "key_path": "${STATE_DIR}/key.pem"
      }
    },
    {
      "type": "anytls",
      "tag": "anytls",
      "listen": "${LISTEN}",
      "listen_port": ${ANYTLS_PORT},
      "users": [ { "password": "${UUID}" } ],
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "certificate_path": "${STATE_DIR}/cert.pem",
        "key_path": "${STATE_DIR}/key.pem"
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

"$SB_BIN" check -c "$CONFIG"

# ---------- 4. 生成节点链接与订阅 ----------
VLESS_URL="vless://${UUID}@${SERVER_IP}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DOMAIN}&fp=firefox&pbk=${REALITY_PUB}&sid=${SHORT_ID}&type=tcp&headerType=none#${NODE_NAME}-reality"
HY2_URL="hysteria2://${UUID}@${SERVER_IP}:${HY2_PORT}/?sni=${DOMAIN}&insecure=1&pinSHA256=${FINGERPRINT}&alpn=h3&obfs=none#${NODE_NAME}-hy2"
TUIC_URL="tuic://${UUID}:${UUID}@${SERVER_IP}:${TUIC_PORT}?sni=${DOMAIN}&congestion_control=bbr&udp_relay_mode=native&alpn=h3&allow_insecure=1#${NODE_NAME}-tuic"
ANYTLS_URL="anytls://${UUID}@${SERVER_IP}:${ANYTLS_PORT}?insecure=1&sni=${DOMAIN}#${NODE_NAME}-anytls"

cat > "$STATE_DIR/url.txt" <<EOF
${VLESS_URL}

${HY2_URL}

${TUIC_URL}

${ANYTLS_URL}
EOF
base64 -w0 "$STATE_DIR/url.txt" > "$STATE_DIR/sub.txt"

cat <<EOF

==================== esim-node 已就绪 ====================
免流域名(SNI) : ${DOMAIN}
服务器 IP     : ${SERVER_IP}
端口          : reality ${REALITY_PORT}/tcp | hy2 ${HY2_PORT}/udp | tuic ${TUIC_PORT}/udp | anytls ${ANYTLS_PORT}/tcp
订阅文件      : ${STATE_DIR}/sub.txt  (base64, 对应 ${STATE_DIR}/url.txt)

[reality]
${VLESS_URL}

[hy2]
${HY2_URL}

[tuic]
${TUIC_URL}

[anytls]
${ANYTLS_URL}
==========================================================
EOF

if [[ "$SB_DRY_RUN" == "1" ]]; then
  log "SB_DRY_RUN=1, 跳过启动 sing-box"
  exit 0
fi

log "启动 sing-box ..."
exec "$SB_BIN" run -c "$CONFIG"
