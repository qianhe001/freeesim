# esim-node

把 sing-box 多协议节点打包成单个 Docker 镜像，默认免流域名 `a-trust.at`（Red Bull Mobile eSIM 白名单）。

- 协议：`vless-reality`(TCP) + `hysteria2`(UDP) + `tuic`(UDP) + `anytls`(TCP)
- 默认端口：reality `443/tcp`、hy2 `443/udp`、tuic `8443/udp`、anytls `8444/tcp`
- 启动时自动生成 UUID / reality 密钥 / 自签证书，输出 4 条节点链接与 base64 订阅
- 不依赖 systemd，不跑 Argo（Argo 的 ws+tls 节点改不了 SNI，本来就不能免流）

## 文件

| 文件 | 作用 |
|---|---|
| `Dockerfile` | 基于 `debian:bookworm-slim` + sing-box 官方二进制 |
| `entrypoint.sh` | 生成配置、输出链接、前台启动 sing-box |
| `docker-compose.yml` | 一条命令起容器（host 网络） |
| `data/` | 运行后生成：`uuid`、`reality.key/pub`、`cert.pem`、`config.json`、`url.txt`、`sub.txt` |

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
docker logs esim-node            # 打印 4 条链接
cat data/url.txt                 # 4 条链接
cat data/sub.txt                 # base64 订阅内容
```

把 `data/sub.txt` 的内容当订阅链接文本导入，或直接复制 `data/url.txt` 里的单条链接。

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `DOMAIN` | `a-trust.at` | 免流白名单域名：TLS SNI、证书 CN、hy2 伪装站都用它 |
| `NODE_NAME` | `esim` | 节点链接 `#` 后备注（建议 ASCII） |
| `SERVER_IP` | 自动探测 | 链接里显示的服务器 IP，探测失败时手动指定 |
| `REALITY_PORT` | `443` | TCP |
| `HY2_PORT` | `443` | UDP |
| `TUIC_PORT` | `8443` | UDP |
| `ANYTLS_PORT` | `8444` | TCP |
| `LISTEN` | `::` | 监听地址，VPS 禁用 IPv6 导致 bind 失败时改成 `0.0.0.0` |
| `SB_DRY_RUN` | `0` | `1` = 只生成配置和链接，不启动 sing-box |

换 Jetpac eSIM 时直接改 `DOMAIN`，比如 `-e DOMAIN=maps.google.com`。

## 防火墙

VPS 安全组 / ufw 需要放行：

- TCP：`443`、`8444`
- UDP：`443`、`8443`

## 用 GitHub Actions 打包（不用本地 Docker）

工作流文件：`.github/workflows/docker-build.yml`

1. 在 GitHub 新建一个仓库（public / private 都可以）。
2. 把 **`esim-node/` 目录里的内容作为仓库根目录**推上去，保证 `.github/workflows/docker-build.yml` 在仓库根：
   ```bash
   cd esim-node
   git init -b main && git add -A && git commit -m "init esim-node"
   git remote add origin git@github.com:<owner>/<repo>.git
   git push -u origin main
   ```
3. 推送后自动触发构建（`main` 分支 push、`v*` tag、或手动 `workflow_dispatch`），多架构 `linux/amd64,linux/arm64`，推送到：
   - `ghcr.io/<owner>/<repo>:latest`（默认分支）
   - `ghcr.io/<owner>/<repo>:<分支名>`、`ghcr.io/<owner>/<repo>:sha-xxxxxxx`
   - 打 `v1.0.0` tag 时额外有 `:1.0.0`
4. 登录用的是内置 `GITHUB_TOKEN`，**不需要配任何 secret**（`permissions: packages: write` 已写在 workflow 里）。
5. 首次构建完成后，到仓库主页右侧 **Packages** 把该包设为 **Public**；不设的话 VPS 拉镜像前要登录：
   ```bash
   echo <GitHub_Token> | docker login ghcr.io -u <owner> --password-stdin
   ```
6. VPS 上直接拉镜像运行，不用装构建环境：
   ```bash
   docker pull ghcr.io/<owner>/<repo>:latest
   docker run -d --name esim-node --network host --restart unless-stopped \
     -e DOMAIN=a-trust.at \
     -v /opt/esim-node/data:/etc/sing-box \
     ghcr.io/<owner>/<repo>:latest
   ```

如果仓库根不是 `esim-node/`（比如整个工作区一起推），需要把 workflow 里的 `context: .` 改成 `context: ./esim-node`，并加上 `paths: [esim-node/**]` 过滤。

## 注意

- **reality 依赖 `a-trust.at` 支持 TLS 1.3 + HTTP/2**。如果日志里 reality 握手失败，先用 hy2 / tuic / anytls（这三个只要 SNI 被 DPI 看到 + 跳过证书校验即可）。可在 VPS 上自测：
  ```bash
  openssl s_client -connect a-trust.at:443 -servername a-trust.at -tls1_3 -alpn h2
  ```
- `data/` 里保存了 UUID、reality 私钥、自签证书，**别公开**；删掉 `data/` 重启会重新生成一套（旧节点失效）。
- 换 VPS 或 IP 变更后重启容器即可重算链接（IP 每次启动探测）；想彻底换身份删 `data/`。
- 免流属于规避计费，违反运营商/套餐条款，存在停机、追缴风险，自行评估。
