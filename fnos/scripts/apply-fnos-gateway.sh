#!/bin/bash
# Apply fnOS gateway overlay into the packed server tree (run during prepack).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PACK_ROOT="$(cd "${PACK_ROOT:-${SCRIPT_DIR}/..}" && pwd)"
SERVER="${1:-${PACK_ROOT}/app/server}"
PREFIX="${GATEWAY_PREFIX:-/app/moviepilot}"
OVERLAY="${PACK_ROOT}/overlays/fnos_gateway.py"
BOOTSTRAP_MARKER="fnos-gateway-bootstrap"

if [ ! -d "${SERVER}/app" ]; then
  echo "server tree missing: ${SERVER}" >&2
  exit 1
fi
if [ ! -f "${OVERLAY}" ]; then
  echo "overlay missing: ${OVERLAY}" >&2
  exit 1
fi

echo "==> install fnos_gateway endpoint overlay"
mkdir -p "${SERVER}/app/api/endpoints"
cp -a "${OVERLAY}" "${SERVER}/app/api/endpoints/fnos_gateway.py"

ROUTERS="${SERVER}/app/api/routers.py"
if ! grep -q 'fnos_gateway' "${ROUTERS}"; then
  echo "==> patch API_V1_ROUTER_SPECS for fnos_gateway"
  if grep -q 'from app.api.endpoints import (' "${ROUTERS}"; then
    python3 - <<PY
from pathlib import Path
path = Path(${ROUTERS@Q})
text = path.read_text(encoding="utf-8")
needle = "from app.api.endpoints import ("
if "fnos_gateway" not in text:
    text = text.replace(
        needle,
        needle + "\n    fnos_gateway,",
        1,
    )
marker = "API_V1_ROUTER_SPECS: tuple[RouterSpec, ...] = ("
if "fnos_gateway.router" not in text:
    text = text.replace(
        marker,
        marker + '\n    RouterSpec(fnos_gateway.router, "/fnos", ("fnos",)),',
        1,
    )
path.write_text(text, encoding="utf-8")
print("routers.py patched")
PY
  else
    echo "unexpected routers.py layout; manual patch required" >&2
    exit 1
  fi
else
  echo "==> routers.py already references fnos_gateway"
fi

# Native path helpers + LocalStorage wrap.
if [ -x "${SCRIPT_DIR}/apply-fnos-native.sh" ] || [ -f "${SCRIPT_DIR}/apply-fnos-native.sh" ]; then
  PACK_ROOT="${PACK_ROOT}" bash "${SCRIPT_DIR}/apply-fnos-native.sh" "${SERVER}"
fi

PUBLIC="${SERVER}/public"
if [ ! -f "${PUBLIC}/index.html" ]; then
  echo "public/index.html missing; skip bootstrap inject" >&2
  exit 0
fi

echo "==> inject/refresh fnOS SSO bootstrap in public/index.html"
python3 - <<PY
import re
from pathlib import Path
html_path = Path(${PUBLIC@Q}) / "index.html"
prefix = ${PREFIX@Q}.rstrip("/")
marker = ${BOOTSTRAP_MARKER@Q}
script = f"""
<script data-{marker}="1">
(function () {{
  var prefix = "{prefix}";
  // Split so rewrite-public-prefix sed cannot turn this into a doubled prefix.
  var sessionUrl = prefix + "/" + "api/v1/fnos/gateway-session";

  function applySession(payload, data) {{
    var token = payload.access_token || (data && data.access_token);
    if (!token) return false;
    localStorage.setItem("auth", JSON.stringify({{
      token: token,
      remember: true,
      originalPath: null
    }}));
    var perms = payload.permissions || {{}};
    var prev = null;
    try {{ prev = JSON.parse(localStorage.getItem("user") || "null"); }} catch (_) {{}}
    var level = payload.level != null ? payload.level : (prev && prev.level != null ? prev.level : 1);
    localStorage.setItem("user", JSON.stringify({{
      superUser: !!payload.super_user,
      userID: payload.user_id != null ? payload.user_id : -1,
      userName: payload.user_name || "",
      avatar: payload.avatar || (prev && prev.avatar) || "",
      level: level,
      permissions: {{
        discovery: perms.discovery !== false,
        search: perms.search !== false,
        subscribe: perms.subscribe !== false,
        manage: !!perms.manage,
        admin: !!perms.admin,
        features: perms.features || {{}}
      }}
    }}));
    return true;
  }}

  function refreshSession() {{
    return fetch(sessionUrl, {{ credentials: "include", cache: "no-store" }})
      .then(function (res) {{
        if (!res.ok) throw new Error("HTTP " + res.status);
        return res.json();
      }})
      .then(function (data) {{
        var payload = (data && data.data) || data || {{}};
        if (!applySession(payload, data)) throw new Error("no token");
        // Soft reload keeps gateway context without bouncing to /login.
        try {{ location.reload(); }} catch (_) {{ location.href = prefix + "/"; }}
      }})
      .catch(function (err) {{
        console.warn("[fnos-gateway] refreshSession failed:", err);
      }});
  }}

  window.MoviePilotFnos = window.MoviePilotFnos || {{}};
  window.MoviePilotFnos.refreshSession = refreshSession;

  // Sync SSO into pinia persist before app boot.
  try {{
    var xhr = new XMLHttpRequest();
    xhr.open("GET", sessionUrl, false);
    xhr.withCredentials = true;
    xhr.send(null);
    if (xhr.status >= 200 && xhr.status < 300) {{
      var data = JSON.parse(xhr.responseText || "{{}}");
      var payload = (data && data.data) || data || {{}};
      applySession(payload, data);
    }} else {{
      console.warn("[fnos-gateway] SSO bootstrap HTTP", xhr.status, xhr.responseText);
    }}
  }} catch (err) {{
    console.warn("[fnos-gateway] SSO bootstrap skipped:", err);
  }}

  // fnOS unified gateway conflicts with MoviePilot Authorization Bearer.
  // Strip it for same-origin app APIs; keep fly-cow session cookie.
  try {{
    var apiBase = new URL(prefix + "/api/", location.origin);
    function isNativeApi(value) {{
      try {{
        var url = new URL(value, location.href);
        return url.origin === apiBase.origin && url.pathname.indexOf(apiBase.pathname) === 0;
      }} catch (_) {{ return false; }}
    }}
    var nativeXhr = new WeakSet();
    var xhrOpen = XMLHttpRequest.prototype.open;
    var xhrSet = XMLHttpRequest.prototype.setRequestHeader;
    XMLHttpRequest.prototype.open = function (method, url) {{
      nativeXhr.delete(this);
      if (isNativeApi(url)) nativeXhr.add(this);
      return xhrOpen.apply(this, arguments);
    }};
    XMLHttpRequest.prototype.setRequestHeader = function (name, value) {{
      if (nativeXhr.has(this) && String(name).toLowerCase() === "authorization") return;
      return xhrSet.apply(this, arguments);
    }};
    var origFetch = window.fetch;
    window.fetch = function (input, init) {{
      var url = input && input.url ? input.url : input;
      if (!isNativeApi(url)) return origFetch.apply(this, arguments);
      var headers = new Headers((init && init.headers) || (input && input.headers) || undefined);
      headers.delete("Authorization");
      var next = Object.assign({{}}, init || {{}}, {{ headers: headers, credentials: (init && init.credentials) || "include" }});
      return origFetch.call(this, input, next);
    }};
  }} catch (err) {{
    console.warn("[fnos-gateway] auth header isolation skipped:", err);
  }}
}})();
</script>
"""
text = html_path.read_text(encoding="utf-8")
text = re.sub(
    rf'<script data-{re.escape(marker)}="1">[\\s\\S]*?</script>\\s*',
    "",
    text,
    count=1,
)
nl = chr(10)
if "</head>" in text:
    text = text.replace("</head>", script + nl + "</head>", 1)
elif "<body" in text:
    text = text.replace("<body", script + nl + "<body", 1)
else:
    text = script + text
html_path.write_text(text, encoding="utf-8")
print("bootstrap injected")
PY

if [ -d "${PUBLIC}/assets" ]; then
  echo "==> patch frontend session refresh"
  python3 "${SCRIPT_DIR}/patch-frontend-session.py" "${PUBLIC}" || true
  echo "==> patch frontend non-admin home -> /discover"
  python3 "${SCRIPT_DIR}/patch-frontend-home.py" "${PUBLIC}" || true
fi

# Ship watcher next to server for runtime use.
mkdir -p "${SERVER}/../resources" 2>/dev/null || true
if [ -f "${PACK_ROOT}/resources/watch-restart.sh" ]; then
  cp -a "${PACK_ROOT}/resources/watch-restart.sh" "${SERVER}/watch-restart.sh"
  chmod +x "${SERVER}/watch-restart.sh" || true
fi

echo "==> apply-fnos-gateway done"
