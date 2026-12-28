# dsh-tailscale-docker：DeepSeek Harness 单容器镜像，Tailscale 内网访问
#
#   浏览器（tailnet 内）
#     -> https://dsh.<tailnet>.ts.net   (Tailscale Serve，自动证书)
#     -> token 桥接（容器内 loopback :8030，Node 实现，自动 token 跳转）
#     -> dsh（容器内 loopback :3080，dsh 的默认端口，需要 launch token）
#
# 容器只做三件事：把 dsh 跑起来、让访问者感知不到 launch token、
# 用 TS_AUTHKEY 把自己注册成 tailnet 里的一个节点。
# 不绑域名、不配证书、不映射宿主机端口——填一个 auth key 就能用。
#
# Tailscale 默认跑 userspace networking，不需要 TUN 设备和 NET_ADMIN；
# 内核模式需要的 iptables / iproute2 也装好了，TS_USERSPACE=false 时用。
FROM node:24-trixie

# ---- 构建参数 --------------------------------------------------------------
# 用来把"这一版镜像到底是什么"写进镜像里，升级出问题时能一眼对上号：
#   docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}'
# CI 会把这里传成解析出的确切 dsh 版本（如 0.3.0-rc.1）再安装，
# 保证镜像标签与实际装入的 dsh 版本一致；本地构建默认跟 next 通道。
ARG DSH_DIST_TAG=next
ARG BUILD_VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown

LABEL org.opencontainers.image.title="dsh-tailscale-docker" \
      org.opencontainers.image.description="DeepSeek Harness 单容器镜像，Tailscale 内网访问，自动处理 launch token" \
      org.opencontainers.image.source="https://github.com/cjjia/dsh-tailscale-docker" \
      org.opencontainers.image.version="${BUILD_VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.licenses="MIT"

ENV TZ=Asia/Shanghai \
    DSH_HOME=/root/.dsh \
    TS_STATE_DIR=/var/lib/tailscale \
    TS_HOSTNAME=dsh \
    DEBIAN_FRONTEND=noninteractive

# curl 用于就绪探测；iptables / iproute2 给 Tailscale 内核模式用
# （userspace 模式用不上，但装上才能让 TS_USERSPACE=false 直接生效）；
# dsh 需要 Node 24。
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
         ca-certificates curl iptables iproute2 \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g "@deepseek-ai/dsh@${DSH_DIST_TAG}" \
    && dsh --version

# Tailscale 二进制取自官方镜像（静态编译，直接拷过来就能跑）。
# 不用 containerboot：它的环境变量约定是为"纯 Tailscale 容器"设计的，
# 这里 entrypoint 自己管 tailscaled 的生命周期，和 dsh / 桥接一起监护。
COPY --from=tailscale/tailscale:stable /usr/local/bin/tailscale /usr/local/bin/tailscale
COPY --from=tailscale/tailscale:stable /usr/local/bin/tailscaled /usr/local/bin/tailscaled

WORKDIR /workspace

COPY entrypoint.sh /usr/local/bin/dsh-entrypoint.sh
COPY token-bridge.js /usr/local/bin/token-bridge.js

RUN chmod +x /usr/local/bin/dsh-entrypoint.sh /usr/local/bin/token-bridge.js \
    && mkdir -p /root/.dsh /workspace /var/lib/tailscale /run/tailscale \
    && node --check /usr/local/bin/token-bridge.js \
    && tailscale version

# 记录实际装进来的 dsh / Tailscale 版本与构建信息，
# 容器里 `cat /etc/dsh-build-info` 可查。
# 注意这里用的是 npm 解析后的真实版本，而不是 dist-tag —— next 会漂移。
RUN DSH_REAL_VERSION="$(dsh --version 2>/dev/null | head -1)" \
    && TS_REAL_VERSION="$(tailscale version 2>/dev/null | head -1)" \
    && printf 'version=%s\ndsh_tag=%s\ndsh_version=%s\ntailscale_version=%s\nbuild_date=%s\nvcs_ref=%s\n' \
         "${BUILD_VERSION}" "${DSH_DIST_TAG}" "${DSH_REAL_VERSION}" \
         "${TS_REAL_VERSION}" "${BUILD_DATE}" "${VCS_REF}" > /etc/dsh-build-info \
    && cat /etc/dsh-build-info

# 不 EXPOSE 任何端口：dsh（3080）和 token 桥接（8030）都只绑容器内
# loopback，唯一入口是 Tailscale Serve 的 ts.net 地址。
# 宿主机上不需要、也不应该映射端口。

ENTRYPOINT ["/usr/local/bin/dsh-entrypoint.sh"]
