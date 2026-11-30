#!/bin/bash
# Optional helper: rewrite absolute /assets and /api roots if a future frontend build
# ships absolute paths. Current MoviePilot Frontend v3 uses relative base './'.
set -euo pipefail
PUBLIC="${1:?public dir}"
PREFIX="${2:-/app/moviepilot}"
PREFIX="${PREFIX%/}"
if [ ! -d "${PUBLIC}" ]; then
  echo "missing ${PUBLIC}" >&2
  exit 1
fi
echo "==> rewrite-public-prefix ${PREFIX} (best-effort)"
# Only touch files that clearly use absolute /api/v1 or /assets from site root.
# Skip index.html: SSO bootstrap is injected there and must keep
#   prefix + "/api/v1/..." (not "${PREFIX}/api/v1/...").
find "${PUBLIC}" -type f \( -name '*.js' -o -name '*.css' -o -name '*.html' \) ! -name 'index.html' -print0 \
  | xargs -0 -r sed -i \
    -e "s|\"/api/v1/|\"${PREFIX}/api/v1/|g" \
    -e "s|'/api/v1/|'${PREFIX}/api/v1/|g" \
    -e "s|\"/assets/|\"${PREFIX}/assets/|g" \
    -e "s|'/assets/|'${PREFIX}/assets/|g" \
  || true
