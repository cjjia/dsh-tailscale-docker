#!/usr/bin/env node
// token 桥接：只监听容器内 loopback，由 Tailscale Serve 转发进来。
//
//   浏览器（tailnet 内）
//     -> https://dsh.<tailnet>.ts.net   (Tailscale Serve，终止 TLS)
//     -> 本桥接 127.0.0.1:8030
//     -> dsh 127.0.0.1:3080（需要 launch token）
//
// 为什么还需要这一层：Tailscale Serve 只能把请求原样转发给本地端口，
// 它不会帮浏览器带上 dsh 的 launch token，也不会改写 Host。
// 直接把 Serve 指向 dsh 的话，无 token 访问会吃 401，/api 还会因为
// Host 是 ts.net 域名被 dsh 的浏览器信任校验拒绝（403）。
// 所以这里做和旧版 Caddy 桥接完全一样的三件事，只是换成镜像里
// 本来就有的 Node 实现，不再引入额外的反代二进制：
//
//   1. 请求已带 ?token=...        -> 透传，dsh 用它换 cookie 并 303 跳转
//   2. 请求无 token 且 dsh 返回 401 -> 302 到带 token 的绝对 URL，
//      浏览器拿到 cookie 后落到应用页面，用户全程不用碰 token
//   3. 其余请求（含已带 cookie 的）-> 透传
//
// 转发时把 Host 改写为 127.0.0.1 并删除 Origin/Referer，
// 这样 dsh 的 /api 信任校验才会放行，ts.net 域名是什么都不影响。
//
// 本进程只绑 loopback（BRIDGE_BIND 默认 127.0.0.1），宿主机和局域网
// 都连不到它；唯一的入口是 Tailscale Serve，也就是只有 tailnet 内的
// 设备能访问。不要把 BRIDGE_BIND 改成 0.0.0.0 并映射端口到公网——
// 那等于把免 token 的 dsh 直接暴露出去。
'use strict';

const http = require('http');
const net = require('net');

const DSH_PORT = Number(process.env.DSH_PORT || 3080);
const BRIDGE_PORT = Number(process.env.BRIDGE_PORT || 8030);
const BRIDGE_BIND = process.env.BRIDGE_BIND || '127.0.0.1';
const TOKEN = process.env.DSH_LAUNCH_TOKEN || '';

if (!TOKEN) {
  console.error('token-bridge: 缺少 DSH_LAUNCH_TOKEN，拒绝启动');
  process.exit(1);
}

// 逐跳头（hop-by-hop）不能转发，Node 自己会处理连接层面的事。
const HOP_BY_HOP = new Set([
  'connection',
  'keep-alive',
  'proxy-connection',
  'te',
  'trailer',
  'transfer-encoding',
]);

function upstreamHeaders(req, { upgrade = false } = {}) {
  const headers = {};
  for (const [name, value] of Object.entries(req.headers)) {
    const lower = name.toLowerCase();
    if (HOP_BY_HOP.has(lower)) continue;
    // Origin/Referer 里是 ts.net 域名，带过去会触发 dsh 的信任校验。
    if (lower === 'origin' || lower === 'referer') continue;
    if (lower === 'host') continue;
    if (!upgrade && lower === 'upgrade') continue;
    headers[name] = value;
  }
  headers.host = `127.0.0.1:${DSH_PORT}`;
  if (!headers['x-forwarded-for'] && req.socket.remoteAddress) {
    headers['x-forwarded-for'] = req.socket.remoteAddress;
  }
  headers['x-forwarded-proto'] = requestScheme(req);
  return headers;
}

// 跳转必须用绝对 URL（旧版 Caddy 桥接实测的坑，相对路径会出问题），
// 所以要知道浏览器实际用的 scheme + host。
// 经 Tailscale Serve 进来的请求 Host 是 <name>.<tailnet>.ts.net，
// scheme 是 https（Serve 终止 TLS）；Serve 也会带 X-Forwarded-Proto。
// 本地直连桥接做测试时没有这些信息，按 http 处理。
function requestScheme(req) {
  const forwarded = req.headers['x-forwarded-proto'];
  if (forwarded) return String(forwarded).split(',')[0].trim();
  const host = req.headers.host || '';
  if (host.endsWith('.ts.net') || host.includes('.ts.net:')) return 'https';
  return 'http';
}

function hasToken(req) {
  try {
    return new URL(req.url, 'http://bridge').searchParams.has('token');
  } catch {
    return false;
  }
}

const server = http.createServer((req, res) => {
  const upstream = http.request(
    {
      host: '127.0.0.1',
      port: DSH_PORT,
      method: req.method,
      path: req.url,
      headers: upstreamHeaders(req),
    },
    (upRes) => {
      if (upRes.statusCode === 401 && !hasToken(req)) {
        // 无 token 且 dsh 要求认证：跳到带 token 的地址，
        // dsh 会下发 30 天 cookie 并 303 回干净的 /。
        upRes.resume(); // 丢弃 401 的响应体
        const host = req.headers.host || `127.0.0.1:${BRIDGE_PORT}`;
        res.writeHead(302, {
          location: `${requestScheme(req)}://${host}/?token=${encodeURIComponent(TOKEN)}`,
          'cache-control': 'no-store',
        });
        res.end();
        return;
      }
      const headers = {};
      for (const [name, value] of Object.entries(upRes.headers)) {
        if (HOP_BY_HOP.has(name.toLowerCase())) continue;
        headers[name] = value;
      }
      res.writeHead(upRes.statusCode, headers);
      upRes.pipe(res);
    },
  );

  upstream.on('error', (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { 'content-type': 'text/plain; charset=utf-8' });
    }
    res.end(`dsh upstream unavailable: ${err.code || err.message}\n`);
  });
  req.on('aborted', () => upstream.destroy());
  res.on('close', () => {
    if (!res.writableEnded) upstream.destroy();
  });
  req.pipe(upstream);
});

// WebSocket（dsh 的终端/实时输出）：升级请求不能走上面的普通代理，
// 直接和 dsh 建一条 TCP 连接，把改写过 Host 的请求头写过去后双向透传。
// 浏览器在打开页面时已经拿到 cookie，升级请求会带上，dsh 自己校验。
server.on('upgrade', (req, socket, head) => {
  const upstream = net.connect(DSH_PORT, '127.0.0.1', () => {
    const headers = upstreamHeaders(req, { upgrade: true });
    headers.connection = 'Upgrade';
    let raw = `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n`;
    for (const [name, value] of Object.entries(headers)) {
      if (Array.isArray(value)) {
        for (const v of value) raw += `${name}: ${v}\r\n`;
      } else {
        raw += `${name}: ${value}\r\n`;
      }
    }
    raw += '\r\n';
    upstream.write(raw);
    if (head && head.length) upstream.write(head);
    upstream.pipe(socket);
    socket.pipe(upstream);
  });
  upstream.on('error', () => socket.destroy());
  socket.on('error', () => upstream.destroy());
});

// dsh 有长连接（SSE / 终端），别让 Node 的默认超时把它们掐掉。
server.requestTimeout = 0;
server.headersTimeout = 60_000;
server.keepAliveTimeout = 75_000;

server.listen(BRIDGE_PORT, BRIDGE_BIND, () => {
  console.log(`token-bridge: 监听 ${BRIDGE_BIND}:${BRIDGE_PORT} -> dsh 127.0.0.1:${DSH_PORT}`);
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    server.close(() => process.exit(0));
    // 长连接不该拖住容器停止，超时就强制退出。
    setTimeout(() => process.exit(0), 3000).unref();
  });
}
