#!/bin/bash
# Install fnos_native helpers + LocalStorage authorization wrapper into server tree.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PACK_ROOT="$(cd "${PACK_ROOT:-${SCRIPT_DIR}/..}" && pwd)"
SERVER="${1:-${PACK_ROOT}/app/server}"
NATIVE_SRC="${PACK_ROOT}/resources/fnos_native.py"
LOCAL_PY="${SERVER}/app/modules/filemanager/storages/local.py"

if [ ! -d "${SERVER}/app" ]; then
  echo "server tree missing: ${SERVER}" >&2
  exit 1
fi
if [ ! -f "${NATIVE_SRC}" ]; then
  echo "missing ${NATIVE_SRC}" >&2
  exit 1
fi

echo "==> install fnos_native.py"
cp -a "${NATIVE_SRC}" "${SERVER}/fnos_native.py"

if [ ! -f "${LOCAL_PY}" ]; then
  echo "local.py missing; skip LocalStorage wrap" >&2
  exit 0
fi

echo "==> wrap LocalStorage with fnos_native.local_storage"
python3 - <<PY
from pathlib import Path
path = Path(${LOCAL_PY@Q})
text = path.read_text(encoding="utf-8")
changed = False
if "from fnos_native import local_storage" not in text:
    needle = "from app.schemas.types import StorageSchema\n"
    if needle not in text:
        raise SystemExit("local.py import anchor missing")
    text = text.replace(
        needle,
        needle + "\nfrom fnos_native import local_storage\n",
        1,
    )
    changed = True
if "@local_storage\nclass LocalStorage" not in text and "class LocalStorage(StorageBase):" in text:
    text = text.replace(
        "class LocalStorage(StorageBase):",
        "@local_storage\nclass LocalStorage(StorageBase):",
        1,
    )
    changed = True
if changed:
    path.write_text(text, encoding="utf-8", newline="\n")
    print("local.py patched")
else:
    print("local.py already wrapped")
PY

echo "==> apply-fnos-native done"
