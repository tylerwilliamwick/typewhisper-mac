#!/usr/bin/env bash
set -euo pipefail

DEFAULT_DEV_APP_PATH="/Applications/TypeWhisper Dev.app"
DEFAULT_PROD_APP_PATH="/Applications/TypeWhisper.app"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

bundle_identifier() {
  defaults read "${APP_PATH}/Contents/Info" CFBundleIdentifier 2>/dev/null || true
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

case "${TYPEWHISPER_FLAVOR:-}" in
  "" | dev | prod) ;;
  *) die "TYPEWHISPER_FLAVOR must be 'dev' or 'prod'." ;;
esac

if [[ -n "${TYPEWHISPER_APP_PATH:-}" ]]; then
  APP_PATH="${TYPEWHISPER_APP_PATH}"
elif [[ "${TYPEWHISPER_FLAVOR:-}" == "dev" ]]; then
  APP_PATH="${DEFAULT_DEV_APP_PATH}"
elif [[ "${TYPEWHISPER_FLAVOR:-}" == "prod" ]]; then
  APP_PATH="${DEFAULT_PROD_APP_PATH}"
elif [[ -d "${DEFAULT_DEV_APP_PATH}" ]]; then
  APP_PATH="${DEFAULT_DEV_APP_PATH}"
else
  APP_PATH="${DEFAULT_PROD_APP_PATH}"
fi

if [[ -n "${TYPEWHISPER_FLAVOR:-}" ]]; then
  FLAVOR="${TYPEWHISPER_FLAVOR}"
elif [[ "$(basename "${APP_PATH}")" == *Dev* ]]; then
  FLAVOR="dev"
elif [[ "$(bundle_identifier)" == *.dev ]]; then
  FLAVOR="dev"
else
  FLAVOR="prod"
fi

CLI_PATH="${TYPEWHISPER_CLI_PATH:-typewhisper}"
HEADLESS_API_PORT="${TYPEWHISPER_HEADLESS_API_PORT:-9182}"
IDLE_SECONDS="${TYPEWHISPER_IDLE_SECONDS:-300}"
LOG_START_DATE="$(date '+%Y-%m-%d %H:%M:%S')"
MAX_RSS_DELTA_KB="${TYPEWHISPER_MAX_RSS_DELTA_KB:-}"
MEMORY_PRESSURE_SECONDS="${TYPEWHISPER_MEMORY_PRESSURE_SECONDS:-0}"
RSS_SETTLE_SECONDS="${TYPEWHISPER_RSS_SETTLE_SECONDS:-30}"
RSS_SETTLE_DELTA_KB="${TYPEWHISPER_RSS_SETTLE_DELTA_KB:-50000}"
TMP_DIR="$(mktemp -d /tmp/typewhisper-headless-idle.XXXXXX)"
SUMMARY_OUTPUT="${TMP_DIR}/summary.json"
STATUS_OUTPUT="${TMP_DIR}/status.json"
LOG_OUTPUT="${TMP_DIR}/typewhisper.log"
CLI_SERVE_PID=""
APP_PID=""
RSS_START_KB=""
RSS_END_KB=""

cleanup() {
  local pid

  if [[ -n "${CLI_SERVE_PID}" ]]; then
    kill "${CLI_SERVE_PID}" >/dev/null 2>&1 || true
    wait "${CLI_SERVE_PID}" >/dev/null 2>&1 || true
  fi

  for _ in {1..5}; do
    pid="$(find_typewhisper_pid)"
    [[ -z "${pid}" ]] && return 0
    kill "${pid}" >/dev/null 2>&1 || true
    sleep 1
  done

  while read -r pid; do
    [[ -n "${pid}" ]] && kill -9 "${pid}" >/dev/null 2>&1 || true
  done < <(pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" || true)
}

find_typewhisper_pid() {
  pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" | head -n 1 || true
}
trap cleanup EXIT

rss_kb_for_pid() {
  local pid="$1"
  ps -o rss= -p "${pid}" 2>/dev/null | awk '{print $1}'
}

run_memory_pressure() {
  local seconds="$1"
  local pressure_pid

  memory_pressure -l warn -s "${seconds}" > "${TMP_DIR}/memory-pressure.log" 2>&1 &
  pressure_pid=$!

  for ((elapsed = 0; elapsed < seconds + 5; elapsed++)); do
    if ! kill -0 "${pressure_pid}" >/dev/null 2>&1; then
      wait "${pressure_pid}" >/dev/null 2>&1 || true
      return 0
    fi
    sleep 1
  done

  echo "memory_pressure did not exit within $((seconds + 5)) seconds; terminating it after watchdog timeout." >> "${TMP_DIR}/memory-pressure.log"
  kill "${pressure_pid}" >/dev/null 2>&1 || true
  wait "${pressure_pid}" >/dev/null 2>&1 || true
}

require_command curl
require_command jq
require_command log
[[ -d "${APP_PATH}" ]] || die "TypeWhisper app not found: ${APP_PATH}"
[[ "${IDLE_SECONDS}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_IDLE_SECONDS must be an integer."
[[ "${MEMORY_PRESSURE_SECONDS}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_MEMORY_PRESSURE_SECONDS must be an integer."
[[ "${RSS_SETTLE_SECONDS}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_RSS_SETTLE_SECONDS must be an integer."
[[ "${RSS_SETTLE_DELTA_KB}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_RSS_SETTLE_DELTA_KB must be an integer."

CLI_DISCOVERY_ARGS=()
[[ "${FLAVOR}" == "dev" ]] && CLI_DISCOVERY_ARGS=(--dev)

"${CLI_PATH}" "${CLI_DISCOVERY_ARGS[@]}" \
  --app-path "${APP_PATH}" \
  --port "${HEADLESS_API_PORT}" \
  --no-auth \
  serve > "${TMP_DIR}/headless.stdout" 2> "${TMP_DIR}/headless.stderr" &
CLI_SERVE_PID=$!

READY=0
for _ in {1..60}; do
  if ! kill -0 "${CLI_SERVE_PID}" >/dev/null 2>&1; then
    die "Headless process exited before API ready: $(cat "${TMP_DIR}/headless.stderr" 2>/dev/null || true)"
  fi
  curl -fsS "http://127.0.0.1:${HEADLESS_API_PORT}/v1/status" > "${STATUS_OUTPUT}" 2>/dev/null || true
  if jq -e '.status == "ready" or .status == "loading"' "${STATUS_OUTPUT}" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 1
done
[[ "${READY}" == "1" ]] || die "Headless API did not become reachable on 127.0.0.1:${HEADLESS_API_PORT}"

for _ in {1..120}; do
  curl -fsS "http://127.0.0.1:${HEADLESS_API_PORT}/v1/status" > "${STATUS_OUTPUT}" 2>/dev/null || true
  jq -e '.status == "ready"' "${STATUS_OUTPUT}" >/dev/null 2>&1 && break
  sleep 1
done
jq -e '.status == "ready"' "${STATUS_OUTPUT}" >/dev/null 2>&1 || die "Headless API did not reach ready state before idle measurement."

for _ in {1..30}; do
  APP_PID="$(find_typewhisper_pid)"
  [[ -n "${APP_PID}" ]] && break
  sleep 1
done
[[ -n "${APP_PID}" ]] || die "TypeWhisper app process was not found after CLI serve launch."

previous_rss=""
for ((elapsed = 0; elapsed < RSS_SETTLE_SECONDS; elapsed++)); do
  current_rss="$(rss_kb_for_pid "${APP_PID}")"
  if [[ -n "${previous_rss}" && -n "${current_rss}" ]]; then
    rss_delta=$((current_rss - previous_rss))
    (( rss_delta < 0 )) && rss_delta=$(( -rss_delta ))
    if (( rss_delta <= RSS_SETTLE_DELTA_KB )); then
      break
    fi
  fi
  previous_rss="${current_rss}"
  sleep 1
done

RSS_START_KB="$(rss_kb_for_pid "${APP_PID}")"

if (( MEMORY_PRESSURE_SECONDS > 0 )); then
  if command -v memory_pressure >/dev/null 2>&1; then
    run_memory_pressure "${MEMORY_PRESSURE_SECONDS}"
  else
    die "memory_pressure command not found."
  fi
fi

sleep "${IDLE_SECONDS}"

if ! kill -0 "${APP_PID}" >/dev/null 2>&1; then
  die "Headless process exited during idle."
fi

curl -fsS "http://127.0.0.1:${HEADLESS_API_PORT}/v1/status" > "${STATUS_OUTPUT}"
RSS_END_KB="$(rss_kb_for_pid "${APP_PID}")"

if [[ -n "${MAX_RSS_DELTA_KB}" && -n "${RSS_START_KB}" && -n "${RSS_END_KB}" ]]; then
  delta=$((RSS_END_KB - RSS_START_KB))
  if (( delta > MAX_RSS_DELTA_KB )); then
    die "RSS grew by ${delta}KB, over limit ${MAX_RSS_DELTA_KB}KB."
  fi
fi

log show --style compact --predicate 'process == "TypeWhisper" OR subsystem CONTAINS "TypeWhisper" OR subsystem CONTAINS "typewhisper"' --start "${LOG_START_DATE}" > "${LOG_OUTPUT}" 2>/dev/null || true
if rg -i 'fatal error|uncaught exception|segmentation fault|signal 11|crash' "${LOG_OUTPUT}" >/dev/null 2>&1; then
  die "Crash-like log entry found: ${LOG_OUTPUT}"
fi

jq -n \
  --arg app_path "${APP_PATH}" \
  --arg cli_path "${CLI_PATH}" \
  --arg app_pid "${APP_PID}" \
  --arg port "${HEADLESS_API_PORT}" \
  --arg idle_seconds "${IDLE_SECONDS}" \
  --arg memory_pressure_seconds "${MEMORY_PRESSURE_SECONDS}" \
  --arg rss_settle_seconds "${RSS_SETTLE_SECONDS}" \
  --arg rss_settle_delta_kb "${RSS_SETTLE_DELTA_KB}" \
  --arg rss_start_kb "${RSS_START_KB}" \
  --arg rss_end_kb "${RSS_END_KB}" \
  '{
    app_path: $app_path,
    cli_path: $cli_path,
    app_pid: ($app_pid | tonumber),
    port: ($port | tonumber),
    idle_seconds: ($idle_seconds | tonumber),
    memory_pressure_seconds: ($memory_pressure_seconds | tonumber),
    rss_settle_seconds: ($rss_settle_seconds | tonumber),
    rss_settle_delta_kb: ($rss_settle_delta_kb | tonumber),
    rss_start_kb: (if $rss_start_kb == "" then null else ($rss_start_kb | tonumber) end),
    rss_end_kb: (if $rss_end_kb == "" then null else ($rss_end_kb | tonumber) end)
  }' > "${SUMMARY_OUTPUT}"

echo "Headless idle smoke passed."
cat "${SUMMARY_OUTPUT}"
echo "Headless idle smoke artifacts: ${TMP_DIR}"
