# 更新记录

## v1.0.0 — 2026-12-28

首个版本。基于 [dsh-Docker](https://github.com/cjjia/dsh-Docker)，
把访问方式从"Caddy + 自有域名"换成"Tailscale 内网"。

### 新增

- **内置 Tailscale**：容器用 `TS_AUTHKEY` 把自己注册成 tailnet 节点，
  通过 Tailscale Serve 把 dsh 暴露在 `https://dsh.<tailnet>.ts.net/`
  （证书自动签发），同时开 HTTP 80 入口兜底。填一个 auth key、
  运行容器、在 tailnet 里打开 ts.net 地址就能用，
  不需要绑域名、不需要配证书、不需要映射宿主机端口。
- **userspace networking 默认开启**：不需要 `/dev/net/tun`、
  不需要 `NET_ADMIN`，NAS / LXC / Docker Desktop 都能跑；
  `TS_USERSPACE=false` 可切换内核模式，拿不到 TUN 时自动回退。
- **节点身份持久化**：`./tailscale:/var/lib/tailscale` 卷保存节点状态，
  重建容器 ts.net 名字不变；auth key 只在首次注册时使用，
  已有身份时不再重复登录，一次性 key 失效也不会拖死已连上的节点。
- **Node 版 token 桥接**（`token-bridge.js`）：只绑 loopback，
  无 token 访问 302 跳到带 token 的地址，转发时改写 Host、
  删除 Origin/Referer 通过 dsh 的 `/api` 信任校验，含 WebSocket 透传。
- **镜像版本与 dsh 版本同步**：构建时从 npm 解析 `@deepseek-ai/dsh`
  的 `next` 通道当前版本，按确切版本安装，并以该版本号作为镜像标签
  （如 `ghcr.io/cjjia/dsh-tailscale-docker:0.3.0-rc.1`，不带 `v` 前缀）
  和 OCI version label。每天 01:37 UTC（北京时间 09:37）自动检查
  上游版本，dsh 有新版才构建发布，没有新版就跳过。
- 启动持久化自检、数据概览、`backup.sh`（含 tailscale 目录）、
  CI 冒烟测试（token 全链路 + 假 auth key 明确报错）与
  持久化回归测试（四处挂载），均继承自 dsh-Docker 并适配新架构。

### 移除

- **Caddy**：容器内不再集成 Caddy，也不再需要宿主机反代和自有域名。
  token 桥接改由镜像里本来就有的 Node 实现。
- 宿主机端口映射：dsh（3080）与桥接（8030）都只绑容器内 loopback，
  唯一入口是 tailnet 里的 ts.net 地址。
