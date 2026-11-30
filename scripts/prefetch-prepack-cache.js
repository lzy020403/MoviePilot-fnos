/**
 * Prefetch GitHub-heavy artifacts on Windows into project cache:
 *   moviepilot-fnos/.cache/prepack/
 *
 * remote-build copies this into the temp pack's app/prepack-cache before prepack,
 * so fnOS does not re-download frontend / resources / node from GitHub.
 *
 * Also tries ghproxy mirrors when direct GitHub is slow.
 *
 * Env: SKIP_PREFETCH=1 to skip; GITHUB_PROXY=https://ghfast.top/ to force a proxy prefix
 */
const fs = require("fs");
const path = require("path");
const { spawnSync } = require("child_process");

const root = path.join(__dirname, "..");
const cacheDir = path.join(root, ".cache", "prepack");
const legacyCacheDir = path.join(root, "fnos", "app", "prepack-cache");
const NODE_VER = process.env.NODE_VER || "20.12.1";
const GITHUB_PROXY = process.env.GITHUB_PROXY
  ? process.env.GITHUB_PROXY.replace(/\/?$/, "/")
  : "";
const PROXY_PREFIXES = [
  GITHUB_PROXY,
  "https://gh-proxy.com/",
  "https://ghproxy.net/",
  "https://gh.llkk.cc/",
  "https://ghfast.top/",
  "https://mirror.ghproxy.com/",
  ""
].filter((v, i, a) => Boolean(v !== undefined && v !== null) && a.indexOf(v) === i);

function log(msg) {
  console.log(msg);
}

function withProxies(url) {
  if (!/^https:\/\/(github\.com|api\.github\.com)\//i.test(url)) {
    return [url];
  }
  const out = [];
  for (const prefix of PROXY_PREFIXES) {
    out.push(prefix ? `${prefix}${url}` : url);
  }
  return out;
}

function curl(url, dest) {
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  if (fs.existsSync(dest) && fs.statSync(dest).size > 1024) {
    log(`  reuse ${path.relative(root, dest)} (${fs.statSync(dest).size} bytes)`);
    return;
  }
  const candidates = withProxies(url);
  let lastErr;
  for (const candidate of candidates) {
    const tmp = `${dest}.partial`;
    log(`  download ${candidate}`);
    const r = spawnSync(
      "curl.exe",
      [
        "--ssl-no-revoke",
        "-fL",
        "--retry",
        "2",
        "--retry-delay",
        "2",
        "--connect-timeout",
        "20",
        "--max-time",
        "1200",
        "-C",
        "-",
        "-o",
        tmp,
        candidate
      ],
      { stdio: "inherit", shell: false }
    );
    if (r.status === 0 && fs.existsSync(tmp) && fs.statSync(tmp).size > 1024) {
      fs.renameSync(tmp, dest);
      log(`  saved ${path.relative(root, dest)} (${fs.statSync(dest).size} bytes)`);
      return;
    }
    lastErr = new Error(`curl failed (${r.status}): ${candidate}`);
    try {
      fs.unlinkSync(tmp);
    } catch (_) {
      /* ignore */
    }
  }
  throw lastErr || new Error(`download failed: ${url}`);
}

function readFrontendVersion() {
  const text = fs.readFileSync(path.join(root, "version.py"), "utf8");
  const m = text.match(/FRONTEND_VERSION\s*=\s*['"]([^'"]+)['"]/);
  if (!m) throw new Error("FRONTEND_VERSION not found in version.py");
  return m[1];
}

function prefetchFrontend(tag) {
  log(`==> frontend ${tag}`);
  const api = `https://api.github.com/repos/jxxghp/MoviePilot-Frontend/releases/tags/${tag}`;
  const metaPath = path.join(cacheDir, "frontend-release.json");
  curl(api, metaPath);
  const meta = JSON.parse(fs.readFileSync(metaPath, "utf8"));
  const asset = (meta.assets || []).find((a) => a.name === "dist.zip");
  if (!asset?.browser_download_url) {
    throw new Error(`dist.zip not found for frontend ${tag}`);
  }
  curl(asset.browser_download_url, path.join(cacheDir, "frontend-dist.zip"));
  fs.writeFileSync(path.join(cacheDir, "frontend-version.txt"), `${tag}\n`);
}

function prefetchNode() {
  log(`==> node linux ${NODE_VER}`);
  const name = `node-v${NODE_VER}-linux-x64.tar.xz`;
  const mirrors = [
    `https://npmmirror.com/mirrors/node/v${NODE_VER}/${name}`,
    `https://nodejs.org/dist/v${NODE_VER}/${name}`
  ];
  const dest = path.join(cacheDir, name);
  let lastErr;
  for (const url of mirrors) {
    try {
      curl(url, dest);
      lastErr = null;
      break;
    } catch (err) {
      lastErr = err;
      try {
        fs.unlinkSync(dest);
      } catch (_) {
        /* ignore */
      }
    }
  }
  if (lastErr) throw lastErr;
  fs.writeFileSync(path.join(cacheDir, "node-version.txt"), `${NODE_VER}\n`);
}

function prefetchResources() {
  log("==> MoviePilot-Resources main.zip");
  curl(
    "https://github.com/jxxghp/MoviePilot-Resources/archive/refs/heads/main.zip",
    path.join(cacheDir, "resources-main.zip")
  );
}

function syncLegacyAlias() {
  // Keep old path working for any local docs/scripts that still point at it.
  fs.mkdirSync(legacyCacheDir, { recursive: true });
  for (const name of fs.readdirSync(cacheDir)) {
    const src = path.join(cacheDir, name);
    const dst = path.join(legacyCacheDir, name);
    if (fs.statSync(src).isFile()) {
      fs.copyFileSync(src, dst);
    }
  }
}

function writeManifest() {
  const manifest = {
    createdAt: new Date().toISOString(),
    frontend: fs.readFileSync(path.join(cacheDir, "frontend-version.txt"), "utf8").trim(),
    node: fs.readFileSync(path.join(cacheDir, "node-version.txt"), "utf8").trim(),
    files: fs.readdirSync(cacheDir)
  };
  fs.writeFileSync(
    path.join(cacheDir, "manifest.json"),
    JSON.stringify(manifest, null, 2) + "\n"
  );
  log("==> prepack-cache ready:", cacheDir);
  log(JSON.stringify(manifest, null, 2));
}

function main() {
  if (process.env.SKIP_PREFETCH === "1") {
    log("SKIP_PREFETCH=1");
    return;
  }
  fs.mkdirSync(cacheDir, { recursive: true });
  const fe = readFrontendVersion();
  prefetchFrontend(fe);
  prefetchNode();
  prefetchResources();
  syncLegacyAlias();
  writeManifest();
}

main();
