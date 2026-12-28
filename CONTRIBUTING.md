# Contributing

欢迎提 issue 和 PR。

## 改代码前

```bash
git clone https://github.com/cjjia/dsh-tailscale-docker.git
cd dsh-tailscale-docker
docker build -t dsh-tailscale-docker:dev .
```

改完 `entrypoint.sh` / `token-bridge.js` 后建议先做本地验证：

```bash
bash -n entrypoint.sh                      # shell 语法检查
node --check token-bridge.js               # 桥接语法检查
# 不填 TS_AUTHKEY 时走本地模式：只验证 dsh + token 桥接链路，不连 tailnet。
# 桥接默认只绑 loopback，映射端口测链路要临时放开绑定。
docker run -d --name dsh-dev -p 13080:8030 \
  -e DSH_ALLOW_UNPERSISTED=1 -e BRIDGE_BIND=0.0.0.0 \
  dsh-tailscale-docker:dev
docker logs -f dsh-dev                     # 应该看到 302 就绪 + TS_AUTHKEY 未填写警告
```

然后测一遍完整链路：

```bash
# 1) 无 token -> 302，Location 带 token
curl -s -o /dev/null -D- -H "Host: dsh.example.ts.net" \
  -H "X-Forwarded-Proto: https" http://127.0.0.1:13080/ | grep -i location

# 2) 带 token -> 303 + Set-Cookie
# 3) 带 cookie -> 200
```

带真实 auth key 的端到端验证（注册节点 + Serve + ts.net 访问）
请用自己的 tailnet 测，不要把 key 提交进仓库或贴进 issue。

## 约定

- `entrypoint.sh` 保持 `set -u`，任何失败都要打印可诊断的日志再退出。
- 容器内**不处理域名和 TLS**。ts.net 名字与证书都由 Tailscale 负责，
  域名相关的东西一律不写进容器。
- token 桥接只绑 loopback。不要为了"方便调试"把默认绑定改成 `0.0.0.0`，
  那等于把免 token 的 dsh 暴露出去。
- 不要在容器里塞多余依赖。Tailscale 直接用官方镜像的二进制，
  桥接用镜像里本来就有的 Node。

## 不要提交

- 任何真实 token、auth key、API key、密码、证书私钥
- `data/`、`home/`、`workspace/`、`tailscale/` 里的运行时数据
  （尤其 `tailscale/` 里是节点身份，等同于这个节点的钥匙）
- `.env` 文件（配置直接写在 `docker-compose.yml` 里，不需要环境变量文件）

## 发布

推送到 `main` 会触发 CI 构建并发布到 `ghcr.io/cjjia/dsh-tailscale-docker`。
每天 01:37 UTC（北京时间 09:37）检查一次上游 dsh 版本，
有新版才定时全量重建，没有就跳过。

## 许可

提交的代码按 [MIT](LICENSE) 授权。
