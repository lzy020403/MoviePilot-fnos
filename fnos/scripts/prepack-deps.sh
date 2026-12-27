#!/bin/bash
# Run on fnOS (Linux) before fnpack: bake venv / frontend / resources / cloakbrowser.
# Prefer China mirrors (Aliyun / Tsinghua / npmmirror) for PyPI and npm.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PACK_ROOT="$(cd "${PACK_ROOT:-${SCRIPT_DIR}/..}" && pwd)"
SERVER="${PACK_ROOT}/app/server"
PYBIN="${PACK_ROOT}/app/runtime/python/bin/python3"

# Override with env if needed:
#   PIP_PROXY=https://pypi.tuna.tsinghua.edu.cn/simple
#   NPM_REGISTRY=https://registry.npmmirror.com
# Tsinghua tends to be more reliable for large wheels on some NAS links.
PIP_PROXY="${PIP_PROXY:-https://pypi.tuna.tsinghua.edu.cn/simple}"
NPM_REGISTRY="${NPM_REGISTRY:-https://registry.npmmirror.com}"

if [ ! -x "${PYBIN}" ]; then
  echo "bundled python missing: ${PYBIN}" >&2
  exit 1
fi
if [ ! -x "${SERVER}/moviepilot" ]; then
  echo "moviepilot CLI missing: ${SERVER}/moviepilot" >&2
  exit 1
fi

WORK=""
cleanup() {
  if [ -n "${WORK}" ] && [ -d "${WORK}" ]; then
    rm -rf "${WORK}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Install in place when already on a data volume (avoid staging onto tiny root /tmp).
if [[ "${PACK_ROOT}" == /tmp/* || "${PACK_ROOT}" == /vol1/* || "${PACK_ROOT}" == /vol2/* || "${PACK_ROOT}" == /vol3/* ]]; then
  echo "==> pack already on local disk; install in place (${PACK_ROOT})"
  LOCAL_SERVER="${SERVER}"
  LOCAL_PYBIN="${PYBIN}"
  WORK_HOME="${PACK_ROOT}/.prepack-home"
  CONFIG_DIR="${PACK_ROOT}/.prepack-config"
  CLOAK_DIR="${LOCAL_SERVER}/.cloakbrowser"
else
  # Prefer data volume for staging; never default to root /tmp.
  WORK="${PREPACK_WORKDIR:-${FPK_BUILD_ROOT:-/vol1/1000/moviepilot-fpk-build}/prepack-$$}"
  echo "==> stage pack to data volume ${WORK}"
  rm -rf "${WORK}"
  mkdir -p "${WORK}/server" "${WORK}/runtime"
  tar -C "${SERVER}" \
    --exclude='./venv' \
    --exclude='./public' \
    --exclude='./.runtime' \
    --exclude='./.cloakbrowser' \
    -cf - . | tar -C "${WORK}/server" -xf -
  cp -a "${PACK_ROOT}/app/runtime/python" "${WORK}/runtime/python"
  LOCAL_SERVER="${WORK}/server"
  LOCAL_PYBIN="${WORK}/runtime/python/bin/python3"
  WORK_HOME="${WORK}/home"
  CONFIG_DIR="${WORK}/config"
  CLOAK_DIR="${LOCAL_SERVER}/.cloakbrowser"
fi

# Persist heavy caches across builds. Prefer project .cache/ when
# PREPACK_CACHE_ROOT / CLOAK_CACHE_PERSIST / UV_CACHE_PERSIST are set by remote-build.
PREPACK_CACHE_ROOT="${PREPACK_CACHE_ROOT:-}"
if [ -n "${PREPACK_CACHE_ROOT}" ]; then
  CLOAK_CACHE="${CLOAK_CACHE_PERSIST:-${PREPACK_CACHE_ROOT}/cloakbrowser}"
  CACHE_ROOT="${UV_CACHE_PERSIST:-${PREPACK_CACHE_ROOT}/uv}"
  PROJECT_PREPACK="${PREPACK_CACHE_ROOT}/prepack"
  PROJECT_TOOLS="${PREPACK_CACHE_ROOT}/tools"
else
  CLOAK_CACHE="${CLOAK_CACHE_PERSIST:-/tmp/moviepilot-cloak-cache}"
  CACHE_ROOT="${UV_CACHE_PERSIST:-/tmp/moviepilot-uv-cache}"
  PROJECT_PREPACK="/tmp/moviepilot-prepack-artifacts"
  PROJECT_TOOLS="/tmp/moviepilot-tools-cache"
fi
test -x "${LOCAL_PYBIN}"
mkdir -p "${WORK_HOME}" "${CONFIG_DIR}" "${CLOAK_DIR}" \
  "${CLOAK_CACHE}" "${CACHE_ROOT}/uv" "${CACHE_ROOT}/packages" \
  "${PROJECT_PREPACK}" "${PROJECT_TOOLS}" \
  "${PACK_ROOT}/app/prepack-cache"

# LAN GitHub accelerator. Prefer user-specified 6780, then the currently open 7890.
detect_github_proxy() {
  if [ -n "${GITHUB_DOWNLOAD_PROXY:-}" ]; then
    echo "${GITHUB_DOWNLOAD_PROXY}"
    return 0
  fi
  local host port
  for hostport in "192.168.2.2:6780" "192.168.2.2:7890"; do
    host="${hostport%:*}"
    port="${hostport#*:}"
    if timeout 1 bash -c "echo >/dev/tcp/${host}/${port}" 2>/dev/null; then
      echo "http://${hostport}"
      return 0
    fi
  done
  echo ""
}

GITHUB_DOWNLOAD_PROXY="$(detect_github_proxy)"
if [ -n "${GITHUB_DOWNLOAD_PROXY}" ]; then
  echo "==> GitHub download proxy: ${GITHUB_DOWNLOAD_PROXY}"
  export GITHUB_DOWNLOAD_PROXY
else
  echo "==> GitHub download proxy: none"
fi

# Download url list into dest (first success wins). Prefer curl via LAN proxy.
download_cached() {
  local dest="$1"
  shift
  local tmp="${dest}.partial"
  local url
  local curl_proxy=()
  if [ -f "${dest}" ] && [ "$(stat -c%s "${dest}" 2>/dev/null || echo 0)" -gt 1024 ]; then
    echo "  reuse $(basename "${dest}") ($(du -h "${dest}" | awk '{print $1}'))"
    return 0
  fi
  rm -f "${tmp}"
  if [ -n "${GITHUB_DOWNLOAD_PROXY}" ]; then
    curl_proxy=(-x "${GITHUB_DOWNLOAD_PROXY}")
  fi
  for url in "$@"; do
    echo "  try ${url}"
    if curl -fL --connect-timeout 20 --retry 2 --retry-delay 2 --max-time 900 \
        "${curl_proxy[@]}" -o "${tmp}" "${url}"; then
      if [ -f "${tmp}" ] && [ "$(stat -c%s "${tmp}")" -gt 1024 ]; then
        mv -f "${tmp}" "${dest}"
        echo "  saved $(basename "${dest}") ($(du -h "${dest}" | awk '{print $1}'))"
        return 0
      fi
    fi
    rm -f "${tmp}" || true
    if command -v aria2c >/dev/null 2>&1; then
      local aria_proxy=()
      if [ -n "${GITHUB_DOWNLOAD_PROXY}" ]; then
        aria_proxy=(--all-proxy="${GITHUB_DOWNLOAD_PROXY}")
      fi
      if aria2c -x 8 -s 8 -k 1M --connect-timeout=20 --timeout=60 --max-tries=2 \
          --allow-overwrite=true --auto-file-renaming=false \
          "${aria_proxy[@]}" \
          -d "$(dirname "${tmp}")" -o "$(basename "${tmp}")" "${url}"; then
        if [ -f "${tmp}" ] && [ "$(stat -c%s "${tmp}")" -gt 1024 ]; then
          mv -f "${tmp}" "${dest}"
          echo "  saved $(basename "${dest}") ($(du -h "${dest}" | awk '{print $1}'))"
          return 0
        fi
      fi
      rm -f "${tmp}" || true
    fi
  done
  echo "  download failed for $(basename "${dest}")" >&2
  return 1
}

github_urls() {
  local url="$1"
  # Direct GitHub first when LAN proxy is available; mirrors often stall.
  echo "${url}"
  echo "https://gh-proxy.com/${url}"
  echo "https://ghproxy.net/${url}"
  echo "https://gh.llkk.cc/${url}"
  echo "https://ghfast.top/${url}"
}

export HOME="${WORK_HOME}"
export PATH="${WORK_HOME}/.local/bin:$(dirname "${LOCAL_PYBIN}"):${PATH}"
export CONFIG_DIR
export MOVIEPILOT_CONFIG_DIR="${CONFIG_DIR}"
# Install Chromium into persistent project cache, then copy into the pack payload.
export CLOAKBROWSER_CACHE_DIR="${CLOAK_CACHE}"
export UV_CACHE_DIR="${CACHE_ROOT}/uv"
export PACKAGE_CACHE_ROOT="${CACHE_ROOT}/packages"
echo "==> persist caches: cloak=${CLOAK_CACHE} uv=${UV_CACHE_DIR} prepack=${PROJECT_PREPACK} tools=${PROJECT_TOOLS}"

# Use China mirrors. Prefer --frozen (not --locked): mirror indexes can make
# `uv sync --locked` claim the lockfile needs updating even when hashes match.
export PIP_PROXY
export UV_DEFAULT_INDEX="${PIP_PROXY}"
export npm_config_registry="${NPM_REGISTRY}"

echo "==> mirrors: PIP_PROXY=${PIP_PROXY}"
echo "==> mirrors: npm=${NPM_REGISTRY}"

if [ -f /etc/ssl/certs/ca-certificates.crt ]; then
  export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
fi

# Prefer cached uv binary to skip astral.sh every build.
mkdir -p "${WORK_HOME}/.local/bin" "${PROJECT_TOOLS}"
# NAS ACL can leave mode 000; chmod before -x tests.
chmod u+rwx "${PROJECT_TOOLS}/uv" "${PROJECT_TOOLS}/uvx" 2>/dev/null || true
install_uv_from_tgz() {
  local tgz="$1"
  local extract_dir
  extract_dir="$(mktemp -d /tmp/mp-uv-extract.XXXXXX)"
  echo "==> extract uv from $(basename "${tgz}") -> ${extract_dir}"
  tar -xzf "${tgz}" -C "${extract_dir}"
  # tarball layout: uv-x86_64-unknown-linux-gnu/{uv,uvx}
  local found_uv found_uvx
  found_uv="$(find "${extract_dir}" -type f -name uv | head -n 1 || true)"
  found_uvx="$(find "${extract_dir}" -type f -name uvx | head -n 1 || true)"
  if [ -z "${found_uv}" ]; then
    echo "uv binary missing inside ${tgz}" >&2
    rm -rf "${extract_dir}"
    return 1
  fi
  cp -f "${found_uv}" "${WORK_HOME}/.local/bin/uv"
  chmod +x "${WORK_HOME}/.local/bin/uv"
  cp -f "${found_uv}" "${PROJECT_TOOLS}/uv" 2>/dev/null || true
  chmod +x "${PROJECT_TOOLS}/uv" 2>/dev/null || true
  if [ -n "${found_uvx}" ]; then
    cp -f "${found_uvx}" "${WORK_HOME}/.local/bin/uvx"
    chmod +x "${WORK_HOME}/.local/bin/uvx"
    cp -f "${found_uvx}" "${PROJECT_TOOLS}/uvx" 2>/dev/null || true
    chmod +x "${PROJECT_TOOLS}/uvx" 2>/dev/null || true
  fi
  rm -rf "${extract_dir}"
  "${WORK_HOME}/.local/bin/uv" --version
}

if [ -f "${PROJECT_TOOLS}/uv" ]; then
  echo "==> reuse cached uv (${PROJECT_TOOLS}/uv)"
  cp -f "${PROJECT_TOOLS}/uv" "${WORK_HOME}/.local/bin/uv"
  chmod +x "${WORK_HOME}/.local/bin/uv"
  if [ -f "${PROJECT_TOOLS}/uvx" ]; then
    cp -f "${PROJECT_TOOLS}/uvx" "${WORK_HOME}/.local/bin/uvx"
    chmod +x "${WORK_HOME}/.local/bin/uvx"
  fi
elif ! command -v uv >/dev/null 2>&1; then
  echo "==> install uv (then cache into ${PROJECT_TOOLS})"
  UV_TGZ="${PROJECT_TOOLS}/uv-x86_64-unknown-linux-gnu.tar.gz"
  UV_VER="${UV_VERSION:-0.13.9}"
  UV_URL="https://github.com/astral-sh/uv/releases/download/${UV_VER}/uv-x86_64-unknown-linux-gnu.tar.gz"
  if download_cached "${UV_TGZ}" $(github_urls "${UV_URL}"); then
    install_uv_from_tgz "${UV_TGZ}"
  elif curl -fsSL https://astral.sh/uv/install.sh | sh; then
    if [ -x "${WORK_HOME}/.local/bin/uv" ]; then
      cp -f "${WORK_HOME}/.local/bin/uv" "${PROJECT_TOOLS}/uv" 2>/dev/null || true
      chmod +x "${PROJECT_TOOLS}/uv" 2>/dev/null || true
    fi
  else
    echo "failed to download/install uv" >&2
    exit 1
  fi
fi
export PATH="${WORK_HOME}/.local/bin:${PATH}"
if ! command -v uv >/dev/null 2>&1; then
  echo "uv not on PATH after install (PATH=${PATH})" >&2
  ls -la "${WORK_HOME}/.local/bin" "${PROJECT_TOOLS}" 2>/dev/null || true
  exit 1
fi
UV_BIN="$(command -v uv)"
echo "==> uv ok: ${UV_BIN} ($("${UV_BIN}" --version 2>/dev/null || true))"
# Always refresh tool cache from whatever we ended up using.
if [ -x "${UV_BIN}" ]; then
  cp -f "${UV_BIN}" "${PROJECT_TOOLS}/uv" 2>/dev/null || true
  chmod +x "${PROJECT_TOOLS}/uv" 2>/dev/null || true
fi

chmod +x "${LOCAL_SERVER}/moviepilot" 2>/dev/null || true
cd "${LOCAL_SERVER}"

echo "==> uv sync --frozen via China mirror"
rm -rf venv
"${UV_BIN}" venv --python "${LOCAL_PYBIN}" venv
export UV_HTTP_TIMEOUT="${UV_HTTP_TIMEOUT:-300}"
export UV_CONCURRENT_DOWNLOADS="${UV_CONCURRENT_DOWNLOADS:-4}"
# vol3 cache <-> /tmp venv is cross-filesystem; hardlink breaks (playwright RECORD EACCES).
export UV_LINK_MODE="${UV_LINK_MODE:-copy}"
# NAS ACL sometimes leaves cache dirs mode 000 in ls; ensure uv can read them.
chmod -R u+rwX "${UV_CACHE_DIR}" 2>/dev/null || true
set +e
UV_PROJECT_ENVIRONMENT="${LOCAL_SERVER}/venv" \
  timeout 50m "${UV_BIN}" sync \
    --project "${LOCAL_SERVER}" \
    --frozen \
    --no-dev \
    --no-install-project \
    --python "${LOCAL_PYBIN}" \
    --link-mode "${UV_LINK_MODE}" \
    --default-index "${PIP_PROXY}"
SYNC_RC=$?
set -e
if [ "${SYNC_RC}" -ne 0 ]; then
  echo "uv sync failed rc=${SYNC_RC}, retry once with Aliyun mirror..."
  UV_PROJECT_ENVIRONMENT="${LOCAL_SERVER}/venv" \
    timeout 50m "${UV_BIN}" sync \
      --project "${LOCAL_SERVER}" \
      --frozen \
      --no-dev \
      --no-install-project \
      --python "${LOCAL_PYBIN}" \
      --link-mode "${UV_LINK_MODE}" \
      --default-index "https://mirrors.aliyun.com/pypi/simple/"
fi


# Bake uv next to venv python so runtime find_uv()/plugin installs work
# without relying on ~/.local/bin PATH (fnOS app user PATH is minimal).
echo "==> bake uv into venv/bin for plugin installer"
mkdir -p "${LOCAL_SERVER}/venv/bin"
cp -f "${UV_BIN}" "${LOCAL_SERVER}/venv/bin/uv"
chmod +x "${LOCAL_SERVER}/venv/bin/uv"
if command -v uvx >/dev/null 2>&1; then
  cp -f "$(command -v uvx)" "${LOCAL_SERVER}/venv/bin/uvx" 2>/dev/null || true
  chmod +x "${LOCAL_SERVER}/venv/bin/uvx" 2>/dev/null || true
fi
test -x "${LOCAL_SERVER}/venv/bin/uv"
"${LOCAL_SERVER}/venv/bin/uv" --version || true

# Post-steps normally done by `moviepilot install deps`
if [ -x "${LOCAL_SERVER}/venv/bin/python" ]; then
  echo "==> cloakbrowser install (cache=${CLOAK_CACHE})"
  CLOAKBROWSER_CACHE_DIR="${CLOAK_CACHE}" \
    "${LOCAL_SERVER}/venv/bin/python" -m cloakbrowser install || \
    echo "cloakbrowser install warning (non-fatal for pack)"
  # Bake a copy into the FPK payload so runtime does not re-download.
  mkdir -p "${CLOAK_DIR}"
  if [ -d "${CLOAK_CACHE}" ] && [ "$(ls -A "${CLOAK_CACHE}" 2>/dev/null || true)" ]; then
    echo "==> copy cloakbrowser cache into pack .cloakbrowser"
    rm -rf "${CLOAK_DIR}"
    mkdir -p "$(dirname "${CLOAK_DIR}")"
    # NAS ACLs often reject preserving ownership.
    cp -a --no-preserve=ownership "${CLOAK_CACHE}" "${CLOAK_DIR}" 2>/dev/null \
      || cp -R "${CLOAK_CACHE}" "${CLOAK_DIR}"
  fi
  "${LOCAL_SERVER}/venv/bin/python" "${LOCAL_SERVER}/native/fts5_cjk/install.py" || \
    echo "cjk install skipped/failed (non-fatal)"
fi

CACHE_DIR="${PACK_ROOT}/app/prepack-cache"
mkdir -p "${CACHE_DIR}"
# Sync durable project cache -> pack prepack-cache (and keep both in sync after downloads).
if [ -d "${PROJECT_PREPACK}" ]; then
  echo "==> sync project prepack cache -> ${CACHE_DIR}"
  # NAS ACL often leaves mode 000 on vol3 cache files; force readable copies.
  chmod -R u+rwX "${PROJECT_PREPACK}" 2>/dev/null || true
  find "${PROJECT_PREPACK}" -maxdepth 1 -type f ! -name '*.partial' -exec cp -f {} "${CACHE_DIR}/" \;
fi
chmod -R u+rwX "${CACHE_DIR}" 2>/dev/null || true
find "${CACHE_DIR}" -maxdepth 1 -type f -exec chmod u+rw {} \; 2>/dev/null || true

NODE_VER="$(tr -d '[:space:]' < "${CACHE_DIR}/node-version.txt" 2>/dev/null || true)"
NODE_VER="${NODE_VER:-${NODE_VER_DEFAULT:-20.12.1}}"
NODE_ROOT="${LOCAL_SERVER}/.runtime/node"
FE_ZIP="${CACHE_DIR}/frontend-dist.zip"
FE_VER_FILE="${CACHE_DIR}/frontend-version.txt"
RES_ZIP="${CACHE_DIR}/resources-main.zip"
NODE_TAR_CACHED="${CACHE_DIR}/node-v${NODE_VER}-linux-x64.tar.xz"
FE_TAG_DEFAULT="$(${LOCAL_PYBIN} - <<'PY' 2>/dev/null || true
from pathlib import Path
import re
text = Path("version.py").read_text(encoding="utf-8")
m = re.search(r"FRONTEND_VERSION\s*=\s*['\"]([^'\"]+)['\"]", text)
print(m.group(1) if m else "v3.2.9")
PY
)"
FE_TAG_DEFAULT="${FE_TAG_DEFAULT:-v3.2.9}"

persist_prepack_file() {
  local src="$1"
  local name src_real dest
  name="$(basename "${src}")"
  [ -f "${src}" ] || return 0
  src_real="$(readlink -f "${src}" 2>/dev/null || echo "${src}")"
  mkdir -p "${CACHE_DIR}" "${PROJECT_PREPACK}"
  for dest in "${CACHE_DIR}/${name}" "${PROJECT_PREPACK}/${name}"; do
    # Skip when src already is that path (cp errors "are the same file" under set -e).
    if [ "$(readlink -f "${dest}" 2>/dev/null || echo "${dest}")" = "${src_real}" ]; then
      continue
    fi
    cp -f "${src}" "${dest}"
  done
  echo "  persisted ${name} -> project .cache/prepack"
}

echo "==> ensure linux Node on PATH before frontend install"
if [ ! -x "${NODE_ROOT}/bin/node" ]; then
  mkdir -p "${LOCAL_SERVER}/.runtime"
  NODE_TAR="/tmp/node-v${NODE_VER}-linux-x64.tar.xz"
  if [ ! -f "${NODE_TAR_CACHED}" ]; then
    echo "==> download node ${NODE_VER} into prepack cache"
    download_cached "${NODE_TAR_CACHED}" \
      "https://npmmirror.com/mirrors/node/v${NODE_VER}/node-v${NODE_VER}-linux-x64.tar.xz" \
      "https://nodejs.org/dist/v${NODE_VER}/node-v${NODE_VER}-linux-x64.tar.xz"
    echo "${NODE_VER}" > "${CACHE_DIR}/node-version.txt"
    echo "${NODE_VER}" > "${PROJECT_PREPACK}/node-version.txt"
    persist_prepack_file "${NODE_TAR_CACHED}"
  else
    echo "using cached node tarball"
    persist_prepack_file "${NODE_TAR_CACHED}"
  fi
  cp -f "${NODE_TAR_CACHED}" "${NODE_TAR}"
  tar -xJf "${NODE_TAR}" -C "${LOCAL_SERVER}/.runtime"
  rm -rf "${NODE_ROOT}"
  mv "${LOCAL_SERVER}/.runtime/node-v${NODE_VER}-linux-x64" "${NODE_ROOT}"
fi
export PATH="${NODE_ROOT}/bin:${PATH}"
hash -r 2>/dev/null || true
node --version
npm --version

# Pin frontend archive to version.py FRONTEND_VERSION; invalidate stale cached zip.
FE_TAG="${FE_TAG_DEFAULT}"
CACHED_FE_TAG="$(tr -d '[:space:]' < "${FE_VER_FILE}" 2>/dev/null || true)"
if [ ! -f "${FE_ZIP}" ] || [ "${CACHED_FE_TAG}" != "${FE_TAG}" ]; then
  echo "==> download frontend ${FE_TAG} into prepack cache (wanted=${FE_TAG}, cached=${CACHED_FE_TAG:-none})"
  rm -f "${FE_ZIP}" "${FE_ZIP}.partial" \
    "${PROJECT_PREPACK}/frontend-dist.zip" "${PROJECT_PREPACK}/frontend-dist.zip.partial" 2>/dev/null || true
  FE_URL="https://github.com/jxxghp/MoviePilot-Frontend/releases/download/${FE_TAG}/dist.zip"
  download_cached "${FE_ZIP}" $(github_urls "${FE_URL}")
  echo "${FE_TAG}" > "${FE_VER_FILE}"
  echo "${FE_TAG}" > "${PROJECT_PREPACK}/frontend-version.txt"
  persist_prepack_file "${FE_ZIP}"
fi

if [ -f "${FE_ZIP}" ]; then
  echo "==> install frontend from cached dist.zip (${FE_TAG})"
  "${LOCAL_PYBIN}" - <<PY
from pathlib import Path
import importlib.util
import os

os.environ["CONFIG_DIR"] = ${CONFIG_DIR@Q}
spec = importlib.util.spec_from_file_location(
    "local_setup", Path("scripts/local_setup.py").resolve()
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.configure_config_dir(Path(os.environ["CONFIG_DIR"]))
tag = ${FE_TAG@Q} or mod._repo_frontend_version()
mod.install_frontend(tag, ${NODE_VER@Q}, archive=Path(${FE_ZIP@Q}))
print("frontend installed from archive", tag)
PY
  persist_prepack_file "${FE_ZIP}"
else
  echo "==> moviepilot install frontend (network fallback)"
  ./moviepilot install frontend --config-dir "${CONFIG_DIR}"
fi

# Invalidate resources zip when MoviePilot-Resources main HEAD moves.
RES_REV_FILE="${CACHE_DIR}/resources-rev.txt"
RES_URL="https://github.com/jxxghp/MoviePilot-Resources/archive/refs/heads/main.zip"
RES_HEAD_SHA="$(
  GITHUB_TOKEN="${GITHUB_TOKEN:-}" GITHUB_DOWNLOAD_PROXY="${GITHUB_DOWNLOAD_PROXY:-}" "${LOCAL_PYBIN}" - <<'PY' 2>/dev/null || true
import json, os, urllib.request
url = "https://api.github.com/repos/jxxghp/MoviePilot-Resources/git/refs/heads/main"
req = urllib.request.Request(
    url,
    headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "moviepilot-fnos-prepack",
    },
)
token = os.environ.get("GITHUB_TOKEN", "").strip()
if token:
    req.add_header("Authorization", f"Bearer {token}")
proxy = os.environ.get("GITHUB_DOWNLOAD_PROXY", "").strip()
opener = urllib.request.build_opener()
if proxy:
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({"http": proxy, "https": proxy})
    )
try:
    with opener.open(req, timeout=45) as resp:
        print(json.load(resp)["object"]["sha"])
except Exception:
    print("")
PY
)"
RES_CACHED_SHA="$(tr -d '[:space:]' < "${RES_REV_FILE}" 2>/dev/null || true)"
if [ -z "${RES_HEAD_SHA}" ]; then
  echo "==> resources HEAD lookup failed; reuse cache if present"
elif [ ! -f "${RES_ZIP}" ] || [ -z "${RES_CACHED_SHA}" ] || [ "${RES_CACHED_SHA}" != "${RES_HEAD_SHA}" ]; then
  echo "==> refresh resources (wanted=${RES_HEAD_SHA:0:12}, cached=${RES_CACHED_SHA:-none})"
  rm -f "${RES_ZIP}" "${RES_ZIP}.partial" \
    "${PROJECT_PREPACK}/resources-main.zip" "${PROJECT_PREPACK}/resources-main.zip.partial" \
    "${RES_REV_FILE}" "${PROJECT_PREPACK}/resources-rev.txt" 2>/dev/null || true
fi

if [ ! -f "${RES_ZIP}" ]; then
  echo "==> download resources main.zip into prepack cache"
  download_cached "${RES_ZIP}" $(github_urls "${RES_URL}")
  if [ -n "${RES_HEAD_SHA}" ]; then
    echo "${RES_HEAD_SHA}" > "${RES_REV_FILE}"
    echo "${RES_HEAD_SHA}" > "${PROJECT_PREPACK}/resources-rev.txt"
  fi
  persist_prepack_file "${RES_ZIP}"
  [ -f "${RES_REV_FILE}" ] && persist_prepack_file "${RES_REV_FILE}"
fi

if [ -f "${RES_ZIP}" ]; then
  echo "==> install resources from cached zip"
  "${LOCAL_PYBIN}" - <<PY
from pathlib import Path
import importlib.util
import os
import tempfile
import zipfile

os.environ["CONFIG_DIR"] = ${CONFIG_DIR@Q}
spec = importlib.util.spec_from_file_location(
    "local_setup", Path("scripts/local_setup.py").resolve()
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.configure_config_dir(Path(os.environ["CONFIG_DIR"]))
zpath = Path(${RES_ZIP@Q})
with tempfile.TemporaryDirectory(prefix="mp-res-") as td:
    td_path = Path(td)
    with zipfile.ZipFile(zpath) as zf:
        zf.extractall(td_path)
    candidates = list(td_path.glob("*/resources.v3")) + list(td_path.glob("resources.v3"))
    if not candidates:
        raise SystemExit("resources.v3 not found in prefetched zip")
    mod.install_resources(resources_repo=None, resource_dir=candidates[0])
print("resources installed from archive")
PY
  persist_prepack_file "${RES_ZIP}"
else
  echo "==> moviepilot install resources (network fallback; required)"
  ./moviepilot install resources --config-dir "${CONFIG_DIR}"
fi

# sites.* is a native extension from MoviePilot-Resources; without it start fails with
# ModuleNotFoundError: app.application.site.sites
SITE_DIR="${LOCAL_SERVER}/app/application/site"
if ! compgen -G "${SITE_DIR}/sites.cpython-*-linux-gnu.so" >/dev/null; then
  echo "ERROR: missing sites.cpython-*-linux-gnu.so under ${SITE_DIR}" >&2
  ls -la "${SITE_DIR}" >&2 || true
  exit 1
fi
if ! compgen -G "${SITE_DIR}/user.sites*.bin" >/dev/null; then
  echo "ERROR: missing user.sites*.bin under ${SITE_DIR}" >&2
  ls -la "${SITE_DIR}" >&2 || true
  exit 1
fi

test -x "${LOCAL_SERVER}/venv/bin/python"
test -x "${LOCAL_SERVER}/venv/bin/uv"
test -f "${LOCAL_SERVER}/public/version.txt"
test -f "${LOCAL_SERVER}/public/service.js"

echo "==> rewrite absolute /api /assets roots BEFORE SSO bootstrap inject"
# Must run before apply-fnos-gateway: sed would otherwise turn
#   prefix + "/api/v1/fnos/gateway-session"
# into a doubled /app/moviepilot/app/moviepilot/... URL and break SSO.
bash "${SCRIPT_DIR}/rewrite-public-prefix.sh" "${LOCAL_SERVER}/public" "${GATEWAY_PREFIX:-/app/moviepilot}" || true

echo "==> apply fnOS gateway overlay + SSO bootstrap + native helpers"
PACK_ROOT="${PACK_ROOT}" GATEWAY_PREFIX="${GATEWAY_PREFIX:-/app/moviepilot}" \
  bash "${SCRIPT_DIR}/apply-fnos-gateway.sh" "${LOCAL_SERVER}"

if [ -n "${WORK}" ]; then
  echo "==> copy artifacts back into pack"
  rm -rf "${SERVER}/venv" "${SERVER}/public" "${SERVER}/.runtime" "${SERVER}/.cloakbrowser"
  cp -a "${LOCAL_SERVER}/venv" "${SERVER}/venv"
  cp -a "${LOCAL_SERVER}/public" "${SERVER}/public"
  [ -d "${LOCAL_SERVER}/.runtime" ] && cp -a "${LOCAL_SERVER}/.runtime" "${SERVER}/.runtime"
  [ -d "${CLOAK_DIR}" ] && cp -a "${CLOAK_DIR}" "${SERVER}/.cloakbrowser"
  if [ -d "${LOCAL_SERVER}/app/application/site" ]; then
    mkdir -p "${SERVER}/app/application"
    rm -rf "${SERVER}/app/application/site"
    cp -a "${LOCAL_SERVER}/app/application/site" "${SERVER}/app/application/site"
  fi
  # Overlay endpoint + native helpers live under app/; copy patched trees back.
  mkdir -p "${SERVER}/app/api/endpoints" "${SERVER}/app/modules/filemanager/storages"
  cp -a "${LOCAL_SERVER}/app/api/endpoints/fnos_gateway.py" "${SERVER}/app/api/endpoints/fnos_gateway.py"
  cp -a "${LOCAL_SERVER}/app/api/routers.py" "${SERVER}/app/api/routers.py"
  if [ -f "${LOCAL_SERVER}/fnos_native.py" ]; then
    cp -a "${LOCAL_SERVER}/fnos_native.py" "${SERVER}/fnos_native.py"
  fi
  if [ -f "${LOCAL_SERVER}/app/modules/filemanager/storages/local.py" ]; then
    cp -a "${LOCAL_SERVER}/app/modules/filemanager/storages/local.py" \
      "${SERVER}/app/modules/filemanager/storages/local.py"
  fi
  if [ -f "${LOCAL_SERVER}/app/api/endpoints/media.py" ]; then
    cp -a "${LOCAL_SERVER}/app/api/endpoints/media.py" \
      "${SERVER}/app/api/endpoints/media.py"
  fi
  if [ -f "${LOCAL_SERVER}/app/modules/thetvdb/__init__.py" ]; then
    mkdir -p "${SERVER}/app/modules/thetvdb"
    cp -a "${LOCAL_SERVER}/app/modules/thetvdb/__init__.py" \
      "${SERVER}/app/modules/thetvdb/__init__.py"
  fi
  if [ -f "${LOCAL_SERVER}/watch-restart.sh" ]; then
    cp -a "${LOCAL_SERVER}/watch-restart.sh" "${SERVER}/watch-restart.sh"
    chmod +x "${SERVER}/watch-restart.sh" || true
  fi
fi

rm -rf "${PACK_ROOT}/.prepack-home" "${PACK_ROOT}/.prepack-config" "${PACK_ROOT}/.prepack-cache-uv" 2>/dev/null || true

echo "==> prepack sizes"
du -sh "${SERVER}/venv" "${SERVER}/public" "${SERVER}/.runtime" "${SERVER}/.cloakbrowser" 2>/dev/null || true
echo "==> prepack-deps done"
