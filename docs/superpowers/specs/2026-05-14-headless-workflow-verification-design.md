# Headless Workflow Verification Design

## Summary

Implement the pragmatic follow-up scope approved as option A: add API and CLI support for running workflows over supplied text or transcription output, add a hidden-launch regression script, and add focused automated coverage for the gaps that can be verified without real macOS UI permissions.

This does not implement a true launchd daemon. The current app is a SwiftUI/AppKit menu bar app with many WindowServer-bound dependencies. True daemon support requires a later TypeWhisperCore split and is outside this pass.

## Goals

- Add an API endpoint that applies an enabled workflow to supplied text.
- Extend transcription API calls so audio can be transcribed and then processed through a workflow.
- Add matching CLI support with a `--workflow` option.
- Add a repeatable hidden-launch smoke script that enables the local API, launches the app hidden, transcribes a known audio file, applies the Aggressive Rewrite workflow through Gemma when available, records RSS/log evidence, and restores preferences.
- Add automated tests for API workflow processing, transcription-plus-workflow behavior, CLI request encoding, widget data persistence surface, error-log/privacy audit surface, and setup permission state where this can be tested without UI permissions.
- Document remaining manual gates for real microphone, Accessibility insertion, live preview rendering, widget rendering, plugin UI, clean-machine/offline model readiness, soak testing, and crash-log audit.

## Non-Goals

- No launchd daemon in this pass.
- No full TypeWhisperCore module extraction in this pass.
- No fake claim that hardware mic, Accessibility insertion, live notch rendering, or WidgetKit rendering are fully automated. These stay explicit manual or soak gates.
- No destructive migration of production plugin data.

## Approach

The low-risk implementation is to reuse existing `WorkflowTextProcessingService` and `WorkflowService` instead of duplicating workflow logic in API handlers. API callers can pass a workflow id or name. The app resolves the workflow, applies the same LLM provider/model selection rules used by normal dictation workflows, and returns the processed text plus metadata.

`/v1/transcribe` and `/v1/transcribe/local-file` will accept the same workflow selector. They will first run STT, then optionally apply the selected workflow to the transcription text. This creates a headless-friendly Parakeet to Aggressive Rewrite to Gemma path without depending on real microphone capture or frontmost-app matching.

The CLI adds `--workflow <id-or-name>` for `transcribe`. A separate `workflow` command is optional; this pass should include it only if it stays small. The main acceptance path is `typewhisper transcribe audio.wav --workflow "Aggressive Rewrite" --engine parakeet --model parakeet-tdt-0.6b-v3 --await-download --json`.

The regression script will use the existing hidden app launch path, because direct executable launch is not a supported SwiftUI/AppKit lifecycle. It will be named as a hidden app smoke rather than true daemon verification.

## API Design

### `POST /v1/workflows/process`

Request JSON:

```json
{
  "workflow_id": "UUID-or-name",
  "workflow": "exact workflow name",
  "text": "raw text to process",
  "detected_language": "en",
  "provider": "Gemma 4 (MLX)",
  "model": "gemma-4-e2b-it-4bit"
}
```

Only one workflow selector and `text` are required. `workflow_id` may be a UUID or exact workflow name. `workflow` resolves by exact workflow name and can be used when the workflow name itself is UUID-shaped. Passing both selectors is rejected. Optional provider/model fields are request-scoped overrides for the workflow processing call, not persisted settings.

For LLM workflows, the effective provider/model is resolved from request overrides first and workflow/default settings second. If a provider can be resolved, the model is validated against that provider's advertised model list. Unknown providers and unsupported models are rejected before processing. Apple Intelligence is treated as a model-less provider, so explicit model overrides are rejected. Apple Translate workflows do not use LLM provider/model metadata; their response still includes `provider` and `model` keys with `null` values.

Response JSON:

```json
{
  "text": "processed text",
  "source_text": "raw text to process",
  "workflow_id": "uuid",
  "workflow_name": "Aggressive Rewrite",
  "provider": "Gemma 4 (MLX)",
  "model": "gemma-4-e2b-it-4bit",
  "processing_time": 0.42
}
```

`provider` and `model` are always present. They may be `null` when no LLM provider/model applies.

Errors:

- `400`: invalid JSON, missing text, missing selector, both selectors present, ambiguous exact-name selector, unknown provider, unsupported model, Apple Intelligence model override.
- `404`: workflow not found.
- `409`: workflow disabled, workflow not processable, missing API key, provider not ready, no provider configured.
- `413`: input too long for the selected LLM provider.
- `503`: selected LLM provider unavailable on this device.
- `500`: provider error or unexpected processing failure.

### `POST /v1/transcribe` and `/v1/transcribe/local-file`

Add multipart fields, headers, and JSON fields:

- `workflow` or `workflow_id`: UUID or exact workflow name.
- `workflow_provider`: optional LLM provider override.
- `workflow_model`: optional LLM model override.

Response adds optional fields when workflow runs:

```json
{
  "text": "processed text",
  "source_text": "raw transcript before workflow",
  "workflow_id": "uuid",
  "workflow_name": "Aggressive Rewrite",
  "engine": "parakeet",
  "model": "parakeet-tdt-0.6b-v3",
  "workflow_provider": "Gemma 4 (MLX)",
  "workflow_model": "gemma-4-e2b-it-4bit"
}
```

When no workflow is requested, existing response shape and behavior remain unchanged.

## CLI Design

Extend `typewhisper transcribe`:

```bash
typewhisper transcribe /tmp/typewhisper-smoke.wav \
  --dev \
  --engine parakeet \
  --model parakeet-tdt-0.6b-v3 \
  --workflow "Aggressive Rewrite" \
  --await-download \
  --json
```

New flags:

- `--workflow <id-or-name>`
- `--workflow-provider <provider-id-or-name>`
- `--workflow-model <model-id>`

The CLI sends these fields to `/v1/transcribe/local-file` for file paths and multipart `/v1/transcribe` for stdin.

## Regression Script

Create `scripts/smoke_hidden_workflow.sh`.

Responsibilities:

- Save original API prefs, engine/model prefs, LLM prefs.
- Set dev prefs for Parakeet + Gemma + API enabled.
- Launch `/Applications/TypeWhisper.app` hidden with `open -gj`.
- Wait for `api-discovery.json` and TCP listen.
- Generate a small WAV with `say` and `ffmpeg`.
- Run CLI transcription with `--workflow "Aggressive Rewrite"`.
- Verify JSON includes non-empty `source_text`, `text`, `engine`, `workflow_name`.
- Capture RSS and recent `log show` excerpts.
- Restore original prefs and API discovery files.

The script must label this as hidden app smoke. It must not call it true daemon verification.

## Tests

Add or extend tests in:

- `TypeWhisperTests/APIRouterAndHandlersTests.swift`
- `TypeWhisperTests/CLISupportTests.swift`
- `TypeWhisperTests/WorkflowServiceTests.swift`
- `TypeWhisperTests/WidgetDataServiceTests.swift` if no suitable file exists
- `TypeWhisperTests/ErrorLogServiceTests.swift` if no suitable file exists

Required automated coverage:

- `/v1/workflows/process` rejects missing text.
- `/v1/workflows/process` resolves workflow by UUID.
- `/v1/workflows/process` resolves workflow by exact name.
- `/v1/workflows/process` rejects disabled workflow.
- `/v1/workflows/process` passes text, provider override, and model override to the workflow processor.
- `/v1/transcribe/local-file` returns unchanged response when no workflow is requested.
- `/v1/transcribe/local-file` applies workflow when requested and includes `source_text`.
- CLI `--workflow`, `--workflow-provider`, and `--workflow-model` serialize correctly for file and stdin paths.
- Widget data save remains background-safe and encodable.
- Error log export redacts or avoids secrets in local API/plugin contexts.
- Setup wizard completion does not get silently treated as a model readiness signal.

## Manual / Soak Gates

Keep these explicit in `docs/release-checklist.md` or a new verification checklist:

- Real mic dictation into TextEdit using a known phrase.
- Accessibility insertion matrix: TextEdit, Notes, browser text area, Slack or similar.
- Live preview/notch visual check with screenshot evidence.
- WidgetKit rendered timeline check.
- Plugin install/update/uninstall UI check.
- Clean-machine/offline model readiness check.
- Two-hour minimum repeated transcribe + workflow memory soak.
- Crash/log audit using `~/Library/Logs/DiagnosticReports` and `log show`.

## Risks

- Real Gemma processing can be slow and model-cache dependent. Tests must use fakes; smoke script can skip live Gemma rewrite with a clear error if model is unavailable.
- Existing API response consumers may assume exact JSON keys. Preserve existing response fields when no workflow is requested.
- Workflow name selectors can be ambiguous. Reject duplicate exact-name matches instead of guessing.
- Hidden app launch is not daemon launch. Documentation and script output must say hidden app smoke.

## Approval

Tyler approved option A on 2026-05-14.
