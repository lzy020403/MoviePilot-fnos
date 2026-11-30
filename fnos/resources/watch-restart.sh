#!/bin/bash
# Watch MoviePilot after start: one auto-restart for resource-update crash
# or in-app restart marker. Scoped to a single start cycle.
set -u

APP_DIR="${APP_DIR:?}"
LOG_FILE="${LOG_FILE:?}"
PKGVAR="${TRIM_PKGVAR:?}"
START_MARKER="${START_MARKER:-[fnOS] MoviePilot service starting}"
RESTART_MARKER="${PKGVAR}/.backend-restart"
PID_FILE="${PKGVAR}/watch-restart.pid"
echo $$ > "${PID_FILE}"

resource_restart_requested() {
  awk -v marker="$START_MARKER" '
    index($0, marker) { requested = 0 }
    index($0, "资源包更新完成") { requested = 1 }
    index($0, "资源包更新完成，开始重启服务") { requested = 1 }
    END { exit requested ? 0 : 1 }
  ' "$LOG_FILE" 2>/dev/null
}

backend_alive() {
  # Lightweight probe — avoid full "moviepilot status" (TimeoutError under load).
  curl -fsS --max-time 2 "http://127.0.0.1:${PORT:-3001}/health/ready" >/dev/null 2>&1 \
    || curl -fsS --max-time 2 "http://127.0.0.1:${PORT:-3001}/api/v1/system/env?token=moviepilot" >/dev/null 2>&1
}

cleanup() {
  rm -f "${PID_FILE}" "${RESTART_MARKER}" 2>/dev/null || true
  exit 0
}
trap cleanup TERM INT

resource_restart_done=0
# Grace period: allow initial boot / first resource fetch.
sleep 20
fail_streak=0

while true; do
  if [ -f "${RESTART_MARKER}" ]; then
    rm -f "${RESTART_MARKER}"
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] applying in-app backend restart" >> "${LOG_FILE}"
    (cd "${APP_DIR}" && ./moviepilot restart) >> "${LOG_FILE}" 2>&1 || true
    sleep 8
    fail_streak=0
    continue
  fi

  if backend_alive; then
    fail_streak=0
    sleep 5
    continue
  fi

  fail_streak=$((fail_streak + 1))
  echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] backend probe fail streak=${fail_streak}" >> "${LOG_FILE}"
  if [ "${fail_streak}" -lt 3 ]; then
    sleep 5
    continue
  fi

  # Backend gone. Only auto-recover once for resource-update SIGSEGV/exit.
  if [ "${resource_restart_done}" -eq 0 ] && resource_restart_requested; then
    resource_restart_done=1
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] resource update finished; auto-restarting MoviePilot once" >> "${LOG_FILE}"
    sleep 2
    (cd "${APP_DIR}" && ./moviepilot start) >> "${LOG_FILE}" 2>&1 || \
      (cd "${APP_DIR}" && ./moviepilot restart) >> "${LOG_FILE}" 2>&1 || true
    sleep 15
    fail_streak=0
    continue
  fi

  # Not a recoverable resource restart — stop watching.
  echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] backend still down after probes; watcher exiting" >> "${LOG_FILE}"
  cleanup
done
