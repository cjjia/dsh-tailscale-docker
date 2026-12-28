# dsh-tailscale-docker

把 [DeepSeek Harness](https://github.com/deepseek-ai)（`dsh`）打包成单个 Docker 镜像，
内置 [Tailscale](https://tailscale.com/)。**在 compose 里填一个 auth key，运行容器，
在 tailnet 里打开 ts.net 地址就能用**——不需要绑域名、不需要配证书、
不需要映射端口，也完全不用管 dsh 的 launch token。

```
浏览器（tailnet 内任意设备：电脑 / 手机 / 平板）
  │  https://dsh.<你的tailnet>.ts.net
  ▼
Tailscale Serve（容器内，自动签发证书、终止 TLS，只在 tailnet 内可达）
  │  http://127.0.0.1:8030
  ▼
dsh-tailscale-docker 容器
  ├── tailscaled   ← 用 TS_AUTHKEY 注册成 tailnet 节点
  ├── token 桥接   :8030 (loopback，自动 token 跳转)
  └── dsh          :3080 (loopback)
```

这是 [dsh-Docker](https://github.com/cjjia/dsh-Docker) 的 Tailscale 版本：
旧版在容器里集成 Caddy，靠宿主机反代 + 自有域名访问；
这一版去掉 Caddy 和域名，入口换成 Tailscale 内网的 ts.net 地址。

## 快速开始

### 0. 前提（每个 tailnet 只做一次）

1. 在 [Tailscale 管理后台](https://login.tailscale.com/admin/dns) 的 DNS 页，
   开启 **MagicDNS**，并在 **HTTPS Certificates** 处点 Enable。
   （没开 HTTPS 证书也能先用 `http://` 地址进，见下面故障排查。）
2. 在 [Keys 页](https://login.tailscale.com/admin/settings/keys) 生成一个
   **auth key**（`tskey-auth-...`）。建议勾选 **Reusable**（可复用）；
   **不要**勾 Ephemeral（临时节点），否则节点离线会被自动删除；
   如果你的 tailnet 开了设备审批，记得勾 **Pre-approved**。
3. **建议给这个 key 加一个 Tag**（比如 `tag:dsh`）。带 Tag 注册的设备
   身份是这个 Tag 而不是你的账号，适合容器/服务器这类非个人设备，
   而且**节点密钥过期会被自动关闭**——不加 Tag 的话，节点默认 180 天后
   密钥过期，ts.net 地址会突然打不开，还得重新认证。
   Tag 需要先在管理后台 Access controls 的策略文件里定义 `tagOwners`：

   ```json
   "tagOwners": {
     "tag:dsh": ["autogroup:admin"]
   }
   ```

   定义好之后，生成 auth key 时在 Tags 处选上 `tag:dsh` 即可，
   compose 里不用再加任何参数。
   不想用 Tag 也行：容器注册成功后，去管理后台 Machines 页找到这个
   设备，在菜单里点 **Disable key expiry**，效果一样。
   注意：如果你的 ACL 不是默认的"全部放行"，带 Tag 的设备不再匹配
   按用户写的规则，需要在策略里显式允许访问 `tag:dsh` 的 443/80 端口。

### 1. 用预构建镜像

```bash
mkdir dsh && cd dsh
curl -fsSLO https://raw.githubusercontent.com/cjjia/dsh-tailscale-docker/main/docker-compose.yml
# 编辑 docker-compose.yml，只改一处：TS_AUTHKEY 填上你的 tskey-auth-...
docker compose up -d
docker compose logs -f   # 日志里会打印确切的访问地址
```

容器起来后，在任意一台已加入 tailnet 的设备上打开：

```
https://dsh.<你的tailnet>.ts.net/
```

直接进应用，不会看到 token。`dsh` 是默认节点名（`TS_HOSTNAME` 可改），
名字被占用时 Tailscale 会自动加 `-1`、`-2`，以日志打印的地址为准。

### 2. 或者自己构建

```bash
git clone https://github.com/cjjia/dsh-tailscale-docker.git
cd dsh-tailscale-docker
docker build -t dsh-tailscale-docker .
docker run -d --name dsh-tailscale --restart unless-stopped \
  -e TS_AUTHKEY=tskey-auth-... \
  -v "$PWD/home:/root" \
  -v "$PWD/data:/root/.dsh" \
  -v "$PWD/workspace:/workspace" \
  -v "$PWD/tailscale:/var/lib/tailscale" \
  dsh-tailscale-docker
```

> **四条 `-v` 都要带上。** 少挂一条，重建容器就会丢东西——`tailscale`
> 那条丢的是节点身份（名字会变成 `dsh-1`、`dsh-2`...），其余三条见
> [为什么整体挂载 /root](#为什么整体挂载-root)。

> **关于挂载顺序：** 常见说法是"Docker 按声明顺序挂载、后挂的覆盖先挂的，所以
> `/root` 必须排在 `/root/.dsh` 前面，否则 dsh home 被遮住"——**实测不成立**。
> Docker 会先挂父目录再挂子目录，volumes 里的书写顺序不影响结果。验证方法：
> 进容器看 `/proc/self/mountinfo`，`/root/.dsh` 那行的父挂载 ID 就是 `/root`
> 的挂载 ID，说明它是挂在 `/root` **里面**的，没有被遮住。这里仍然建议把
> `home` 写在前面，纯粹是为了让读的人一眼看出层级。

## 为什么不用管 token

`dsh web` 每次启动都会生成一个一次性的 launch token，并要求用
`http://host:port/?token=...` 访问才能拿到登录 cookie。挂在域名或
ts.net 地址后面时，token 每次重启都变，还得去容器日志里翻。

这个镜像把这一步自动化了：

1. 启动 `dsh`，从它的启动日志里读出当次的 launch token
2. 启动一个只绑 loopback 的 token 桥接（Node 实现，`token-bridge.js`）
3. Tailscale Serve 把 `https://dsh.<tailnet>.ts.net` 转发到桥接
4. 访问者打开 ts.net 地址时，桥接发现请求没有 token，就 `302` 跳到
   带 token 的地址，`dsh` 下发 30 天有效的登录 cookie，再 `303` 回干净的 `/`
5. 之后浏览器只带 cookie，**再也不会看到 token**

桥接转发时还会把 `Host` 改写为 `127.0.0.1` 并删除 `Origin`/`Referer`，
这样 dsh 的 `/api` 浏览器信任校验才会放行——ts.net 域名是什么都不影响，
所以**不需要在容器里配置任何域名**。

## 配置

所有变量都直接写在 `docker-compose.yml` 的 `environment` 里，**不需要 `.env` 文件**。
要改哪一项就直接改文件，然后 `docker compose up -d`。

| 变量 | 当前值 | 说明 |
|---|---|---|
| `TS_AUTHKEY` | `tskey-auth-REPLACE-ME` | **唯一必填项**，你的 Tailscale auth key |
| `TS_HOSTNAME` | `dsh` | 节点名，决定 `https://<TS_HOSTNAME>.<tailnet>.ts.net/` |
| `TS_USERSPACE` | `true` | userspace networking（免 TUN、免 NET_ADMIN）；改 `false` 用内核模式 |
| `TS_EXTRA_ARGS` | （空） | 透传给 `tailscale up`，如 `--advertise-tags=tag:dsh` |
| `TZ` | `Asia/Shanghai` | 容器时区 |
| `DSH_HOME` | `/root/.dsh` | dsh 的配置与会话目录 |
| `DSH_PORT` | `3080` | dsh 自身端口，只在容器内 loopback 监听 |
| `BRIDGE_PORT` | `8030` | token 桥接端口，只在容器内 loopback 监听 |
| `DSH_ALLOW_UNPERSISTED` | `0` | 持久化自检不通过时是否仍然启动（仅临时试跑用） |

数据持久化在以下目录：

| 宿主目录 | 容器内 | 说明 |
|---|---|---|
| `./home` | `/root` | 整个 home：任意工作目录、SSH 密钥等 |
| `./data` | `/root/.dsh` | dsh home：会话、凭证、profile、插件 |
| `./workspace` | `/workspace` | dsh 的工作目录 |
| `./tailscale` | `/var/lib/tailscale` | Tailscale 节点身份，保住 ts.net 名字不变 |

auth key 只在**首次注册**时用得上：节点身份保存在 `./tailscale` 里，
之后重建容器会直接用保存的身份连上，不再重复登录。所以 key 过期或
被撤销不影响已注册的节点；只有 `./tailscale` 被删时才需要新的 key。

### 为什么整体挂载 /root

容器只把少数路径挂到持久卷上，其余都在**容器可写层**——`docker compose up -d`
（升级）重建容器时会全部丢弃。

如果只给某个具体目录单独加挂载（例如 `./data/foo:/root/foo`），那么：

- 换个工作目录就得再加一行
- 同时用多个目录就要加很多行
- 一旦忘记加，那个目录里的东西重建后就没了

所以这里直接**整体挂载 `/root`**：你在容器内 `/root` 下创建的任何目录都会落到
宿主 `./home/`，重建容器后原样保留，不需要为每个目录单独配置。

> **顺序不影响挂载结果，别在这上面浪费时间。** Docker 会先挂父目录 `/root`，
> 再挂子目录 `/root/.dsh`，跟 `volumes` 里谁写在前面无关。曾经的"顺序写反导致
> home 被遮蔽"是误判——真正的现场是 `./home` 指向了一个空目录（改了目录名），
> 容器当然读不到东西，而旧数据好端端躺在宿主原来的目录里。

### 初始化 `./home`

`/root` 被挂载后，镜像里自带的 `.bashrc` / `.profile` 会被遮蔽（不影响 dsh 启动，
但如果你想要它们，可以初始化一次）：

```bash
mkdir -p home
docker run --rm -v "$PWD/home:/out" --entrypoint sh \
  ghcr.io/cjjia/dsh-tailscale-docker:latest -c "cp -a /root/. /out/"
rm -rf home/.dsh   # 真实 dsh home 由 ./data 单独挂载
```

不初始化也能正常跑——`./home` 为空时，容器照样启动，
只是没有那两三个 shell 配置文件。

### 内核模式（可选）

默认的 userspace networking 不需要任何特权，Serve 转发照常工作，
在 NAS、LXC、Docker Desktop 这类拿不到 TUN 设备的环境里也能跑。
代价是容器内程序不能主动连接 tailnet 里的其它设备（dsh 不需要）。

确实需要内核模式（比如想让 dsh 里跑的工具直连 tailnet 设备），
把 `TS_USERSPACE` 改成 `false`，并放开 compose 里 `devices` /
`cap_add` 的注释行。拿不到 `/dev/net/tun` 时 entrypoint 会自动
回退到 userspace 并在日志里说明，不会直接起不来。

## 从 dsh-Docker 迁移

数据目录完全兼容，`home` / `data` / `workspace` 三个目录原样保留即可：

1. 停掉旧容器，宿主机上的域名反代（Caddy/nginx）可以撤掉了
2. 用新版 `docker-compose.yml`，填上 `TS_AUTHKEY`
3. `docker compose up -d`，之后用 ts.net 地址访问

会话、凭证、工作目录都在原来的卷里，不会丢。

## 打包迁移到另一台机器

所有持久化目录都在 `docker-compose.yml` 旁边（相对路径），
整个文件夹打包带走即可，不依赖任何绝对路径：

```
dsh/
├── docker-compose.yml   # 含 TS_AUTHKEY
├── home/                # 容器 /root
├── data/                # dsh 会话与凭证
├── workspace/           # dsh 工作目录
└── tailscale/           # Tailscale 节点身份
```

```bash
# 旧机器：先停容器再打包，避免打包到写了一半的文件。
# 目录里有 root 属主的文件，用 sudo 并保留权限。
docker compose down
cd ..
sudo tar -czf dsh.tar.gz dsh/

# 新机器：解包后直接启动，ts.net 名字和会话都原样保留
sudo tar -xzf dsh.tar.gz
cd dsh && docker compose up -d
```

注意：

- 压缩包里有 auth key 和 Tailscale 节点身份（`tailscale/`），
  当密钥文件保管，不要公开分享。
- 同一份 `tailscale/` 不能在两台机器上同时运行——那是同一个
  节点身份，两边会互相顶掉。迁移时先停旧的，再启新的。
- 容器内其它路径（日志、临时文件）不持久化，也不需要迁移。

## 升级与数据安全

升级镜像本身只需要两步，但**先备份**是个好习惯：

```bash
./backup.sh                 # 打包 data / home / workspace / tailscale 到 ./backups/
docker compose pull
docker compose up -d
```

`backup.sh` 会校验归档、只保留最近 5 份（`DSH_BACKUP_KEEP` 可调），并在结束时
打印回滚命令。想定时备份就挂个 cron：

```cron
0 4 * * * cd /path/to/dsh && ./backup.sh >/dev/null 2>&1
```

### 启动时的自检

容器每次启动都会先检查挂载状态，再启动 dsh，日志大概长这样：

```
dsh: 持久化自检：/root 与 /root/.dsh 都是挂载点，数据可持久化
dsh: 数据概览：会话文件 42 个，附件 7 个，凭证 有
dsh: Tailscale 已连上：dsh.tail1234.ts.net（100.64.0.5）
dsh: 就绪：在 tailnet 里打开 https://dsh.tail1234.ts.net/ 即可（不需要 token，不需要域名）
```

出问题时它会明确告诉你属于哪一种：

| 情形 | 日志特征 | 后果 |
|---|---|---|
| 一个卷都没挂 | `都不是挂载点` | 重建容器全部消失，**会拒绝启动** |
| 只挂了 `.dsh`，没挂 `/root` | `/root 不是挂载点` | 工作目录、SSH 密钥重建即丢 |
| 只挂了 `/root`，没单独挂 `.dsh` | `未单独挂载` | 会话落在 `./home/.dsh`，换 compose 后容易"找不到" |
| 卷指向了别的目录 | `这是一个全新的 home` | 界面空白，旧数据在宿主旧目录里 |
| 没填 auth key | `TS_AUTHKEY 未填写` | 只跑本地链路，tailnet 里访问不到 |
| auth key 填错/过期 | `tailscale up 失败` | 容器退出，看日志换 key |
| 没挂 tailscale 卷 | `节点身份不会持久化` | 重建后注册成新节点，名字变 `dsh-1` |

只有"一个卷都没挂"会 **中止启动**（退出码 78）——那种情况必然丢数据，没法装看不见。
其余只告警不拦。真要跑一次性实例，设 `DSH_ALLOW_UNPERSISTED=1` 放行。

> **看到「这是一个全新的 home」时先别操作。** 停掉容器，去宿主 `ls -la ./data ./home`
> 看看里面有没有东西。如果这边是空的、而隔壁某个目录（改名前的路径）有内容，
> 那就是卷指错了地方：把 `volumes` 改回来再 `up -d`，旧数据一直好端端待在那儿。
> 这是唯一无法在容器内自动判断的情况 —— 容器只能看见挂进来的那个目录，
> 看不见宿主上还有什么。

## 故障排查

**打开 ts.net 地址没反应 / 域名解析不了**
先确认访问的设备本身已加入同一个 tailnet 且 Tailscale 处于连接状态；
再看容器日志里打印的地址是不是你打开的那个（名字被占用时会有 `-1` 后缀）。
进容器可以看节点状态：

```bash
docker exec dsh-tailscale tailscale status
docker exec dsh-tailscale tailscale serve status
```

**https:// 打不开，但 http:// 可以**
tailnet 还没开启 HTTPS certificates。到管理后台 DNS 页开启 MagicDNS
和 HTTPS Certificates，然后重启容器。容器同时开了 HTTP 80 入口作为兜底，
所以证书没开之前 `http://dsh.<tailnet>.ts.net/` 照样能进——
流量全程在 WireGuard 隧道里，不经过公网。

**日志说节点等待人工批准**
你的 tailnet 开了设备审批。去管理后台 Machines 页批准这个设备，
或者换一个勾了 Pre-approved 的 auth key。

**名字变成了 dsh-1 / dsh-2**
`./tailscale` 卷没挂上或被删了，容器注册成了新节点。确认 compose 里
有 `./tailscale:/var/lib/tailscale` 这一行；后台 Machines 页里把旧的
离线节点删掉，名字就能释放出来，下次重建会拿回 `dsh`。

**换了个 tailnet / 想重新注册**
停容器，删掉 `./tailscale` 目录，换上新 tailnet 的 auth key，再启动。

**用了半年左右突然打不开**
多半是节点密钥过期了（默认 180 天）。带 Tag 注册的设备不会有这个问题；
没带 Tag 的，去管理后台 Machines 页对这个设备点 **Disable key expiry**，
如果已经过期，先按上一条重新注册，或者在后台临时延长密钥后
在容器里重新认证。预防办法见快速开始里关于 Tag 的说明。

## 镜像

预构建镜像发布在 GitHub Container Registry：

```
ghcr.io/cjjia/dsh-tailscale-docker:latest
```

**镜像版本与 dsh 版本同步**：镜像里装的是哪个版本的 dsh，镜像标签就是
哪个版本（例如 dsh 0.3.0-rc.1 对应 `ghcr.io/cjjia/dsh-tailscale-docker:0.3.0-rc.1`，
不带 `v` 前缀）。构建时先从 npm 解析 `next` 通道的当前版本，再按这个
确切版本安装和打标签，所以标签和镜像内容不会对不上。每天 01:37 UTC
（北京时间 09:37）自动检查上游版本，dsh 发了新版才从零重建（不带缓存）
并发布，`latest` 和新的版本标签一起更新；没有新版就跳过，
不会重复构建同一个版本。

除了 `latest` 和 dsh 版本标签，每次发布还有 `sha-<commit>` 和日期标签。
生产环境建议钉 dsh 版本、不用 `latest`，这样升级是有意识的操作，
而且随时能退回上一版：

```yaml
    image: ghcr.io/cjjia/dsh-tailscale-docker:0.3.0-rc.1
```

镜像里带了构建信息，升级出问题时先对一下号：

```bash
docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' \
  ghcr.io/cjjia/dsh-tailscale-docker:0.3.0-rc.1
docker exec dsh-tailscale cat /etc/dsh-build-info
```

CI 里包含端到端冒烟测试：拉取镜像、启动容器、验证 `302 → 303 + cookie → 200`
整条 token 链路，并验证填错 auth key 时容器会明确报错退出；
另有一个持久化回归测试，写入数据后重建容器，确认 `data` / `home` /
`workspace` / `tailscale` 四处内容都还在。任何一环不对构建就会失败。

## 安全说明

- **入口只有 tailnet。** 宿主机不映射任何端口，dsh 和 token 桥接都只绑
  容器内 loopback，公网和局域网都连不到。能打开 ts.net 地址的前提是
  设备在你的 tailnet 里。
- **tailnet 内等于已登录。** 桥接会自动带上 launch token，所以任何能
  连到这个节点 443/80 的 tailnet 设备，打开地址就能直接用 dsh，
  不再有第二道口令。tailnet 里有不完全信任的设备/用户时，用
  Tailscale ACL 限制谁能访问这个节点（配合 `TS_EXTRA_ARGS=--advertise-tags=tag:dsh`
  打标签再写 ACL 规则）。
- **auth key 写在 compose 文件里**，保护好这个文件，不要提交到公开仓库。
  key 只在首次注册时使用；注册成功后可以去后台把 key 撤销，
  已注册节点不受影响（但 `./tailscale` 卷丢了就需要新 key 重新注册）。
- **launch token 会出现在两个地方**：桥接进程的环境变量（`docker inspect`
  能看到），以及 `docker logs`（entrypoint 需要从 dsh 日志里读它）。
  它每次容器重启都会重新生成，且浏览器拿到 cookie 后就不再发送。
  限制谁能碰 Docker 即可。
- 本仓库不含任何密钥。运行时数据（`data/`、`home/`、`workspace/`、
  `tailscale/`）已被 `.gitignore` 忽略。

## 工作方式（实现细节）

想了解为什么这么写，可以看这几个文件：

- `entrypoint.sh` — 持久化自检、启动 dsh、抓 launch token、启动桥接、
  拉起 tailscaled、用 auth key 注册、配置 Serve、监护三个进程
- `token-bridge.js` — token 桥接，Node 实现（含 WebSocket 透传），只绑 loopback
- `Dockerfile` — `node:24-trixie` + 官方 Tailscale 二进制，没有多余依赖

几个关键决定：

1. **为什么还需要 token 桥接。** Tailscale Serve 只能原样转发，
   不会帮浏览器带 token、也不会改写 Host。直接把 Serve 指向 dsh，
   无 token 访问吃 401，`/api` 还会因为 Host 是 ts.net 域名被
   dsh 的信任校验拒绝。所以保留一层桥接，只是从 Caddy 换成了
   镜像里本来就有的 Node，不再引入额外反代。
2. **为什么默认 userspace networking。** Serve 在 userspace 模式下
   照常工作，却不需要 TUN 设备和 NET_ADMIN——"填 key 就能跑"靠的就是这个。
3. **跳转必须是绝对 URL**，且 scheme 要按浏览器实际用的来
   （Serve 终止 TLS，桥接靠 `X-Forwarded-Proto` / ts.net 后缀判断 https）。
4. **auth key 只用一次。** 已有节点身份时 entrypoint 不再重复登录，
   一次性 key 用过失效也不会把已连上的节点拖死。
5. **`dsh --host` 只接受具体 IP**，不接受 `0.0.0.0` 这类通配地址，
   所以 dsh 和桥接都绑 loopback。

## 许可

[MIT](LICENSE)
