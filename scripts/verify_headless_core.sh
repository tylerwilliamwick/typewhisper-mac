#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "ERROR: $*" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

derived_data_root="${HOME}/Library/Developer/Xcode/DerivedData"
if [[ -z "${TYPEWHISPER_APP_PATH:-}" ]]; then
  app_path="$(find "${derived_data_root}" -path '*/Build/Products/Debug/TypeWhisper.app' -type d -print 2>/dev/null | head -n 1 || true)"
  [[ -n "${app_path}" ]] || die "Set TYPEWHISPER_APP_PATH to a built TypeWhisper.app."
  export TYPEWHISPER_APP_PATH="${app_path}"
fi

if [[ -z "${TYPEWHISPER_CLI_PATH:-}" ]]; then
  cli_path="$(find "${derived_data_root}" -path '*/Build/Products/Debug/typewhisper-cli' -type f -perm -111 -print 2>/dev/null | head -n 1 || true)"
  [[ -n "${cli_path}" ]] || die "Set TYPEWHISPER_CLI_PATH to a built typewhisper-cli."
  export TYPEWHISPER_CLI_PATH="${cli_path}"
fi

run() {
  echo "+ $*"
  "$@"
}

run git diff --check
run bash -n scripts/smoke_hidden_workflow.sh
run bash -n scripts/smoke_real_dictation_textedit.sh
run bash -n scripts/smoke_headless_idle.sh
run bash -n scripts/smoke_offline_clean_cache.sh

if command -v shellcheck >/dev/null 2>&1; then
  run shellcheck scripts/smoke_hidden_workflow.sh scripts/smoke_real_dictation_textedit.sh scripts/smoke_headless_idle.sh scripts/smoke_offline_clean_cache.sh scripts/verify_headless_core.sh
fi

run xcodebuild test \
  -project TypeWhisper.xcodeproj \
  -scheme TypeWhisper \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:TypeWhisperTests/CLISupportTests \
  -only-testing:TypeWhisperTests/PluginRegistryServiceTests \
  -only-testing:TypeWhisperTests/WidgetDataServiceTests \
  -only-testing:TypeWhisperTests/SetupWizardPermissionTests

run xcodebuild test \
  -project TypeWhisper.xcodeproj \
  -scheme TypeWhisper \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testDictationStartCanSkipWorkflowMatching \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testDictationEndpointsReturnSessionIDAndCompletedTranscription \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testPlainTextUsesPreferredAccessibilityElementWhenAvailable \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testPlainTextUsesVerifiedAccessibilityInsertionWhenAvailable \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testPreserveClipboardAvoidsPasteboardWhenVerifiedAccessibilityInsertionSucceeds \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testPreserveClipboardFallsBackToPasteboardWhenVerifiedAccessibilityInsertionFails \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testApiStartRecording_preservesPermissionDeniedError \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testWorkflowProcessResolvesWorkflowByNameAndUsesOverrides \
  -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testWorkflowPromptProcessingSkipsMemoryAndUsesWorkflowBehavior

run xcodebuild test \
  -project TypeWhisper.xcodeproj \
  -scheme TypeWhisper \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:TypeWhisperTests/StreamingHandlerTests \
  -only-testing:TypeWhisperTests/NotchIndicatorLayoutTests \
  -only-testing:TypeWhisperTests/IndicatorTranscriptPreviewSizingTests

run swift test --package-path TypeWhisperPluginSDK --filter ParakeetPluginTests

run xcodebuild build \
  -project TypeWhisper.xcodeproj \
  -scheme ParakeetPlugin \
  -configuration Debug \
  -destination 'platform=macOS'

export TYPEWHISPER_HEADLESS_API=1
export TYPEWHISPER_HEADLESS_LAUNCHER=cli
export TYPEWHISPER_HEADLESS_API_PORT="${TYPEWHISPER_HEADLESS_API_PORT:-9181}"
export TYPEWHISPER_AWAIT_DOWNLOAD="${TYPEWHISPER_AWAIT_DOWNLOAD:-0}"
export TYPEWHISPER_CLI_DEV_MODE="${TYPEWHISPER_CLI_DEV_MODE:-1}"
export TYPEWHISPER_SMOKE_ITERATIONS="${TYPEWHISPER_SMOKE_ITERATIONS:-20}"
export TYPEWHISPER_MAX_RSS_DELTA_KB="${TYPEWHISPER_MAX_RSS_DELTA_KB:-400000}"
export TYPEWHISPER_RELAUNCH_AFTER_SMOKE="${TYPEWHISPER_RELAUNCH_AFTER_SMOKE:-0}"

run scripts/smoke_hidden_workflow.sh

export TYPEWHISPER_HEADLESS_API_PORT="${TYPEWHISPER_IDLE_API_PORT:-9182}"
export TYPEWHISPER_IDLE_SECONDS="${TYPEWHISPER_IDLE_SECONDS:-15}"
export TYPEWHISPER_LOG_LOOKBACK="${TYPEWHISPER_LOG_LOOKBACK:-10m}"
run scripts/smoke_headless_idle.sh

export TYPEWHISPER_HEADLESS_API_PORT="${TYPEWHISPER_OFFLINE_API_PORT:-9187}"
run scripts/smoke_offline_clean_cache.sh
