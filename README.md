# esim-node

把 sing-box 节点打包成单个 Docker 镜像，默认免流域名 `a-trust.at`（Red Bull Mobile eSIM 白名单）。
对外只需要 **443 一个端口**：TCP 443 同时承载 vless-reality 和 `/sub` 订阅，UDP 443 承载 hysteria2。

## 端口模型

```
TCP 443 ──> nginx (ssl_preread)
              ├─ 无 SNI / 明文 HTTP       ──> 127.0.0.1:8080  订阅服务: GET /sub 返回 base64 订阅
              └─ 带 SNI (a-trust.at 等)   ──> 127.0.0.1:9443  sing-box vless-reality
UDP 443 ──> sing-box hysteria2 (SNI=a-trust.at, 伪装 https://a-trust.at)
```

- 协议：`vless-reality`(TCP 443) + `hysteria2`(UDP 443)
- 订阅：`http://<VPS_IP>:443/sub`（明文 HTTP，返回 base64；`/sub.txt` 同样可用）
- 启动时自动生成 UUID / reality 密钥 / 自签证书，输出 2 条节点链接与 base64 订阅
- 不依赖 systemd，不跑 Argo（Argo 的 ws+tls 节点改不了 SNI，本来就不能免流）

## 文件

| 文件 | 作用 |
|---|---|
| `Dockerfile` | 基于 `debian:bookworm-slim` + sing-box 官方静态二进制 + nginx(stream) |
| `entrypoint.sh` | 生成 sing-box/nginx 配置、输出链接、启动 nginx + sing-box |
| `docker-compose.yml` | 一条命令起容器（host 网络） |
| `data/` | 运行后生成：`uuid`、`reality.key/pub`、`cert.pem`、`config.json`、`nginx.conf`、`url.txt`、`sub.txt` |

## 在 VPS 上构建并启动

```bash
# 1. 上传本目录到 VPS，例如 /opt/esim-node
cd /opt/esim-node

# 2a. 用 compose（推荐）
docker compose up -d --build

# 2b. 或者手动
docker build -t esim-node:latest .
docker run -d --name esim-node --network host --restart unless-stopped \
  -e DOMAIN=a-trust.at \
  -v /opt/esim-node/data:/etc/sing-box \
  esim-node:latest
```

看节点链接 / 订阅：

```bash
docker logs esim-node            # 打印 2 条链接和订阅地址
cat data/url.txt                 # 2 条链接
cat data/sub.txt                 # base64 订阅内容
```

## 订阅地址

```
http://<VPS_IP>:443/sub
```

- 必须是 **http://**，不能是 https://（该路径是明文 HTTP，走的是 443 端口，客户端能正常请求）
- 改路径：`-e SUB_PATH=/s/9f3a7c` → `http://<VPS_IP>:443/s/9f3a7c`
- 返回内容是 `url.txt` 的 base64（vless + hysteria2 两条链接），v2rayN / v2rayNG / NekoBox / Shadowrocket 等可直接识别
- 这个地址等同于明文凭据，不要公开；Clash / Mihomo 不认这个格式

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `DOMAIN` | `a-trust.at` | 免流白名单域名：TLS SNI、证书 CN、hy2 伪装站都用它 |
| `NODE_NAME` | `esim` | 节点链接 `#` 后备注（建议 ASCII） |
| `LISTEN_PORT` | `443` | 容器内 nginx TCP 监听端口（reality + 订阅） |
| `PUBLIC_PORT` | 同 `LISTEN_PORT` | 对外显示的 TCP 端口；平台做了端口映射（外部端口 ≠ 容器端口）时填外部端口 |
| `SUB_PATH` | `/sub` | 订阅路径 |
| `REALITY_PORT` | `9443` | sing-box reality 内部端口，只听 `127.0.0.1`，不用对外开放 |
| `HY2_PORT` | `443` | 容器内 UDP 监听端口（hysteria2） |
| `HY2_PUBLIC_PORT` | 同 `HY2_PORT` | 对外显示的 UDP 端口；平台映射了外部 UDP 端口时填外部端口 |
| `LISTEN` | `::` | hysteria2 监听地址，VPS 禁用 IPv6 时改成 `0.0.0.0` |
| `SERVER_IP` | 自动探测 | 链接/订阅里显示的服务器 IP/域名，探测失败时手动指定 |
| `SB_DRY_RUN` | `0` | `1` = 只生成配置和链接，不启动进程 |
| `UUID` | 首次随机 | 固定节点 UUID（不能挂 volume 时用） |
| `REALITY_PRIVATE_KEY` | 首次随机 | 固定 reality 私钥（base64url），公钥自动推导 |
| `REALITY_PUBLIC_KEY` | 自动推导 | 可选，手动指定公钥（一般不用填） |
| `SHORT_ID` | 随机 8 位 hex | 固定 short_id；用环境变量固定身份且没填时默认空 |
| `HY2_CERT_B64` | 首次自签 | 固定 hy2 证书（`base64 -w0 cert.pem`），需和 `HY2_KEY_B64` 一起给 |
| `HY2_KEY_B64` | 首次自签 | 固定 hy2 私钥（`base64 -w0 key.pem`） |

换 Jetpac eSIM 时直接改 `DOMAIN`，比如 `-e DOMAIN=maps.google.com`。

## 不能挂 volume 时：用环境变量固定身份

身份优先级：环境变量 > `data/` 里的文件 > 首次随机生成。平台不给挂载（比如一些 PaaS）时，把下面这些一次性生成好写进环境变量，重启/重建后两条链接和订阅内容都不变：

```bash
# 1) UUID（任意 UUID 即可）
UUID=$(cat /proc/sys/kernel/random/uuid)

# 2) reality 私钥（用镜像里的 sing-box 生成，公钥会自动从私钥推导，不用填）
docker run --rm --entrypoint sing-box ghcr.io/qianhe001/freeesim:latest generate reality-keypair
# 记下 PrivateKey: 后面那串 -> REALITY_PRIVATE_KEY

# 3) short_id（任意 8 位 hex，或留空）
SHORT_ID=c56675de

# 4) hy2 自签证书（不给的话每次重启 hy2 链接会变，reality 不受影响）
openssl ecparam -genkey -name prime256v1 -out key.pem
openssl req -new -x509 -days 3650 -key key.pem -out cert.pem -subj "/CN=a-trust.at"
base64 -w0 cert.pem   # -> HY2_CERT_B64
base64 -w0 key.pem    # -> HY2_KEY_B64
```

然后：

```bash
docker run -d --name esim-node --network host --restart unless-stopped \
  -e DOMAIN=a-trust.at \
  -e UUID=11111111-2222-3333-4444-555555555555 \
  -e REALITY_PRIVATE_KEY=你的PrivateKey \
  -e SHORT_ID=c56675de \
  -e HY2_CERT_B64=... -e HY2_KEY_B64=... \
  -e SERVER_IP=你的VPS_IP或域名 \
  ghcr.io/qianhe001/freeesim:latest
```

## 平台做了端口映射时（外部端口 ≠ 容器端口）

有些 PaaS（如 Northflank）不允许把 443 设为公网端口，只能选一个容器端口（比如 8443）再由平台映射成随机的外部高位端口。这时用两对变量分开：

- `LISTEN_PORT` / `HY2_PORT`：容器内监听端口（填你在平台里给容器填的端口）
- `PUBLIC_PORT` / `HY2_PUBLIC_PORT`：平台分配的外部端口（节点链接、订阅地址里显示的就是它）
- `SERVER_IP`：平台给的公网入口主机名或 IP

例：容器端口 8443，平台映射 TCP 外部端口 31001、UDP 外部端口 31002：

```bash
-e LISTEN_PORT=8443 -e PUBLIC_PORT=31001 \
-e HY2_PORT=8443 -e HY2_PUBLIC_PORT=31002 \
-e SERVER_IP=p01--xxx.code.run
```

订阅地址会变成 `http://p01--xxx.code.run:31001/sub`。注意平台上端口协议必须选 **TCP / UDP 原始直通**，不能选 HTTP/HTTPS（否则 TLS 会被平台边缘终结，Reality 不通）。

## 防火墙

VPS 安全组 / ufw 只需要放行 **443**：

- TCP `443`：reality + `/sub` 订阅
- UDP `443`：hysteria2

## 用 GitHub Actions 打包

工作流文件：`.github/workflows/docker-build.yml`（推 `main` / `v*` tag / 手动触发，构建 `linux/amd64,linux/arm64` 并推送到 GHCR）。

1. 把 `esim-node/` 内容作为仓库根目录推到 GitHub，Actions 自动构建
2. 首次构建完到仓库右侧 **Packages** 把镜像包设为 Public
3. VPS 上 `docker pull ghcr.io/<owner>/<repo>:latest` 后按上面的 `docker run` 启动（无需在 VPS 上构建）

## 注意

- **reality 依赖 `a-trust.at` 支持 TLS 1.3 + HTTP/2**。如果 reality 握手失败，用 hy2 那条即可（只需 SNI 被 DPI 看到 + 跳过证书校验）。可在 VPS 上自测：
  ```bash
  openssl s_client -connect a-trust.at:443 -servername a-trust.at -tls1_3 -alpn h2
  ```
- 明文 HTTP 访问 `https://IP:443/sub` 会失败（没有 SNI 的 TLS 会被转到订阅 HTTP 服务），请用 `http://`。
- `data/` 里保存了 UUID、reality 私钥、自签证书，**别公开**；删掉 `data/` 重启会重新生成一套（旧节点失效）。
- 换 VPS 或 IP 变更后重启容器即可重算链接（IP 每次启动探测）；想彻底换身份删 `data/`。
- 免流属于规避计费，违反运营商/套餐条款，存在停机、追缴风险，自行评估。
