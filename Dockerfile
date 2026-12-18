# syntax=docker/dockerfile:1
# ============================================================
# esim-node: sing-box 多协议节点镜像（vless-reality / hysteria2 / tuic / anytls）
# 默认把 TLS SNI / 自签证书 CN / hy2 伪装站全部设为 a-trust.at
# 用法:
#   docker build -t esim-node:latest .
#   docker run -d --name esim-node --network host --restart unless-stopped \
#     -e DOMAIN=a-trust.at -v /opt/esim-node/data:/etc/sing-box esim-node:latest
# ============================================================
FROM debian:bookworm-slim

ARG SING_BOX_VERSION=1.14.9
ARG TARGETARCH=amd64
# 如果 VPS 拉 GitHub 困难，可传 --build-arg GH_BASE=https://你的镜像前缀/https://github.com
ARG GH_BASE=https://github.com

ENV DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl openssl; \
    rm -rf /var/lib/apt/lists/*

# 安装 sing-box 官方二进制
# 用 -musl 包：它是完全静态链接的单个文件，不依赖 glibc 版本，也不需要旁边的 libcronet.so。
# （普通 linux-<arch> 包是动态链接的，运行时要加载同目录的 libcronet.so，
#   在容器里只拷贝 sing-box 会报 "error while loading shared libraries" 并以 127 退出）
RUN set -eux; \
    url="${GH_BASE}/SagerNet/sing-box/releases/download/v${SING_BOX_VERSION}/sing-box-${SING_BOX_VERSION}-linux-${TARGETARCH}-musl.tar.gz"; \
    echo "downloading: $url"; \
    curl -fsSL --retry 3 --retry-delay 2 "$url" -o /tmp/sing-box.tar.gz; \
    mkdir -p /tmp/sb; \
    tar -xzf /tmp/sing-box.tar.gz -C /tmp/sb; \
    install -m 0755 "/tmp/sb/sing-box-${SING_BOX_VERSION}-linux-${TARGETARCH}-musl/sing-box" /usr/local/bin/sing-box; \
    rm -rf /tmp/sb /tmp/sing-box.tar.gz; \
    sing-box version

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# 默认免流域名（Red Bull Mobile eSIM 白名单）
ENV DOMAIN=a-trust.at \
    NODE_NAME=esim \
    STATE_DIR=/etc/sing-box \
    REALITY_PORT=443 \
    HY2_PORT=443 \
    TUIC_PORT=8443 \
    ANYTLS_PORT=8444 \
    SERVER_IP=""

# 持久化: UUID / reality 密钥 / 自签证书 / config.json / url.txt / sub.txt
VOLUME ["/etc/sing-box"]

# 说明: 建议 --network host 运行；bridge 模式下需自行映射以下端口
EXPOSE 443/tcp 443/udp 8443/udp 8444/tcp

ENTRYPOINT ["/entrypoint.sh"]
