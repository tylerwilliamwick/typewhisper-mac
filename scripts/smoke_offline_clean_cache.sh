#!/usr/bin/env bash
set -euo pipefail

DEFAULT_DEV_APP_PATH="/Applications/TypeWhisper Dev.app"
DEFAULT_PROD_APP_PATH="/Applications/TypeWhisper.app"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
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
HEADLESS_API_PORT="${TYPEWHISPER_HEADLESS_API_PORT:-9187}"
ENGINE="${TYPEWHISPER_ENGINE:-parakeet}"
MODEL="${TYPEWHISPER_MODEL:-parakeet-tdt-0.6b-v3}"
TMP_DIR="$(mktemp -d /tmp/typewhisper-offline-clean.XXXXXX)"
ORIGINAL_HOME="${HOME}"
ISOLATED_HOME="${TMP_DIR}/home"
ISOLATED_TMP="${TMP_DIR}/tmp"
ISOLATED_APP_SUPPORT="${TMP_DIR}/Application Support/TypeWhisper"
LOG_START_DATE="$(date '+%Y-%m-%d %H:%M:%S')"
PREF_DOMAIN="com.typewhisper.mac"
[[ "${FLAVOR}" == "dev" ]] && PREF_DOMAIN="com.typewhisper.mac.dev"
APP_PID=""
PARAKEET_PLUGIN_BUNDLE="${TYPEWHISPER_PARAKEET_PLUGIN_BUNDLE:-$(dirname "${APP_PATH}")/ParakeetPlugin.bundle}"

find_typewhisper_pid() {
  pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" | head -n 1 || true
}

cleanup() {
  local pid

  pid="$(find_typewhisper_pid)"
  [[ -n "${pid}" ]] && kill "${pid}" >/dev/null 2>&1 || true
  for _ in {1..10}; do
    pid="$(find_typewhisper_pid)"
    [[ -z "${pid}" ]] && break
    sleep 1
  done
  while read -r pid; do
    [[ -n "${pid}" ]] && kill -9 "${pid}" >/dev/null 2>&1 || true
  done < <(pgrep -f "${APP_PATH}/Contents/MacOS/TypeWhisper" || true)

  export HOME="${ORIGINAL_HOME}"
}
trap cleanup EXIT

require_command curl
require_command defaults
require_command ffmpeg
require_command jq
require_command log
require_command nc
require_command rg
require_command say

[[ -d "${APP_PATH}" ]] || die "TypeWhisper app not found: ${APP_PATH}"
if [[ "${CLI_PATH}" == */* ]]; then
  [[ -x "${CLI_PATH}" ]] || die "CLI not executable: ${CLI_PATH}"
else
  require_command "${CLI_PATH}"
fi

mkdir -p \
  "${ISOLATED_HOME}/Library/Application Support" \
  "${ISOLATED_HOME}/Library/Caches" \
  "${ISOLATED_HOME}/Library/Preferences" \
  "${ISOLATED_TMP}" \
  "${ISOLATED_APP_SUPPORT}/Plugins"

[[ -d "${PARAKEET_PLUGIN_BUNDLE}" ]] || die "Parakeet plugin bundle not found: ${PARAKEET_PLUGIN_BUNDLE}"
cp -R "${PARAKEET_PLUGIN_BUNDLE}" "${ISOLATED_APP_SUPPORT}/Plugins/ParakeetPlugin.bundle"

export HOME="${ISOLATED_HOME}"
export TMPDIR="${ISOLATED_TMP}"
export XDG_CACHE_HOME="${ISOLATED_HOME}/Library/Caches"
export HF_HOME="${ISOLATED_HOME}/Library/Caches/huggingface"
export HF_HUB_CACHE="${HF_HOME}/hub"
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export TYPEWHISPER_FLUIDAUDIO_MODELS_DIR="${TMP_DIR}/FluidAudio/Models"
export TYPEWHISPER_APP_SUPPORT_DIR="${ISOLATED_APP_SUPPORT}"
export TYPEWHISPER_REQUEST_PERMISSIONS=0

defaults write "${PREF_DOMAIN}" apiServerEnabled -bool true
defaults write "${PREF_DOMAIN}" apiServerPort -int "${HEADLESS_API_PORT}"
defaults write "${PREF_DOMAIN}" apiServerRequiresAuthentication -bool false
defaults write "${PREF_DOMAIN}" setupWizardCompleted -bool true
defaults write "${PREF_DOMAIN}" selectedEngine -string "${ENGINE}"
defaults write "${PREF_DOMAIN}" selectedModelId -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.enabled" -bool true
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.selectedModel" -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.loadedModel" -string "${MODEL}"
defaults write "${PREF_DOMAIN}" "plugin.com.typewhisper.parakeet.selectedVersion" -string v3

"${APP_PATH}/Contents/MacOS/TypeWhisper" \
  --headless-api \
  --api-port "${HEADLESS_API_PORT}" \
  --api-no-auth > "${TMP_DIR}/headless.stdout" 2> "${TMP_DIR}/headless.stderr" &

for _ in {1..60}; do
  APP_PID="$(find_typewhisper_pid)"
  if [[ -n "${APP_PID}" ]] && nc -z 127.0.0.1 "${HEADLESS_API_PORT}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
[[ -n "${APP_PID}" ]] || die "Headless app process did not start."
nc -z 127.0.0.1 "${HEADLESS_API_PORT}" >/dev/null 2>&1 || die "Headless API port did not open."

curl -fsS "http://127.0.0.1:${HEADLESS_API_PORT}/v1/status" > "${TMP_DIR}/status-before.json"

say -o "${TMP_DIR}/offline.aiff" "TypeWhisper offline clean cache test."
ffmpeg -y -hide_banner -loglevel error -i "${TMP_DIR}/offline.aiff" -ar 16000 -ac 1 "${TMP_DIR}/offline.wav"

CLI_DISCOVERY_ARGS=()
[[ "${FLAVOR}" == "dev" ]] && CLI_DISCOVERY_ARGS=(--dev)

set +e
"${CLI_PATH}" "${CLI_DISCOVERY_ARGS[@]}" --json transcribe "${TMP_DIR}/offline.wav" \
  --port "${HEADLESS_API_PORT}" \
  --engine "${ENGINE}" \
  --model "${MODEL}" > "${TMP_DIR}/transcribe.stdout" 2> "${TMP_DIR}/transcribe.stderr"
TRANSCRIBE_STATUS=$?
set -e

if [[ "${TRANSCRIBE_STATUS}" == "0" ]]; then
  die "Expected clean no-cache offline transcription to fail, but it succeeded: $(cat "${TMP_DIR}/transcribe.stdout")"
fi

cat "${TMP_DIR}/transcribe.stdout" "${TMP_DIR}/transcribe.stderr" > "${TMP_DIR}/transcribe.combined" 2>/dev/null || true
if ! rg -i 'not configured|downloaded weights|model|offline|network|internet|hugging face|hub' "${TMP_DIR}/transcribe.combined" >/dev/null; then
  die "Offline no-cache failure did not mention model/offline readiness: $(cat "${TMP_DIR}/transcribe.combined")"
fi

log show --style compact --predicate 'process == "TypeWhisper" OR subsystem CONTAINS "TypeWhisper" OR subsystem CONTAINS "typewhisper"' --start "${LOG_START_DATE}" > "${TMP_DIR}/typewhisper.log" 2>/dev/null || true
if rg -i 'fatal error|uncaught exception|segmentation fault|signal 11|crash' "${TMP_DIR}/typewhisper.log" >/dev/null 2>&1; then
  die "Crash-like log entry found: ${TMP_DIR}/typewhisper.log"
fi

jq -n \
  --arg app_path "${APP_PATH}" \
  --arg cli_path "${CLI_PATH}" \
  --arg home "${ISOLATED_HOME}" \
  --arg cache "${XDG_CACHE_HOME}" \
  --arg hf_home "${HF_HOME}" \
  --arg port "${HEADLESS_API_PORT}" \
  --arg exit_code "${TRANSCRIBE_STATUS}" \
  '{
    app_path: $app_path,
    cli_path: $cli_path,
    isolated_home: $home,
    isolated_cache: $cache,
    isolated_app_support: env.TYPEWHISPER_APP_SUPPORT_DIR,
    hf_home: $hf_home,
    fluid_audio_models_dir: env.TYPEWHISPER_FLUIDAUDIO_MODELS_DIR,
    port: ($port | tonumber),
    transcribe_exit_code: ($exit_code | tonumber),
    expected_result: "clean no-cache offline transcription fails without touching user model caches"
  }' > "${TMP_DIR}/summary.json"

echo "Offline clean-cache smoke passed."
cat "${TMP_DIR}/summary.json"
echo "Offline clean-cache smoke artifacts: ${TMP_DIR}"
