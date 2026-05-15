#!/usr/bin/env bash
set -euo pipefail

# Flavor drives app, preferences, support directory, and CLI discovery defaults.
# Override any piece with TYPEWHISPER_APP_PATH, TYPEWHISPER_PREF_DOMAIN,
# TYPEWHISPER_APP_SUPPORT_DIR, or TYPEWHISPER_CLI_DEV_MODE.
DEFAULT_DEV_APP_PATH="/Applications/TypeWhisper Dev.app"
DEFAULT_PROD_APP_PATH="/Applications/TypeWhisper.app"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

bundle_identifier() {
  defaults read "${APP_PATH}/Contents/Info" CFBundleIdentifier 2>/dev/null || true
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
WORKFLOW_NAME="${TYPEWHISPER_WORKFLOW:-Aggressive Rewrite}"
ENGINE="${TYPEWHISPER_ENGINE:-parakeet}"
MODEL="${TYPEWHISPER_MODEL:-parakeet-tdt-0.6b-v3}"
WORKFLOW_PROVIDER="${TYPEWHISPER_WORKFLOW_PROVIDER:-Gemma 4 (MLX)}"
WORKFLOW_MODEL="${TYPEWHISPER_WORKFLOW_MODEL:-gemma-4-e2b-it-4bit}"
SMOKE_ITERATIONS="${TYPEWHISPER_SMOKE_ITERATIONS:-1}"
MAX_RSS_DELTA_KB="${TYPEWHISPER_MAX_RSS_DELTA_KB:-}"
LOG_START_DATE="$(date '+%Y-%m-%d %H:%M:%S')"
HEADLESS_API_MODE="${TYPEWHISPER_HEADLESS_API:-0}"
HEADLESS_API_PORT="${TYPEWHISPER_HEADLESS_API_PORT:-8978}"
HEADLESS_LAUNCHER="${TYPEWHISPER_HEADLESS_LAUNCHER:-app}"
AWAIT_DOWNLOAD="${TYPEWHISPER_AWAIT_DOWNLOAD:-1}"
BUNDLE_ID="$(bundle_identifier)"
if [[ -n "${TYPEWHISPER_PREF_DOMAIN:-}" ]]; then
  PREF_DOMAIN="${TYPEWHISPER_PREF_DOMAIN}"
elif [[ "${FLAVOR}" == "dev" ]]; then
  PREF_DOMAIN="com.typewhisper.mac.dev"
else
  PREF_DOMAIN="com.typewhisper.mac"
fi
if [[ -n "${TYPEWHISPER_APP_SUPPORT_DIR:-}" ]]; then
  SUPPORT_DIR="${TYPEWHISPER_APP_SUPPORT_DIR}"
elif [[ "${FLAVOR}" == "dev" ]]; then
  SUPPORT_DIR="${HOME}/Library/Application Support/TypeWhisper-Dev"
else
  SUPPORT_DIR="${HOME}/Library/Application Support/TypeWhisper"
fi
DISCOVERY_FILE="${SUPPORT_DIR}/api-discovery.json"
PORT_FILE="${SUPPORT_DIR}/api-port"
TMP_DIR="$(mktemp -d /tmp/typewhisper-hidden-workflow.XXXXXX)"
PREF_BACKUP="${TMP_DIR}/prefs.plist"
DISCOVERY_BACKUP="${TMP_DIR}/api-discovery.json"
PORT_BACKUP="${TMP_DIR}/api-port"
AUDIO_AIFF="${TMP_DIR}/smoke.aiff"
AUDIO_WAV="${TMP_DIR}/smoke.wav"
OUTPUT_JSON="${TMP_DIR}/output.json"
RSS_OUTPUT="${TMP_DIR}/rss.txt"
LOG_OUTPUT="${TMP_DIR}/typewhisper.log"
SUMMARY_OUTPUT="${TMP_DIR}/summary.json"
RSS_START_KB=""
RSS_END_KB=""
PREF_EXPORTED=0
PREF_DOMAIN_EXISTED=0
DISCOVERY_FILE_EXISTED=0
PORT_FILE_EXISTED=0
APP_WAS_RUNNING=0
RELAUNCH_AFTER_SMOKE="${TYPEWHISPER_RELAUNCH_AFTER_SMOKE:-1}"

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

find_typewhisper_pid() {
  pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" | head -n 1 || true
}

rss_kb_for_pid() {
  local pid="$1"
  ps -o rss= -p "${pid}" 2>/dev/null | awk '{print $1}'
}

quit_typewhisper() {
  local pid

  if [[ -n "${BUNDLE_ID}" ]]; then
    osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
  fi

  for _ in {1..15}; do
    pid="$(find_typewhisper_pid)"
    [[ -z "${pid}" ]] && return 0
    sleep 1
  done

  pid="$(find_typewhisper_pid)"
  [[ -n "${pid}" ]] && kill "${pid}" >/dev/null 2>&1 || true
}

cleanup() {
  local status=$?

  if [[ -n "${CLI_SERVE_PID:-}" ]]; then
    kill "${CLI_SERVE_PID}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${PID:-}" ]]; then
    ps -o pid,rss,command -p "${PID}" > "${RSS_OUTPUT}" 2>/dev/null || true
  fi

  log show --start "${LOG_START_DATE}" --predicate 'process == "TypeWhisper"' --style compact > "${LOG_OUTPUT}" 2>/dev/null || true
  quit_typewhisper

  if [[ "${PREF_EXPORTED}" == "1" ]]; then
    defaults import "${PREF_DOMAIN}" "${PREF_BACKUP}" >/dev/null 2>&1 || true
  elif [[ "${PREF_DOMAIN_EXISTED}" == "0" ]]; then
    defaults delete "${PREF_DOMAIN}" >/dev/null 2>&1 || true
  else
    echo "WARNING: Pref backup unavailable; leaving ${PREF_DOMAIN} as-is." >&2
  fi

  if [[ "${DISCOVERY_FILE_EXISTED}" == "1" ]]; then
    mkdir -p "$(dirname "${DISCOVERY_FILE}")"
    cp "${DISCOVERY_BACKUP}" "${DISCOVERY_FILE}" >/dev/null 2>&1 || true
  else
    rm -f "${DISCOVERY_FILE}" >/dev/null 2>&1 || true
  fi

  if [[ "${PORT_FILE_EXISTED}" == "1" ]]; then
    mkdir -p "$(dirname "${PORT_FILE}")"
    cp "${PORT_BACKUP}" "${PORT_FILE}" >/dev/null 2>&1 || true
  else
    rm -f "${PORT_FILE}" >/dev/null 2>&1 || true
  fi

  if [[ "${APP_WAS_RUNNING}" == "1" && "${RELAUNCH_AFTER_SMOKE}" =~ ^(1|true|yes)$ ]]; then
    open -gj "${APP_PATH}" >/dev/null 2>&1 || true
  fi

  echo "Hidden app smoke artifacts: ${TMP_DIR}"
  exit "${status}"
}
trap cleanup EXIT

case "${HEADLESS_API_MODE}" in
  1 | true | yes) ;;
  0 | false | no) ;;
  *) die "TYPEWHISPER_HEADLESS_API must be 1/true/yes or 0/false/no." ;;
esac
case "${AWAIT_DOWNLOAD}" in
  1 | true | yes) ;;
  0 | false | no) ;;
  *) die "TYPEWHISPER_AWAIT_DOWNLOAD must be 1/true/yes or 0/false/no." ;;
esac
case "${HEADLESS_LAUNCHER}" in
  app | cli) ;;
  *) die "TYPEWHISPER_HEADLESS_LAUNCHER must be 'app' or 'cli'." ;;
esac

if [[ "${HEADLESS_API_MODE}" =~ ^(1|true|yes)$ ]]; then
  echo "TypeWhisper direct headless API workflow smoke."
else
  echo "TypeWhisper hidden app workflow smoke, not daemon verification."
fi

require_command defaults
require_command jq
require_command curl
require_command say
require_command ffmpeg
require_command nc
require_command rg
require_command osascript

[[ -d "${APP_PATH}" ]] || die "App not found: ${APP_PATH}"
[[ "${SMOKE_ITERATIONS}" =~ ^[1-9][0-9]*$ ]] || die "TYPEWHISPER_SMOKE_ITERATIONS must be a positive integer."
if [[ -n "${MAX_RSS_DELTA_KB}" ]]; then
  [[ "${MAX_RSS_DELTA_KB}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_MAX_RSS_DELTA_KB must be an integer."
fi
if [[ "${CLI_PATH}" == */* ]]; then
  [[ -x "${CLI_PATH}" ]] || die "CLI not executable: ${CLI_PATH}"
else
  require_command "${CLI_PATH}"
fi

mkdir -p "${SUPPORT_DIR}"

if [[ -n "$(find_typewhisper_pid)" ]]; then
  APP_WAS_RUNNING=1
  quit_typewhisper
fi

if [[ -f "${DISCOVERY_FILE}" ]]; then
  cp "${DISCOVERY_FILE}" "${DISCOVERY_BACKUP}"
  DISCOVERY_FILE_EXISTED=1
fi
if [[ -f "${PORT_FILE}" ]]; then
  cp "${PORT_FILE}" "${PORT_BACKUP}"
  PORT_FILE_EXISTED=1
fi
rm -f "${DISCOVERY_FILE}" "${PORT_FILE}"

if defaults read "${PREF_DOMAIN}" >/dev/null 2>&1; then
  PREF_DOMAIN_EXISTED=1
fi
if defaults export "${PREF_DOMAIN}" "${PREF_BACKUP}" >/dev/null 2>&1; then
  PREF_EXPORTED=1
fi

defaults write "${PREF_DOMAIN}" apiServerEnabled -bool true
if [[ "${HEADLESS_API_MODE}" =~ ^(1|true|yes)$ ]]; then
  [[ "${HEADLESS_API_PORT}" =~ ^[1-9][0-9]*$ ]] || die "TYPEWHISPER_HEADLESS_API_PORT must be a positive integer."
  defaults write "${PREF_DOMAIN}" apiServerPort -int "${HEADLESS_API_PORT}"
  defaults write "${PREF_DOMAIN}" apiServerRequiresAuthentication -bool false
else
  defaults write "${PREF_DOMAIN}" apiServerRequiresAuthentication -bool true
fi
defaults write "${PREF_DOMAIN}" selectedEngine -string "${ENGINE}"
defaults write "${PREF_DOMAIN}" selectedModelId -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.enabled" -bool true
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.selectedModel" -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.loadedModel" -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.selectedVersion" -string v3
defaults write "${PREF_DOMAIN}" llmProviderType -string "${WORKFLOW_PROVIDER}"
defaults write "${PREF_DOMAIN}" llmCloudModel -string "${WORKFLOW_MODEL}"
defaults write "${PREF_DOMAIN}" workflowDefaultLLMProviderId -string "${WORKFLOW_PROVIDER}"
defaults write "${PREF_DOMAIN}" workflowDefaultLLMCloudModel -string "${WORKFLOW_MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.gemma4.enabled" -bool true
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.gemma4.selectedLLMModel" -string "${WORKFLOW_MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.gemma4.loadedModel" -string "${WORKFLOW_MODEL}"

if [[ "${HEADLESS_API_MODE}" =~ ^(1|true|yes)$ ]]; then
  if [[ "${HEADLESS_LAUNCHER}" == "cli" ]]; then
    CLI_SERVE_DISCOVERY_ARGS=()
    [[ "${FLAVOR}" == "dev" ]] && CLI_SERVE_DISCOVERY_ARGS=(--dev)
    "${CLI_PATH}" "${CLI_SERVE_DISCOVERY_ARGS[@]}" \
      --app-path "${APP_PATH}" \
      --port "${HEADLESS_API_PORT}" \
      --no-auth \
      serve > "${TMP_DIR}/headless.stdout" 2> "${TMP_DIR}/headless.stderr" &
    CLI_SERVE_PID=$!
  else
    "${APP_PATH}/Contents/MacOS/TypeWhisper" \
      --headless-api \
      --api-port "${HEADLESS_API_PORT}" \
      --api-no-auth > "${TMP_DIR}/headless.stdout" 2> "${TMP_DIR}/headless.stderr" &
  fi
else
  open -gj "${APP_PATH}"
fi

for _ in {1..20}; do
  PID="$(find_typewhisper_pid)"
  if [[ -n "${PID}" ]]; then
    break
  fi
  sleep 1
done

for _ in {1..60}; do
  if [[ -f "${DISCOVERY_FILE}" ]] && jq -e '.port' "${DISCOVERY_FILE}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

[[ -f "${DISCOVERY_FILE}" ]] || die "API discovery file not found: ${DISCOVERY_FILE}"

PORT="$(jq -r '.port' "${DISCOVERY_FILE}")"
TOKEN="$(jq -r '.token // empty' "${DISCOVERY_FILE}")"
[[ "${PORT}" =~ ^[0-9]+$ ]] || die "Invalid API discovery port: ${PORT}"

TCP_READY=0
for _ in {1..30}; do
  if nc -z 127.0.0.1 "${PORT}" >/dev/null 2>&1; then
    TCP_READY=1
    break
  fi
  sleep 1
done
[[ "${TCP_READY}" == "1" ]] || die "TCP port did not become ready on 127.0.0.1:${PORT}"

CURL_AUTH_ARGS=()
if [[ -n "${TOKEN}" ]]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${TOKEN}")
fi

STATUS_READY=0
for _ in {1..30}; do
  if curl -fsS "${CURL_AUTH_ARGS[@]}" "http://127.0.0.1:${PORT}/v1/status" > "${TMP_DIR}/status.json" 2>/dev/null; then
    STATUS_READY=1
    break
  fi
  sleep 1
done
[[ "${STATUS_READY}" == "1" ]] || die "API status did not become ready on 127.0.0.1:${PORT}"

if [[ ! "${AWAIT_DOWNLOAD}" =~ ^(1|true|yes)$ ]]; then
  MODEL_READY=0
  for _ in {1..300}; do
    curl -fsS "${CURL_AUTH_ARGS[@]}" "http://127.0.0.1:${PORT}/v1/status" > "${TMP_DIR}/status.json" 2>/dev/null || true
    if jq -e --arg engine "${ENGINE}" --arg model "${MODEL}" \
      '.status == "ready" and .engine == $engine and .model == $model' \
      "${TMP_DIR}/status.json" >/dev/null 2>&1; then
      MODEL_READY=1
      break
    fi
    sleep 1
  done
  [[ "${MODEL_READY}" == "1" ]] || die "Cached model did not restore without download: $(cat "${TMP_DIR}/status.json" 2>/dev/null || true)"
fi

say -o "${AUDIO_AIFF}" "TypeWhisper smoke test."
ffmpeg -y -hide_banner -loglevel error -i "${AUDIO_AIFF}" -ar 16000 -ac 1 "${AUDIO_WAV}"

CLI_DISCOVERY_ARGS=()
case "${TYPEWHISPER_CLI_DEV_MODE:-}" in
  1 | true | yes) CLI_DISCOVERY_ARGS=(--dev) ;;
  0 | false | no) ;;
  "") [[ "${FLAVOR}" == "dev" ]] && CLI_DISCOVERY_ARGS=(--dev) ;;
  *) die "TYPEWHISPER_CLI_DEV_MODE must be 1/true/yes or 0/false/no." ;;
esac
DOWNLOAD_ARGS=()
if [[ "${AWAIT_DOWNLOAD}" =~ ^(1|true|yes)$ ]]; then
  DOWNLOAD_ARGS=(--await-download)
fi

for iteration in $(seq 1 "${SMOKE_ITERATIONS}"); do
  iteration_output="${TMP_DIR}/output-${iteration}.json"
  "${CLI_PATH}" "${CLI_DISCOVERY_ARGS[@]}" --json transcribe "${AUDIO_WAV}" \
    --workflow "${WORKFLOW_NAME}" \
    --engine "${ENGINE}" \
    --model "${MODEL}" \
    "${DOWNLOAD_ARGS[@]}" \
    --workflow-provider "${WORKFLOW_PROVIDER}" \
    --workflow-model "${WORKFLOW_MODEL}" > "${iteration_output}"

  jq -e '.text | strings | length > 0' "${iteration_output}" >/dev/null
  jq -e '.source_text | strings | length > 0' "${iteration_output}" >/dev/null
  jq -e '.workflow_name == "'"${WORKFLOW_NAME}"'"' "${iteration_output}" >/dev/null
  jq -e '.workflow_provider == "'"${WORKFLOW_PROVIDER}"'"' "${iteration_output}" >/dev/null
  jq -e '.workflow_model == "'"${WORKFLOW_MODEL}"'"' "${iteration_output}" >/dev/null
  jq -e '.engine == "'"${ENGINE}"'"' "${iteration_output}" >/dev/null
  cp "${iteration_output}" "${OUTPUT_JSON}"

  if [[ "${iteration}" == "1" && -n "${PID}" ]]; then
    RSS_START_KB="$(rss_kb_for_pid "${PID}")"
  fi
done

if [[ -n "${PID}" ]]; then
  RSS_END_KB="$(rss_kb_for_pid "${PID}")"
  if [[ -n "${MAX_RSS_DELTA_KB}" && -n "${RSS_START_KB}" && -n "${RSS_END_KB}" ]]; then
    rss_delta=$((RSS_END_KB - RSS_START_KB))
    if (( rss_delta > MAX_RSS_DELTA_KB )); then
      die "RSS grew by ${rss_delta} KB, above TYPEWHISPER_MAX_RSS_DELTA_KB=${MAX_RSS_DELTA_KB}."
    fi
  fi
fi

if [[ -n "${PID}" ]]; then
  ps -o pid,rss,command -p "${PID}" | tee "${RSS_OUTPUT}"
fi

log show --start "${LOG_START_DATE}" --predicate 'process == "TypeWhisper"' --style compact > "${LOG_OUTPUT}" 2>/dev/null || true
if rg -i 'crash|uncaught exception|fatal error|EXC_BAD|EXC_CRASH|segmentation fault' "${LOG_OUTPUT}" >/dev/null; then
  die "Crash-like log entry found in ${LOG_OUTPUT}."
fi

jq -n \
  --arg app_path "${APP_PATH}" \
  --arg cli_path "${CLI_PATH}" \
  --arg headless_api "${HEADLESS_API_MODE}" \
  --arg headless_launcher "${HEADLESS_LAUNCHER}" \
  --arg workflow "${WORKFLOW_NAME}" \
  --arg engine "${ENGINE}" \
  --arg model "${MODEL}" \
  --arg workflow_provider "${WORKFLOW_PROVIDER}" \
  --arg workflow_model "${WORKFLOW_MODEL}" \
  --arg iterations "${SMOKE_ITERATIONS}" \
  --arg await_download "${AWAIT_DOWNLOAD}" \
  --arg rss_start_kb "${RSS_START_KB}" \
  --arg rss_end_kb "${RSS_END_KB}" \
  '{
    app_path: $app_path,
    cli_path: $cli_path,
    headless_api: ($headless_api | test("^(1|true|yes)$")),
    headless_launcher: $headless_launcher,
    workflow: $workflow,
    engine: $engine,
    model: $model,
    workflow_provider: $workflow_provider,
    workflow_model: $workflow_model,
    await_download: ($await_download | test("^(1|true|yes)$")),
    iterations: ($iterations | tonumber),
    rss_start_kb: (if $rss_start_kb == "" then null else ($rss_start_kb | tonumber) end),
    rss_end_kb: (if $rss_end_kb == "" then null else ($rss_end_kb | tonumber) end)
  }' > "${SUMMARY_OUTPUT}"

if [[ "${HEADLESS_API_MODE}" =~ ^(1|true|yes)$ ]]; then
  echo "Headless API workflow smoke passed."
else
  echo "Hidden workflow smoke passed."
fi
cat "${SUMMARY_OUTPUT}"
cat "${OUTPUT_JSON}"
