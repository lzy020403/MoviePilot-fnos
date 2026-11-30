#!/usr/bin/env node
/**
 * fnOS unified-gateway reverse proxy for MoviePilot.
 * Listens on Unix socket; strips GATEWAY_PREFIX; forwards to loopback frontend.
 * While upstream is not ready, returns a lightweight loading page (auto-refresh)
 * instead of a hard 502 — avoids false "无法启用" / blank iframe during boot.
 */
"use strict";

const http = require("http");
const fs = require("fs");
const path = require("path");

const SOCKET_PATH = process.env.SOCKET_PATH || path.join(process.cwd(), "app.sock");
const GATEWAY_PREFIX = (process.env.GATEWAY_PREFIX || "/app/moviepilot").replace(/\/$/, "") || "/app/moviepilot";
const UPSTREAM_HOST = process.env.UPSTREAM_HOST || "127.0.0.1";
const UPSTREAM_PORT = Number(process.env.UPSTREAM_PORT || process.env.NGINX_PORT || 3000);
const TRIM_HEADERS = [
  "x-trim-userid",
  "x-trim-uid",
  "x-trim-username",
  "x-trim-isadmin",
];

function stripPrefix(urlPath) {
  if (urlPath === GATEWAY_PREFIX) return "/";
  if (urlPath.startsWith(GATEWAY_PREFIX + "/")) {
    const rest = urlPath.slice(GATEWAY_PREFIX.length);
    return rest || "/";
  }
  return null;
}

function forwardTrimHeaders(reqHeaders, outHeaders) {
  for (const name of TRIM_HEADERS) {
    const value = reqHeaders[name];
    if (value != null && value !== "") {
      outHeaders[name] = value;
    }
  }
}

function wantsHtml(req) {
  const accept = String(req.headers.accept || "");
  const url = req.url || "/";
  if (url.includes("/api/") || url.includes("/ws") || url.includes(".js") || url.includes(".css")) {
    return false;
  }
  return accept.includes("text/html") || accept === "" || accept === "*/*";
}

function loadingPage() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8"/>
  <meta http-equiv="refresh" content="2"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>MoviePilot 启动中</title>
  <style>
    body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
      font-family:system-ui,sans-serif;background:#0f1419;color:#e7ecf3}
    .box{text-align:center;padding:2rem}
    .spin{width:28px;height:28px;border:3px solid #3a4553;border-top-color:#7db7ff;
      border-radius:50%;margin:0 auto 1rem;animation:r 0.8s linear infinite}
    @keyframes r{to{transform:rotate(360deg)}}
    p{opacity:.8;margin:.4rem 0}
  </style>
</head>
<body>
  <div class="box">
    <div class="spin"></div>
    <h1 style="font-size:1.1rem;font-weight:600;margin:0 0 .5rem">MoviePilot 正在启动</h1>
    <p>首次启动或资源更新时可能需要一两分钟</p>
    <p>页面将自动刷新…</p>
  </div>
  <script>setTimeout(function(){location.reload()},2000)</script>
</body>
</html>`;
}

function sendLoading(res) {
  const body = loadingPage();
  res.writeHead(200, {
    "Content-Type": "text/html; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function sendUpstreamError(req, res, err) {
  if (wantsHtml(req)) {
    sendLoading(res);
    return;
  }
  if (!res.headersSent) {
    res.writeHead(502, { "Content-Type": "text/plain; charset=utf-8" });
  }
  res.end(`upstream error: ${err.message}`);
}

function proxy(req, res) {
  const incoming = req.url || "/";
  const qIndex = incoming.indexOf("?");
  const pathname = qIndex >= 0 ? incoming.slice(0, qIndex) : incoming;
  const search = qIndex >= 0 ? incoming.slice(qIndex) : "";

  if (pathname === GATEWAY_PREFIX) {
    res.writeHead(302, { Location: GATEWAY_PREFIX + "/" + search });
    res.end();
    return;
  }

  // Ready probe used by status / external checks.
  if (pathname === GATEWAY_PREFIX + "/fnos-ready" || pathname === "/fnos-ready") {
    const probe = http.request(
      {
        host: UPSTREAM_HOST,
        port: UPSTREAM_PORT,
        path: "/api/v1/system/env?token=moviepilot",
        method: "GET",
        timeout: 1500,
      },
      (upRes) => {
        const ok = (upRes.statusCode || 500) < 500;
        res.writeHead(ok ? 200 : 503, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ready: ok, status: upRes.statusCode }));
        upRes.resume();
      }
    );
    probe.on("error", () => {
      res.writeHead(503, { "Content-Type": "application/json; charset=utf-8" });
      res.end(JSON.stringify({ ready: false }));
    });
    probe.end();
    return;
  }

  const stripped = stripPrefix(pathname);
  if (stripped == null) {
    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
    res.end("Not found (outside gateway prefix)");
    return;
  }

  const headers = { ...req.headers, host: `${UPSTREAM_HOST}:${UPSTREAM_PORT}` };
  delete headers["connection"];
  forwardTrimHeaders(req.headers, headers);

  const upstream = http.request(
    {
      host: UPSTREAM_HOST,
      port: UPSTREAM_PORT,
      path: stripped + search,
      method: req.method,
      headers,
    },
    (upRes) => {
      res.writeHead(upRes.statusCode || 502, upRes.headers);
      upRes.pipe(res);
    }
  );
  upstream.on("error", (err) => sendUpstreamError(req, res, err));
  req.pipe(upstream);
}

function listen() {
  try {
    if (fs.existsSync(SOCKET_PATH)) fs.unlinkSync(SOCKET_PATH);
  } catch (_) {
    /* ignore */
  }

  const server = http.createServer(proxy);
  server.on("upgrade", (req, socket, head) => {
    const incoming = req.url || "/";
    const qIndex = incoming.indexOf("?");
    const pathname = qIndex >= 0 ? incoming.slice(0, qIndex) : incoming;
    const search = qIndex >= 0 ? incoming.slice(qIndex) : "";
    const stripped = stripPrefix(pathname);
    if (stripped == null) {
      socket.destroy();
      return;
    }
    const headers = { ...req.headers, host: `${UPSTREAM_HOST}:${UPSTREAM_PORT}` };
    forwardTrimHeaders(req.headers, headers);
    const upReq = http.request({
      host: UPSTREAM_HOST,
      port: UPSTREAM_PORT,
      path: stripped + search,
      method: req.method,
      headers,
    });
    upReq.on("upgrade", (upRes, upSocket, upHead) => {
      socket.write(
        `HTTP/1.1 101 Switching Protocols\r\n` +
          Object.keys(upRes.headers)
            .map((k) => `${k}: ${upRes.headers[k]}\r\n`)
            .join("") +
          `\r\n`
      );
      if (upHead && upHead.length) socket.write(upHead);
      upSocket.pipe(socket);
      socket.pipe(upSocket);
    });
    upReq.on("error", () => socket.destroy());
    upReq.end();
  });

  server.listen(SOCKET_PATH, () => {
    try {
      fs.chmodSync(SOCKET_PATH, 0o777);
    } catch (_) {
      /* ignore */
    }
    console.log(
      `moviepilot gateway on ${SOCKET_PATH} prefix=${GATEWAY_PREFIX} -> http://${UPSTREAM_HOST}:${UPSTREAM_PORT}`
    );
  });
}

listen();
