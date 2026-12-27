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

# Pack-time only: keep git app/ aligned with upstream.
# Detail API used to block on TVDB slug when api4 is unreachable.
MEDIA_PY="${SERVER}/app/api/endpoints/media.py"
TVDB_PY="${SERVER}/app/modules/thetvdb/__init__.py"
echo "==> pack-time TVDB detail guards"
python3 - <<PY
from pathlib import Path

media = Path(${MEDIA_PY@Q})
if media.is_file():
    text = media.read_text(encoding="utf-8")
    old = '''        # 电视剧且有 TVDB ID 时，补充获取 slug 用于构建 TheTvDb 直达链接
        if mediainfo.type == MediaType.TV and mediainfo.tvdb_id and not mediainfo.tvdb_slug:
            slug = mediachain.tvdb_slug(mediainfo.tvdb_id)
            if slug:
                mediainfo.tvdb_slug = slug
'''
    new = '''        # TVDB slug 仅用于外链；同步拉取在 api4 不可达时会卡住详情数十秒，故不在详情接口阻塞获取。
'''
    if old in text:
        media.write_text(text.replace(old, new, 1), encoding="utf-8", newline="\n")
        print("media.py detail TVDB slug fetch skipped")
    elif "不在详情接口阻塞获取" in text:
        print("media.py already skips blocking TVDB slug")
    else:
        print("media.py TVDB slug block not found (ok if upstream changed)")
else:
    print("media.py missing; skip TVDB detail guard")

tvdb = Path(${TVDB_PY@Q})
if tvdb.is_file():
    text = tvdb.read_text(encoding="utf-8")
    changed = False
    if "import time\n" not in text:
        text = text.replace("from dataclasses import dataclass\n", "import time\nfrom dataclasses import dataclass\n", 1)
        changed = True
    if "__login_fail_until" not in text:
        needle = "    __timeout: int = 15\n"
        insert = (
            "    __timeout: int = 15\n"
            "    __login_fail_until: float = 0.0\n"
            "    __login_cooldown_seconds: int = 300\n"
        )
        if needle in text:
            text = text.replace(needle, insert, 1)
            changed = True
        old_login = '''        action = "刷新" if is_retry else "创建"
        logger.info(f"开始{action}TVDB登录会话...")
        try:
'''
        new_login = '''        action = "刷新" if is_retry else "创建"
        now = time.time()
        if not is_retry and now < self.__login_fail_until:
            raise ConnectionError(
                f"TVDB登录近期失败，冷却中（{int(self.__login_fail_until - now)}s）"
            )
        logger.info(f"开始{action}TVDB登录会话...")
        try:
'''
        if old_login in text:
            text = text.replace(old_login, new_login, 1)
            changed = True
        old_ok = '''            if self.tvdb:
                logger.info(f"TVDB登录会话{action}成功。")
'''
        new_ok = '''            if self.tvdb:
                self.__login_fail_until = 0.0
                logger.info(f"TVDB登录会话{action}成功。")
'''
        if old_ok in text:
            text = text.replace(old_ok, new_ok, 1)
            changed = True
        old_fail = '''            self.tvdb = None
            raise ConnectionError(f"TVDB登录会话{action}失败: {str(e)}") from e
'''
        new_fail = '''            self.tvdb = None
            self.__login_fail_until = time.time() + self.__login_cooldown_seconds
            raise ConnectionError(f"TVDB登录会话{action}失败: {str(e)}") from e
'''
        if old_fail in text:
            text = text.replace(old_fail, new_fail, 1)
            changed = True
    if changed:
        tvdb.write_text(text, encoding="utf-8", newline="\n")
        print("thetvdb login cooldown patched")
    elif "__login_fail_until" in text:
        print("thetvdb already has login cooldown")
    else:
        print("thetvdb login anchors not found (ok if upstream changed)")
else:
    print("thetvdb missing; skip login cooldown")
PY

echo "==> apply-fnos-native done"
