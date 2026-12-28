#!/bin/bash
# dsh entrypoint：在一个容器里跑 dsh + token 桥接 + Tailscale。
#
#   浏览器（tailnet 内任意设备）
#     -> https://dsh.<tailnet>.ts.net   (Tailscale Serve，自动证书)
#     -> token 桥接 127.0.0.1:8030      (自动带 launch token 跳转)
#     -> dsh 127.0.0.1:3080             (只绑 loopback)
#
# 用户要做的只有一件事：在 docker-compose.yml 里填 TS_AUTHKEY。
# 不需要绑域名、不需要配证书、不需要映射任何宿主机端口，
# 容器起来后在 tailnet 里打开 ts.net 地址就能用，token 全程无感。
#
# Tailscale 默认跑 userspace networking（--tun=userspace-networking）：
# 不需要 /dev/net/tun、不需要 NET_ADMIN，Serve 转发照常工作，
# 在 NAS / LXC / Docker Desktop 这类拿不到 TUN 的环境里也能跑。
# 代价是容器内程序不能主动连 tailnet 里的其它设备——dsh 不需要这个。
# 确实需要内核模式时设 TS_USERSPACE=false 并在 compose 里放开
# devices / cap_add 的注释行。
set -u

DSH_PORT="${DSH_PORT:-3080}"
BRIDGE_PORT="${BRIDGE_PORT:-8030}"
# 桥接默认只绑 loopback：唯一入口是 Tailscale Serve。
# 改成 0.0.0.0 并映射端口等于把免 token 的 dsh 暴露出去，不要这么做
# （CI 冒烟测试为了从宿主机测链路会临时改，生产不要学）。
BRIDGE_BIND="${BRIDGE_BIND:-127.0.0.1}"
DSH_HOME="${DSH_HOME:-/root/.dsh}"
# 检测到 home 未持久化时默认拒绝启动（见下文"持久化自检"）。
# 确实需要用一次性 home 跑临时实例时，设成 1 放行。
DSH_ALLOW_UNPERSISTED="${DSH_ALLOW_UNPERSISTED:-0}"

# ---- Tailscale 配置 ---------------------------------------------------------
# 唯一必填项就是 TS_AUTHKEY（tskey-auth-...）。其余都有默认值。
TS_AUTHKEY="${TS_AUTHKEY:-}"
TS_HOSTNAME="${TS_HOSTNAME:-dsh}"
TS_STATE_DIR="${TS_STATE_DIR:-/var/lib/tailscale}"
TS_USERSPACE="${TS_USERSPACE:-true}"
TS_TIMEOUT="${TS_TIMEOUT:-90}"
# 透传给 `tailscale up` 的额外参数，如 --advertise-tags=tag:dsh。
# 这里故意做词拆分，所以不要在里面放带空格的值。
TS_EXTRA_ARGS="${TS_EXTRA_ARGS:-}"

log()  { echo "dsh: $*"; }
warn() { echo "dsh: [警告] $*"; }

# 判断路径是否为挂载点。直接读 /proc/self/mountinfo，不依赖 util-linux，
# 因为在精简镜像里 mountpoint 命令不保证存在。挂载点是第 5 字段。
is_mountpoint() {
  awk -v p="$1" '$5 == p { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null
}

# 统计 home 里的数据量，让"数据在不在"一眼可见。
describe_home() {
  local sessions credentials attachments
  sessions=$(find "$DSH_HOME/sessions" -type f 2>/dev/null | wc -l | tr -d ' ')
  attachments=$(find "$DSH_HOME/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')
  if [ -f "$DSH_HOME/.credentials.yaml" ]; then credentials="有"; else credentials="无"; fi
  log "数据概览：会话文件 ${sessions} 个，附件 ${attachments} 个，凭证 ${credentials}"
}

# ---- 持久化自检 ------------------------------------------------------------
# 这套挂载方案出过事故，但根因不是"挂载顺序"—— Docker 会先挂父目录
# （/root）再挂子目录（/root/.dsh），volumes 里的书写顺序不影响结果，
# 实测 mountinfo 里 /root/.dsh 的父挂载就是 /root。真正会丢数据的是：
#
#   1) 一个卷都没挂：数据全在容器可写层，重建即丢；
#   2) 只挂了 /root/.dsh：dsh 的会话保住了，但工作目录、SSH 密钥在可写层；
#   3) 挂载路径和上次不一样（比如换了目录名）：容器看到的是一个空 home，
#      旧数据还躺在宿主另一个目录里 —— 这种容器内无法自动识别，只能提示。
#
# 所以这里做的是"如实报告 + 拦下必丢的情况"，不猜、不假装能检测一切。
HOME_MOUNTED=0
DSH_HOME_MOUNTED=0
WS_MOUNTED=0
is_mountpoint /root && HOME_MOUNTED=1
is_mountpoint "$DSH_HOME" && DSH_HOME_MOUNTED=1
is_mountpoint /workspace && WS_MOUNTED=1

if [ "$HOME_MOUNTED" = "0" ] && [ "$DSH_HOME_MOUNTED" = "0" ]; then
  warn "=============================================================="
  warn " /root 和 $DSH_HOME 都不是挂载点。"
  warn " 容器内所有数据都在可写层，重建容器后会全部消失。"
  warn ""
  warn " docker-compose.yml 的 volumes 至少要有："
  warn "     - ./home:/root"
  warn "     - ./data:/root/.dsh"
  warn "     - ./workspace:/workspace"
  warn "     - ./tailscale:/var/lib/tailscale"
  warn "=============================================================="
  if [ "$DSH_ALLOW_UNPERSISTED" = "1" ]; then
    warn "DSH_ALLOW_UNPERSISTED=1，仍继续启动（本次写入都是临时的）。"
  else
    warn "已中止启动，避免在一堆临时数据上继续干活。"
    warn "确实只用一次：设置 DSH_ALLOW_UNPERSISTED=1。"
    exit 78
  fi
elif [ "$DSH_HOME_MOUNTED" = "0" ]; then
  # 只挂了 /root。数据仍然持久化，只是 dsh home 落在 ./home/.dsh 里。
  log "持久化自检：/root 是挂载点，$DSH_HOME 未单独挂载，会话会存到 /root 之内。"
  if [ -d "$DSH_HOME" ] && [ -n "$(ls -A "$DSH_HOME" 2>/dev/null)" ]; then
    log "$DSH_HOME 里已有内容，沿用即可。"
  else
    warn "$DSH_HOME 目前是空的。如果之前用的是单独的 ./data 卷，"
    warn "检查 compose 里是不是漏了 ./data:/root/.dsh 这一行 —— 挂错路径时"
    warn "旧数据还在宿主原来的目录里，容器这边只会看到空 home。"
  fi
elif [ "$HOME_MOUNTED" = "0" ]; then
  warn "/root 不是挂载点，只有 $DSH_HOME 会持久化。"
  warn "容器内 /root 下的其它目录（工作目录、SSH 密钥）重建容器即丢失。"
  warn "建议改用 ./home:/root + ./data:/root/.dsh 的写法。"
else
  log "持久化自检：/root 与 $DSH_HOME 都是挂载点，数据可持久化"
fi

if [ "$HOME_MOUNTED" = "1" ] || [ "$DSH_HOME_MOUNTED" = "1" ]; then
  describe_home
  # 有挂载但 home 是空的：可能是首次部署，也可能是卷指错了地方。
  if [ ! -d "$DSH_HOME/sessions" ] && [ ! -f "$DSH_HOME/.credentials.yaml" ]; then
    log "注意：这是一个全新的 home（没有会话、没有凭证）。"
    log "如果这里本应有历史会话，先停容器，去宿主确认卷指向的目录对不对。"
  fi
fi

if [ "$WS_MOUNTED" = "0" ]; then
  warn "/workspace 不是挂载点，dsh 的工作目录不会持久化，重建容器后文件会丢。"
fi

# 进程监护与关闭。PIDS 里只放要监护的主进程，tail 日志的不算。
DSH_PID=""
BRIDGE_PID=""
TAILSCALED_PID=""
TAIL_PID=""
shutdown() {
  # shellcheck disable=SC2086
  kill ${DSH_PID:-} ${BRIDGE_PID:-} ${TAILSCALED_PID:-} ${TAIL_PID:-} 2>/dev/null || true
}
trap shutdown TERM INT

# ---- 启动 dsh --------------------------------------------------------------
# dsh 的 --host 只接受具体 IP（拒绝通配地址），所以绑 127.0.0.1；
# 对外由 token 桥接 + Tailscale Serve 负责，宿主机上不映射任何端口。
mkdir -p /workspace
cd /workspace || { log "错误：/workspace 不存在"; exit 1; }
dsh web --no-open --port "$DSH_PORT" --host 127.0.0.1 > /tmp/dsh.log 2>&1 &
DSH_PID=$!
log "dsh 启动中（pid $DSH_PID，监听 127.0.0.1:$DSH_PORT）"
tail -F /tmp/dsh.log 2>/dev/null &
TAIL_PID=$!

# ---- 等 dsh 就绪 -----------------------------------------------------------
# 不带 token 访问 / 返回 401 也算就绪（401 正说明 dsh 在正常要求认证）。
READY=0
for _i in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 \
    "http://127.0.0.1:${DSH_PORT}/" 2>/dev/null || true)
  if [ -n "$CODE" ] && [ "$CODE" != "000" ]; then
    log "dsh 已就绪（HTTP $CODE）"
    READY=1
    break
  fi
  sleep 1
done
if [ "$READY" != "1" ]; then
  log "错误：dsh 在 60 秒内没有响应，最近日志："
  tail -40 /tmp/dsh.log >&2
  shutdown
  exit 1
fi

# ---- 从日志里取 launch token ----------------------------------------------
# dsh 启动时会打印：dsh web: http://127.0.0.1:3080/?token=...
TOKEN=""
for _i in $(seq 1 30); do
  TOKEN=$(grep -o 'token=[A-Za-z0-9_-]*' /tmp/dsh.log 2>/dev/null \
    | tail -1 | cut -d= -f2 || true)
  [ -n "$TOKEN" ] && break
  sleep 1
done
if [ -z "$TOKEN" ]; then
  log "错误：dsh 日志里没有 launch token，无法启动 token 桥接。日志："
  tail -40 /tmp/dsh.log >&2
  shutdown
  exit 1
fi
log "已取得 launch token（${#TOKEN} 字符）"

# ---- 启动 token 桥接 --------------------------------------------------------
# Node 实现，只绑 loopback。token 经环境变量传入，不写进任何文件，
# 也不出现在进程参数里（ps 看不到，但 docker inspect 的 Env 里能看到，
# 和旧版写在 Caddyfile 里一样，限制谁能碰 Docker 即可）。
DSH_PORT="$DSH_PORT" BRIDGE_PORT="$BRIDGE_PORT" BRIDGE_BIND="$BRIDGE_BIND" \
  DSH_LAUNCH_TOKEN="$TOKEN" \
  node /usr/local/bin/token-bridge.js > /tmp/bridge.log 2>&1 &
BRIDGE_PID=$!
log "token 桥接启动中（pid $BRIDGE_PID，监听 ${BRIDGE_BIND}:${BRIDGE_PORT}）"

# 无 token 访问桥接的 / 应返回 302（跳到 token 链接）。
BRIDGE_OK=0
for _i in $(seq 1 30); do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 \
    "http://127.0.0.1:${BRIDGE_PORT}/" 2>/dev/null || true)
  if [ "$CODE" = "302" ]; then
    log "token 桥接已就绪（:${BRIDGE_PORT} 返回 302）"
    BRIDGE_OK=1
    break
  fi
  sleep 1
done
if [ "$BRIDGE_OK" != "1" ]; then
  log "错误：token 桥接没有返回 302（最后状态 HTTP ${CODE:-000}），桥接日志："
  tail -30 /tmp/bridge.log >&2
  shutdown
  exit 1
fi

# ---- Tailscale --------------------------------------------------------------
# 判断 auth key 是不是还没填（空 / compose 里的占位符）。
authkey_is_placeholder() {
  case "$TS_AUTHKEY" in
    ""|*REPLACE*|tskey-auth-xxxx*) return 0 ;;
    *) return 1 ;;
  esac
}

# 从 `tailscale status --json` 里取字段。镜像里有 Node，就用它解析，
# 不为这点事再塞一个 jq 进来。
#   ts_field BackendState / ts_field Self.DNSName / ts_field Self.TailscaleIPs.0
ts_field() {
  tailscale status --json 2>/dev/null | FIELD="$1" node -e '
    let d = "";
    process.stdin.on("data", (c) => (d += c)).on("end", () => {
      try {
        let v = JSON.parse(d);
        for (const k of process.env.FIELD.split(".")) v = v == null ? v : v[k];
        console.log(v == null ? "" : String(v));
      } catch { console.log(""); }
    });' 2>/dev/null
}

TS_STATE_FILE="$TS_STATE_DIR/tailscaled.state"
TS_RUNNING=0

if authkey_is_placeholder && [ ! -s "$TS_STATE_FILE" ]; then
  # 没填 key、也没有历史登录状态：不启动 Tailscale，只跑本地链路。
  # 这样 CI 冒烟测试和本地调试不用准备 auth key 也能验证 dsh + 桥接。
  # 生产部署看到这行，说明 compose 里的 TS_AUTHKEY 还没填。
  warn "=============================================================="
  warn " TS_AUTHKEY 未填写，Tailscale 未启动。"
  warn " dsh 只在容器内 loopback 上运行，tailnet 里访问不到。"
  warn " 在 docker-compose.yml 里填上 tskey-auth-... 后重建容器即可。"
  warn "=============================================================="
else
  if ! is_mountpoint "$TS_STATE_DIR"; then
    warn "$TS_STATE_DIR 不是挂载点，Tailscale 节点身份不会持久化："
    warn "重建容器后会注册成新节点（名字可能变成 ${TS_HOSTNAME}-1、-2...）。"
    warn "建议在 compose 里挂 ./tailscale:/var/lib/tailscale。"
  fi

  mkdir -p "$TS_STATE_DIR" /run/tailscale

  # userspace 是默认；内核模式需要 TUN 设备，拿不到就回退并说明，
  # 而不是让容器直接起不来——Serve 在两种模式下都能工作。
  TUN_ARG="--tun=userspace-networking"
  if [ "$TS_USERSPACE" = "false" ] || [ "$TS_USERSPACE" = "0" ]; then
    if [ -e /dev/net/tun ]; then
      TUN_ARG=""
      log "Tailscale 使用内核 networking（/dev/net/tun）"
    else
      warn "TS_USERSPACE=false 但容器里没有 /dev/net/tun，回退到 userspace networking。"
      warn "要用内核模式，在 compose 里放开 devices 与 cap_add 的注释行。"
    fi
  fi

  # shellcheck disable=SC2086
  tailscaled --state="$TS_STATE_FILE" --statedir="$TS_STATE_DIR" \
    --socket=/run/tailscale/tailscaled.sock --port=41641 $TUN_ARG \
    > /tmp/tailscaled.log 2>&1 &
  TAILSCALED_PID=$!
  log "tailscaled 启动中（pid $TAILSCALED_PID，状态目录 $TS_STATE_DIR）"

  # 等 daemon 就绪。有历史状态时它会自己连上，先给它一点时间，
  # 免得对一个已经登录的节点重复用 auth key 登录
  # （一次性 key 用过就失效，重复登录反而会失败）。
  BACKEND_STATE=""
  for _i in $(seq 1 30); do
    BACKEND_STATE=$(ts_field BackendState)
    case "$BACKEND_STATE" in
      Running|NeedsLogin|NeedsMachineAuth) break ;;
    esac
    sleep 1
  done

  if [ "$BACKEND_STATE" = "Running" ]; then
    log "Tailscale 已用保存的节点身份连上（无需 auth key）"
    # 同步 hostname 等偏好（比如用户改了 compose 里的 TS_HOSTNAME）。
    # 不带 auth key，失败只警告不拦——已经连上的节点不该被这一步拖死。
    # shellcheck disable=SC2086
    if ! tailscale up --hostname="$TS_HOSTNAME" --accept-dns=false \
          --timeout=30s $TS_EXTRA_ARGS > /tmp/tailscale-up.log 2>&1; then
      warn "同步 Tailscale 偏好失败（节点仍在线）："
      tail -10 /tmp/tailscale-up.log >&2
    fi
  elif authkey_is_placeholder; then
    log "错误：有 Tailscale 历史状态但节点未登录（状态：${BACKEND_STATE:-未知}），"
    log "且 TS_AUTHKEY 未填写。请在 docker-compose.yml 里填一个新的 tskey-auth-...。"
    tail -30 /tmp/tailscaled.log >&2
    shutdown
    exit 1
  else
    log "正在用 auth key 加入 tailnet（主机名 $TS_HOSTNAME）..."
    # --accept-dns=false：不让 tailscaled 改容器的 /etc/resolv.conf。
    # ts.net 名字是给 tailnet 里其它设备解析的，容器自己不需要 MagicDNS。
    # shellcheck disable=SC2086
    if ! tailscale up --authkey="$TS_AUTHKEY" --hostname="$TS_HOSTNAME" \
          --accept-dns=false --timeout="${TS_TIMEOUT}s" $TS_EXTRA_ARGS \
          > /tmp/tailscale-up.log 2>&1; then
      log "错误：tailscale up 失败。常见原因：auth key 已过期/被撤销/填错，"
      log "或 tailnet 开了设备审批且这个 key 不是预批准（pre-approved）的。"
      tail -20 /tmp/tailscale-up.log >&2
      tail -20 /tmp/tailscaled.log >&2
      shutdown
      exit 1
    fi
  fi

  # 等到 Running。NeedsMachineAuth 说明 tailnet 要求人工批准新设备。
  for _i in $(seq 1 45); do
    BACKEND_STATE=$(ts_field BackendState)
    [ "$BACKEND_STATE" = "Running" ] && break
    if [ "$BACKEND_STATE" = "NeedsMachineAuth" ]; then
      warn "节点等待人工批准：到 Tailscale 管理后台 Machines 页批准这个设备，"
      warn "或者换一个 pre-approved 的 auth key。等待中..."
    fi
    sleep 2
  done
  if [ "$BACKEND_STATE" != "Running" ]; then
    log "错误：Tailscale 未能连上（状态：${BACKEND_STATE:-未知}），tailscaled 日志："
    tail -40 /tmp/tailscaled.log >&2
    shutdown
    exit 1
  fi
  TS_RUNNING=1

  DNS_NAME=$(ts_field Self.DNSName)
  DNS_NAME="${DNS_NAME%.}"
  TS_IP=$(ts_field Self.TailscaleIPs.0)
  log "Tailscale 已连上：${DNS_NAME:-$TS_HOSTNAME}（${TS_IP:-无 IP}）"

  # ---- Tailscale Serve：把桥接暴露到 tailnet -------------------------------
  # HTTPS 443 是主入口（证书由 Tailscale 自动签发，需要 tailnet 开启
  # MagicDNS + HTTPS certificates，管理后台 DNS 页各点一次）。
  # 同时开 HTTP 80 作为兜底：HTTPS 证书还没启用时，http:// 地址照样能进。
  # 两个都只在 tailnet 内可达，不经过公网，宿主机也不用映射端口。
  SERVE_HTTPS_OK=0
  SERVE_HTTP_OK=0
  if timeout 30 tailscale serve --bg --https=443 \
       "http://127.0.0.1:${BRIDGE_PORT}" > /tmp/serve-https.log 2>&1; then
    SERVE_HTTPS_OK=1
  else
    warn "Tailscale Serve HTTPS 配置失败："
    tail -10 /tmp/serve-https.log >&2
    warn "多半是 tailnet 还没开启 HTTPS certificates："
    warn "管理后台 -> DNS -> MagicDNS 开启，HTTPS Certificates 点 Enable。"
    warn "开启后重启容器即可；在此之前先用下面的 http:// 地址。"
  fi
  if timeout 30 tailscale serve --bg --http=80 \
       "http://127.0.0.1:${BRIDGE_PORT}" > /tmp/serve-http.log 2>&1; then
    SERVE_HTTP_OK=1
  else
    warn "Tailscale Serve HTTP 配置失败："
    tail -10 /tmp/serve-http.log >&2
  fi
  if [ "$SERVE_HTTPS_OK" != "1" ] && [ "$SERVE_HTTP_OK" != "1" ]; then
    log "错误：Tailscale Serve 两个入口都配置失败，tailnet 里将无法访问。"
    shutdown
    exit 1
  fi

  if [ -n "$DNS_NAME" ]; then
    [ "$SERVE_HTTPS_OK" = "1" ] && log "就绪：在 tailnet 里打开 https://${DNS_NAME}/ 即可（不需要 token，不需要域名）"
    [ "$SERVE_HTTP_OK" = "1" ] && log "备用入口：http://${DNS_NAME}/"
  elif [ -n "$TS_IP" ]; then
    warn "没有拿到 ts.net 域名（MagicDNS 可能未开启），先用 IP 访问："
    [ "$SERVE_HTTP_OK" = "1" ] && log "就绪：http://${TS_IP}/"
    warn "开启 MagicDNS 后重启容器，就能用 https://${TS_HOSTNAME}.<tailnet>.ts.net/ 访问。"
  fi
fi

if [ "$TS_RUNNING" != "1" ]; then
  log "就绪（本地模式）：dsh 与 token 桥接已在容器内运行，等待填写 TS_AUTHKEY 后重建容器。"
fi

# ---- 进程监护 --------------------------------------------------------------
PIDS=("$DSH_PID" "$BRIDGE_PID")
[ -n "$TAILSCALED_PID" ] && PIDS+=("$TAILSCALED_PID")
wait -n "${PIDS[@]}"
EXIT=$?
log "有进程退出（$EXIT），正在关闭"
shutdown
exit "$EXIT"
