#!/usr/bin/env bash
set -euo pipefail

# Real microphone and Accessibility insertion smoke. This intentionally uses
# TextEdit and the dictation API, so it needs macOS microphone and Accessibility
# permission for the selected app bundle.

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
LAUNCH_MODE="${TYPEWHISPER_LAUNCH_MODE:-headless}"
API_PORT="${TYPEWHISPER_HEADLESS_API_PORT:-9138}"
REQUEST_PERMISSIONS="${TYPEWHISPER_REQUEST_PERMISSIONS:-0}"
DICTATION_INPUT_DEVICE="${TYPEWHISPER_DICTATION_INPUT_DEVICE:-}"
DICTATION_OUTPUT_DEVICE="${TYPEWHISPER_DICTATION_OUTPUT_DEVICE:-}"
ENGINE="${TYPEWHISPER_ENGINE:-parakeet}"
MODEL="${TYPEWHISPER_MODEL:-parakeet-tdt-0.6b-v3}"
WORKFLOW_PROVIDER="${TYPEWHISPER_WORKFLOW_PROVIDER:-Gemma 4 (MLX)}"
WORKFLOW_MODEL="${TYPEWHISPER_WORKFLOW_MODEL:-gemma-4-e2b-it-4bit}"
PHRASE="${TYPEWHISPER_DICTATION_PHRASE:-type whisper microphone smoke test}"
EXPECTED="${TYPEWHISPER_DICTATION_EXPECTED:-type whisper}"
LOG_LOOKBACK="${TYPEWHISPER_LOG_LOOKBACK:-10m}"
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
TMP_DIR="$(mktemp -d /tmp/typewhisper-real-dictation.XXXXXX)"
PREF_BACKUP="${TMP_DIR}/prefs.plist"
DISCOVERY_BACKUP="${TMP_DIR}/api-discovery.json"
PORT_BACKUP="${TMP_DIR}/api-port"
AUDIO_AIFF="${TMP_DIR}/warmup.aiff"
AUDIO_WAV="${TMP_DIR}/warmup.wav"
WARMUP_JSON="${TMP_DIR}/warmup.json"
START_JSON="${TMP_DIR}/start.json"
STOP_JSON="${TMP_DIR}/stop.json"
SESSION_JSON="${TMP_DIR}/session.json"
TEXTEDIT_RAW="${TMP_DIR}/textedit.txt"
TEXTEDIT_JSON="${TMP_DIR}/textedit.json"
LOG_OUTPUT="${TMP_DIR}/typewhisper.log"
PREF_EXPORTED=0
PREF_DOMAIN_EXISTED=0
DISCOVERY_FILE_EXISTED=0
PORT_FILE_EXISTED=0
TEXTEDIT_OPENED=0
APP_WAS_RUNNING=0
AUDIO_INPUT_CHANGED=0
AUDIO_OUTPUT_CHANGED=0
ORIGINAL_INPUT_DEVICE=""
ORIGINAL_OUTPUT_DEVICE=""
RELAUNCH_AFTER_SMOKE="${TYPEWHISPER_RELAUNCH_AFTER_SMOKE:-1}"
USER_TCC_DB="${HOME}/Library/Application Support/com.apple.TCC/TCC.db"
SYSTEM_TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

switch_audio_devices() {
  if [[ -n "${DICTATION_INPUT_DEVICE}" || -n "${DICTATION_OUTPUT_DEVICE}" ]]; then
    require_command SwitchAudioSource
  fi

  if [[ -n "${DICTATION_INPUT_DEVICE}" ]]; then
    ORIGINAL_INPUT_DEVICE="$(SwitchAudioSource -c -t input)"
    SwitchAudioSource -s "${DICTATION_INPUT_DEVICE}" -t input >/dev/null \
      || die "Failed to switch input device to: ${DICTATION_INPUT_DEVICE}"
    AUDIO_INPUT_CHANGED=1
  fi

  if [[ -n "${DICTATION_OUTPUT_DEVICE}" ]]; then
    ORIGINAL_OUTPUT_DEVICE="$(SwitchAudioSource -c -t output)"
    SwitchAudioSource -s "${DICTATION_OUTPUT_DEVICE}" -t output >/dev/null \
      || die "Failed to switch output device to: ${DICTATION_OUTPUT_DEVICE}"
    AUDIO_OUTPUT_CHANGED=1
  fi
}

restore_audio_devices() {
  if [[ "${AUDIO_INPUT_CHANGED}" == "1" && -n "${ORIGINAL_INPUT_DEVICE}" ]]; then
    SwitchAudioSource -s "${ORIGINAL_INPUT_DEVICE}" -t input >/dev/null 2>&1 || true
  fi
  if [[ "${AUDIO_OUTPUT_CHANGED}" == "1" && -n "${ORIGINAL_OUTPUT_DEVICE}" ]]; then
    SwitchAudioSource -s "${ORIGINAL_OUTPUT_DEVICE}" -t output >/dev/null 2>&1 || true
  fi
}

find_typewhisper_pid() {
  pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" | head -n 1 || true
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

curl_json() {
  local method="$1"
  local url="$2"
  local output="$3"
  local status

  status="$(curl -sS "${CURL_AUTH_ARGS[@]}" -X "${method}" -o "${output}" -w "%{http_code}" "${url}")" || {
    die "curl failed for ${method} ${url}: $(cat "${output}" 2>/dev/null || true)"
  }
  [[ "${status}" =~ ^2 ]] || die "HTTP ${status} for ${method} ${url}: $(cat "${output}")"
}

tcc_auth_value() {
  local db="$1"
  local service="$2"
  local client="$3"

  sqlite3 "${db}" \
    "select auth_value from access where service='${service}' and client='${client}' order by last_modified desc limit 1;" \
    2>/dev/null || true
}

request_permission_flag() {
  local flag="$1"

  "${APP_EXECUTABLE}" "${flag}" >/dev/null 2>&1 || true
}

require_tcc_permission() {
  local label="$1"
  local db="$2"
  local service="$3"
  local request_flag="$4"
  local auth_value

  auth_value="$(tcc_auth_value "${db}" "${service}" "${BUNDLE_ID}")"
  if [[ "${auth_value}" != "2" && "${REQUEST_PERMISSIONS}" =~ ^(1|true|yes)$ ]]; then
    request_permission_flag "${request_flag}"
    auth_value="$(tcc_auth_value "${db}" "${service}" "${BUNDLE_ID}")"
  fi

  [[ "${auth_value}" == "2" ]] || die "${label} permission is not granted for ${BUNDLE_ID}. Grant it once in System Settings, or rerun with TYPEWHISPER_REQUEST_PERMISSIONS=1 to let this script ask."
}

normalize_for_compare() {
  tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

activate_textedit() {
  osascript <<'APPLESCRIPT' >/dev/null
tell application "TextEdit"
  activate
end tell
tell application "System Events"
  if exists process "TextEdit" then set frontmost of process "TextEdit" to true
end tell
APPLESCRIPT
}

frontmost_bundle_id() {
  osascript -e 'id of application (path to frontmost application as text)' 2>/dev/null || true
}

require_textedit_frontmost() {
  local frontmost

  for _ in {1..10}; do
    activate_textedit
    sleep 0.2
    frontmost="$(frontmost_bundle_id)"
    [[ "${frontmost}" == "com.apple.TextEdit" ]] && return 0
  done

  die "TextEdit did not become frontmost; current frontmost bundle id: ${frontmost:-unknown}"
}

cleanup() {
  local status=$?

  if [[ "${TEXTEDIT_OPENED}" == "1" ]]; then
    osascript <<'APPLESCRIPT' >/dev/null 2>&1 || true
tell application "TextEdit"
  if (count of documents) > 0 then close front document saving no
end tell
APPLESCRIPT
  fi

  log show --last "${LOG_LOOKBACK}" --predicate 'process == "TypeWhisper"' --style compact > "${LOG_OUTPUT}" 2>/dev/null || true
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

  restore_audio_devices

  if [[ "${APP_WAS_RUNNING}" == "1" && "${RELAUNCH_AFTER_SMOKE}" =~ ^(1|true|yes)$ ]]; then
    open -gj "${APP_PATH}" >/dev/null 2>&1 || true
  fi

  echo "Real dictation smoke artifacts: ${TMP_DIR}"
  exit "${status}"
}
trap cleanup EXIT

echo "TypeWhisper real microphone TextEdit insertion smoke."

require_command defaults
require_command jq
require_command curl
require_command say
require_command ffmpeg
require_command osascript
require_command nc
require_command rg

[[ -d "${APP_PATH}" ]] || die "App not found: ${APP_PATH}"
[[ -n "${BUNDLE_ID}" ]] || die "Could not resolve app bundle identifier for ${APP_PATH}."
[[ "${LAUNCH_MODE}" =~ ^(headless|gui)$ ]] || die "TYPEWHISPER_LAUNCH_MODE must be 'headless' or 'gui'."
[[ "${API_PORT}" =~ ^[0-9]+$ ]] || die "TYPEWHISPER_HEADLESS_API_PORT must be numeric."
[[ "${REQUEST_PERMISSIONS}" =~ ^(0|1|false|true|no|yes)$ ]] || die "TYPEWHISPER_REQUEST_PERMISSIONS must be 0 or 1."
APP_EXECUTABLE="${APP_PATH}/Contents/MacOS/TypeWhisper"
[[ -x "${APP_EXECUTABLE}" ]] || die "App executable not found: ${APP_EXECUTABLE}"
if [[ "${CLI_PATH}" == */* ]]; then
  [[ -x "${CLI_PATH}" ]] || die "CLI not executable: ${CLI_PATH}"
else
  require_command "${CLI_PATH}"
fi
switch_audio_devices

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
defaults write "${PREF_DOMAIN}" apiServerRequiresAuthentication -bool true
defaults write "${PREF_DOMAIN}" setupWizardCompleted -bool true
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

require_tcc_permission "Microphone" "${USER_TCC_DB}" "kTCCServiceMicrophone" "--request-microphone-permission"
require_tcc_permission "Accessibility" "${SYSTEM_TCC_DB}" "kTCCServiceAccessibility" "--request-accessibility-permission"

if [[ "${LAUNCH_MODE}" == "headless" ]]; then
  "${APP_EXECUTABLE}" --headless-api --api-port "${API_PORT}" --api-no-auth >/dev/null 2>&1 &
else
  open -n -gj "${APP_PATH}"
fi
for _ in {1..20}; do
  PID="$(find_typewhisper_pid)"
  if [[ -n "${PID}" ]]; then
    break
  fi
  sleep 1
done
[[ -n "${PID}" ]] || die "TypeWhisper process did not start for ${APP_PATH}."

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

for _ in {1..30}; do
  if nc -z 127.0.0.1 "${PORT}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

CURL_AUTH_ARGS=()
if [[ -n "${TOKEN}" ]]; then
  CURL_AUTH_ARGS=(-H "Authorization: Bearer ${TOKEN}")
fi

say -o "${AUDIO_AIFF}" "TypeWhisper warmup."
ffmpeg -y -hide_banner -loglevel error -i "${AUDIO_AIFF}" -ar 16000 -ac 1 "${AUDIO_WAV}"

CLI_DISCOVERY_ARGS=()
case "${TYPEWHISPER_CLI_DEV_MODE:-}" in
  1 | true | yes) CLI_DISCOVERY_ARGS=(--dev) ;;
  0 | false | no) ;;
  "") [[ "${FLAVOR}" == "dev" ]] && CLI_DISCOVERY_ARGS=(--dev) ;;
  *) die "TYPEWHISPER_CLI_DEV_MODE must be 1/true/yes or 0/false/no." ;;
esac

"${CLI_PATH}" "${CLI_DISCOVERY_ARGS[@]}" --json transcribe "${AUDIO_WAV}" \
  --engine "${ENGINE}" \
  --model "${MODEL}" \
  --await-download > "${WARMUP_JSON}"
jq -e '.text | strings | length > 0' "${WARMUP_JSON}" >/dev/null

osascript <<'APPLESCRIPT' >/dev/null
tell application "TextEdit"
  activate
  make new document with properties {text:""}
end tell
APPLESCRIPT
TEXTEDIT_OPENED=1
require_textedit_frontmost

curl_json POST "http://127.0.0.1:${PORT}/v1/dictation/start?skip_workflows=1" "${START_JSON}"
SESSION_ID="$(jq -r '.id // empty' "${START_JSON}")"
[[ -n "${SESSION_ID}" ]] || die "Dictation start did not return a session id."

say "${PHRASE}"
require_textedit_frontmost
sleep "${TYPEWHISPER_DICTATION_SETTLE_SECONDS:-1}"
curl_json POST "http://127.0.0.1:${PORT}/v1/dictation/stop" "${STOP_JSON}"

for _ in {1..60}; do
  activate_textedit
  curl -fsS "${CURL_AUTH_ARGS[@]}" "http://127.0.0.1:${PORT}/v1/dictation/transcription?id=${SESSION_ID}" > "${SESSION_JSON}" || true
  status="$(jq -r '.status // empty' "${SESSION_JSON}" 2>/dev/null || true)"
  case "${status}" in
    completed | failed) break ;;
  esac
  sleep 1
done

jq -e '.status == "completed"' "${SESSION_JSON}" >/dev/null || die "Dictation did not complete: $(cat "${SESSION_JSON}")"
jq -e '.transcription.text | strings | length > 0' "${SESSION_JSON}" >/dev/null
sleep "${TYPEWHISPER_TEXT_INSERTION_SETTLE_SECONDS:-1}"

osascript <<'APPLESCRIPT' > "${TEXTEDIT_RAW}"
tell application "TextEdit"
  if (count of documents) is 0 then return ""
  return text of front document
end tell
APPLESCRIPT
jq -Rs '{ text: . }' < "${TEXTEDIT_RAW}" > "${TEXTEDIT_JSON}"

expected_lower="$(printf '%s' "${EXPECTED}" | tr '[:upper:]' '[:lower:]')"
transcript_lower="$(jq -r '.transcription.text' "${SESSION_JSON}" | tr '[:upper:]' '[:lower:]')"
textedit_lower="$(jq -r '.text' "${TEXTEDIT_JSON}" | tr '[:upper:]' '[:lower:]')"
transcript_normalized="$(jq -r '.transcription.text' "${SESSION_JSON}" | normalize_for_compare)"
textedit_normalized="$(jq -r '.text' "${TEXTEDIT_JSON}" | normalize_for_compare)"
[[ "${transcript_lower}" == *"${expected_lower}"* ]] || die "Transcript did not contain expected text '${EXPECTED}': ${transcript_lower}"
[[ "${textedit_lower}" == *"${expected_lower}"* ]] || die "TextEdit did not contain expected text '${EXPECTED}': ${textedit_lower}"
[[ "${textedit_normalized}" == "${transcript_normalized}" ]] || die "TextEdit text did not match transcript. transcript=${transcript_normalized} textedit=${textedit_normalized}"

log show --last "${LOG_LOOKBACK}" --predicate 'process == "TypeWhisper"' --style compact > "${LOG_OUTPUT}" 2>/dev/null || true
if rg -i 'crash|uncaught exception|fatal error|EXC_BAD|EXC_CRASH|segmentation fault' "${LOG_OUTPUT}" >/dev/null; then
  die "Crash-like log entry found in ${LOG_OUTPUT}."
fi

echo "Real dictation TextEdit smoke passed."
cat "${SESSION_JSON}"
cat "${TEXTEDIT_JSON}"
