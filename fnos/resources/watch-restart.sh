#!/bin/bash
# Watch MoviePilot after start: auto-restart for resource-update crash
# or in-app restart marker. Keep probing (do not exit permanently on flaps).
# Also revive frontend if backend is up but :3000 died (stock FE watchdog).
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
  curl -fsS --max-time 5 "http://127.0.0.1:${PORT:-3001}/health/ready" >/dev/null 2>&1
}

frontend_alive() {
  curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:${NGINX_PORT:-3000}/" >/dev/null 2>&1
}

soft_start() {
  # Inherit looser FE watchdog knobs if parent exported them.
  export MOVIEPILOT_FRONTEND_HEALTH_TIMEOUT_MS="${MOVIEPILOT_FRONTEND_HEALTH_TIMEOUT_MS:-8000}"
  export MOVIEPILOT_FRONTEND_HEALTH_INTERVAL_MS="${MOVIEPILOT_FRONTEND_HEALTH_INTERVAL_MS:-20000}"
  export MOVIEPILOT_FRONTEND_MAX_FAILURES="${MOVIEPILOT_FRONTEND_MAX_FAILURES:-12}"
  (cd "${APP_DIR}" && ./moviepilot start) >> "${LOG_FILE}" 2>&1 || true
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
fe_fail_streak=0
echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] restart watcher started pid=$$" >> "${LOG_FILE}"

while true; do
  if [ -f "${RESTART_MARKER}" ]; then
    rm -f "${RESTART_MARKER}"
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] applying in-app backend restart" >> "${LOG_FILE}"
    (cd "${APP_DIR}" && ./moviepilot restart) >> "${LOG_FILE}" 2>&1 || true
    sleep 8
    fail_streak=0
    fe_fail_streak=0
    continue
  fi

  if backend_alive; then
    fail_streak=0
    # Backend OK but frontend may have self-exited after health timeouts.
    if frontend_alive; then
      fe_fail_streak=0
      sleep 8
      continue
    fi
    fe_fail_streak=$((fe_fail_streak + 1))
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] frontend down streak=${fe_fail_streak}" >> "${LOG_FILE}"
    if [ "${fe_fail_streak}" -lt 2 ]; then
      sleep 5
      continue
    fi
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] frontend missing; soft start" >> "${LOG_FILE}"
    soft_start
    sleep 12
    fe_fail_streak=0
    continue
  fi

  fail_streak=$((fail_streak + 1))
  echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] backend probe fail streak=${fail_streak}" >> "${LOG_FILE}"
  # Require a longer streak before acting — brief stalls are common.
  if [ "${fail_streak}" -lt 5 ]; then
    sleep 5
    continue
  fi

  # Backend gone. Prefer one auto-recover for resource-update SIGSEGV/exit.
  if [ "${resource_restart_done}" -eq 0 ] && resource_restart_requested; then
    resource_restart_done=1
    echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] resource update finished; auto-restarting MoviePilot once" >> "${LOG_FILE}"
    sleep 2
    soft_start
    sleep 15
    fail_streak=0
    fe_fail_streak=0
    continue
  fi

  # Keep watching: try a soft start instead of exiting (fnOS status flaps otherwise).
  echo "$(date '+%Y-%m-%d %H:%M:%S') - [fnOS] backend probe still failing; attempting soft start" >> "${LOG_FILE}"
  soft_start
  sleep 20
  fail_streak=0
  fe_fail_streak=0
done
