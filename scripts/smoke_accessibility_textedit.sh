#!/usr/bin/env bash
set -euo pipefail

APP_PATH="${TYPEWHISPER_APP_PATH:-/Applications/TypeWhisper.app}"
APP_EXECUTABLE="${APP_PATH}/Contents/MacOS/TypeWhisper"
SMOKE_TEXT="${TYPEWHISPER_ACCESSIBILITY_SMOKE_TEXT:-TypeWhisper accessibility smoke $(date +%s)}"
SYSTEM_TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"
TMP_DIR="$(mktemp -d /tmp/typewhisper-accessibility.XXXXXX)"
TEXTEDIT_RAW="${TMP_DIR}/textedit.txt"

die() {
  echo "ERROR: $*" >&2
  echo "Accessibility smoke artifacts: ${TMP_DIR}"
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

bundle_identifier() {
  defaults read "${APP_PATH}/Contents/Info" CFBundleIdentifier 2>/dev/null || true
}

tcc_auth_value() {
  local service="$1"
  local client="$2"

  sqlite3 "${SYSTEM_TCC_DB}" \
    "select auth_value from access where service='${service}' and client='${client}' order by last_modified desc limit 1;" \
    2>/dev/null || true
}

cleanup() {
  osascript <<'APPLESCRIPT' >/dev/null 2>&1 || true
tell application "TextEdit"
  if (count of documents) > 0 then close front document saving no
end tell
APPLESCRIPT
}
trap cleanup EXIT

echo "TypeWhisper Accessibility TextEdit smoke."

require_command defaults
require_command sqlite3
require_command osascript

[[ -d "${APP_PATH}" ]] || die "App not found: ${APP_PATH}"
[[ -x "${APP_EXECUTABLE}" ]] || die "App executable not found: ${APP_EXECUTABLE}"

BUNDLE_ID="$(bundle_identifier)"
[[ -n "${BUNDLE_ID}" ]] || die "Could not resolve bundle identifier."

"${APP_EXECUTABLE}" --request-accessibility-permission >/dev/null 2>&1 || true
AUTH_VALUE="$(tcc_auth_value "kTCCServiceAccessibility" "${BUNDLE_ID}")"
[[ "${AUTH_VALUE}" == "2" ]] || die "Accessibility permission is not granted for ${BUNDLE_ID}."

osascript <<'APPLESCRIPT' >/dev/null
tell application "TextEdit"
  activate
  make new document with properties {text:""}
end tell
tell application "System Events"
  if exists process "TextEdit" then set frontmost of process "TextEdit" to true
end tell
APPLESCRIPT

for _ in {1..20}; do
  FRONTMOST="$(osascript -e 'id of application (path to frontmost application as text)' 2>/dev/null || true)"
  [[ "${FRONTMOST}" == "com.apple.TextEdit" ]] && break
  sleep 0.2
done
[[ "${FRONTMOST:-}" == "com.apple.TextEdit" ]] || die "TextEdit did not become frontmost."

"${APP_EXECUTABLE}" --smoke-accessibility-insert "${SMOKE_TEXT}"
sleep 0.5

osascript <<'APPLESCRIPT' > "${TEXTEDIT_RAW}"
tell application "TextEdit"
  if (count of documents) is 0 then return ""
  return text of front document
end tell
APPLESCRIPT

if ! grep -F "${SMOKE_TEXT}" "${TEXTEDIT_RAW}" >/dev/null; then
  die "TextEdit did not contain smoke text: $(cat "${TEXTEDIT_RAW}")"
fi

echo "Accessibility TextEdit smoke passed."
echo "Accessibility smoke artifacts: ${TMP_DIR}"
