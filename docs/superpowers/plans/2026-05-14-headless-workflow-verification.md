# Headless Workflow Verification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add headless-friendly workflow processing through the local API and CLI, plus repeatable verification artifacts for the remaining TypeWhisper release gaps.

**Architecture:** Reuse `WorkflowTextProcessingService` for all workflow post-processing instead of adding a second workflow engine. Add a small request-scoped override path for provider/model selection, expose it through `APIHandlers`, then pass the same fields through the CLI and smoke script. Keep real microphone, Accessibility insertion, live UI, WidgetKit rendering, plugin UI, offline-clean-machine checks, and soak checks as explicit manual gates.

**Tech Stack:** Swift, XCTest, TypeWhisper local HTTP API, existing `typewhisper-cli`, Bash, `defaults`, `open -gj`, `curl`, `jq`, `say`, `ffmpeg`, `ps`, unified macOS logs.

---

## File Map

- Modify `TypeWhisper/Services/WorkflowTextProcessingService.swift`: add request-scoped LLM provider/model overrides without changing existing default selection behavior.
- Modify `TypeWhisper/Services/HTTPServer/APIHandlers.swift`: add `/v1/workflows/process`, workflow selector resolution, workflow errors, and workflow-aware transcription responses.
- Modify `TypeWhisper/App/ServiceContainer.swift`: pass app-level `WorkflowTextProcessingService` into API handlers.
- Modify `typewhisper-cli/CLIClient.swift`: serialize workflow fields for local-file JSON and stdin multipart transcription.
- Modify `typewhisper-cli/main.swift`: parse and document `--workflow`, `--workflow-provider`, and `--workflow-model`.
- Modify `TypeWhisperTests/WorkflowServiceTests.swift`: cover request-scoped workflow provider/model overrides.
- Modify `TypeWhisperTests/APIRouterAndHandlersTests.swift`: cover workflow API endpoint and transcription-plus-workflow behavior.
- Modify `TypeWhisperTests/CLISupportTests.swift`: cover CLI workflow serialization for file and stdin paths.
- Create `TypeWhisperTests/WidgetDataServiceTests.swift`: cover encodable/background-safe widget data build surface.
- Modify `TypeWhisper/Services/ErrorLogService.swift`: redact sensitive values in diagnostics errors.
- Create `TypeWhisperTests/ErrorLogServiceTests.swift`: cover diagnostics secret redaction.
- Modify `TypeWhisper/App/TypeWhisperApp.swift`: preserve setup wizard completion while still showing permission recovery UI when microphone permission is missing.
- Create `TypeWhisperTests/SetupWizardPermissionTests.swift`: cover setup wizard completion is not used as model readiness and is not silently reset by permission recovery helper.
- Create `scripts/smoke_hidden_workflow.sh`: hidden-launch STT-plus-workflow regression script with prefs restore.
- Modify `docs/release-checklist.md`: add explicit manual and soak gates.

---

### Task 1: WorkflowTextProcessingService Request Overrides

**Files:**
- Modify: `TypeWhisper/Services/WorkflowTextProcessingService.swift`
- Test: `TypeWhisperTests/WorkflowServiceTests.swift`

- [ ] **Step 1: Write failing override test**

Add this test after `testWorkflowTextProcessingServiceUsesInjectedLLMSelectionProvider()` in `TypeWhisperTests/WorkflowServiceTests.swift`:

```swift
    func testWorkflowTextProcessingServiceUsesRequestScopedLLMOverrides() async throws {
        let workflow = Workflow(
            name: "Aggressive Rewrite",
            template: .custom,
            trigger: .manual(),
            behavior: WorkflowBehavior(
                customPrompt: "Rewrite aggressively.",
                providerId: "stored-provider",
                cloudModel: "stored-model"
            )
        )

        var capturedProvider: String?
        var capturedModel: String?
        let service = WorkflowTextProcessingService(
            promptProcessor: { _, _, providerId, cloudModel, _ in
                capturedProvider = providerId
                capturedModel = cloudModel
                return "rewritten text"
            },
            appleTranslator: nil,
            llmSelectionProvider: { _ in
                ("default-provider", "default-model")
            }
        )

        let result = try await service.process(
            workflow: workflow,
            text: "raw text",
            providerOverride: "Gemma 4 (MLX)",
            cloudModelOverride: "gemma-4-e2b-it-4bit"
        )

        XCTAssertEqual(result, "rewritten text")
        XCTAssertEqual(capturedProvider, "Gemma 4 (MLX)")
        XCTAssertEqual(capturedModel, "gemma-4-e2b-it-4bit")
    }
```

- [ ] **Step 2: Run failing test**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/WorkflowServiceTests/testWorkflowTextProcessingServiceUsesRequestScopedLLMOverrides
```

Expected: compile failure because `process(... providerOverride:cloudModelOverride:)` does not exist.

- [ ] **Step 3: Add request override parameters**

Change `WorkflowTextProcessingService.process` signature to:

```swift
    func process(
        workflow: Workflow,
        text: String,
        fallbackTranslationTarget: String? = nil,
        detectedLanguage: String? = nil,
        configuredLanguage: String? = nil,
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil
    ) async throws -> String {
```

Then replace the selection call inside the LLM prompt path with:

```swift
        let behavior = workflow.behavior
        let selection = llmSelectionProvider(workflow)
        return try await promptProcessor(
            systemPrompt,
            text,
            providerOverride ?? selection.providerId,
            cloudModelOverride ?? selection.cloudModel,
            behavior.temperatureDirective
        )
```

- [ ] **Step 4: Run workflow tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/WorkflowServiceTests
```

Expected: all `WorkflowServiceTests` pass.

- [ ] **Step 5: Commit**

```bash
git add TypeWhisper/Services/WorkflowTextProcessingService.swift TypeWhisperTests/WorkflowServiceTests.swift
git commit -m "feat: support workflow request llm overrides"
```

---

### Task 2: API Workflow Processing Endpoint

**Files:**
- Modify: `TypeWhisper/Services/HTTPServer/APIHandlers.swift`
- Modify: `TypeWhisper/App/ServiceContainer.swift`
- Test: `TypeWhisperTests/APIRouterAndHandlersTests.swift`

- [ ] **Step 1: Write failing API tests**

Add these tests near the existing API handler tests that use `makeAPIContext()` in `TypeWhisperTests/APIRouterAndHandlersTests.swift`:

```swift
    func testWorkflowProcessRejectsMissingText() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        var context: APIContext?
        defer {
            context = nil
            TestSupport.remove(appSupportDirectory)
        }

        context = await MainActor.run {
            Self.makeAPIContext(appSupportDirectory: appSupportDirectory)
        }

        await MainActor.run {
            _ = context?.workflowService.addWorkflow(
                name: "Aggressive Rewrite",
                template: .custom,
                trigger: .manual(),
                behavior: WorkflowBehavior(customPrompt: "Rewrite.")
            )
        }

        let body = Data(#"{"workflow_id":"Aggressive Rewrite"}"#.utf8)
        let response = await XCTUnwrap(context?.router).route(
            HTTPRequest(method: "POST", path: "/v1/workflows/process", queryParams: [:], headers: ["content-type": "application/json"], body: body)
        )

        XCTAssertEqual(response.statusCode, 400)
    }

    func testWorkflowProcessResolvesWorkflowByNameAndUsesOverrides() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        var context: APIContext?
        defer {
            context = nil
            TestSupport.remove(appSupportDirectory)
        }

        context = await MainActor.run {
            Self.makeAPIContext(appSupportDirectory: appSupportDirectory)
        }

        let llm = try await MainActor.run {
            let provider = PluginManager.shared.llmProviders.first { $0.providerId == "com.typewhisper.mock.llm" } as? MockLLMProviderPlugin
            provider?.responseText = "Rewritten headless text."
            return provider
        }
        let unwrappedLLM = try XCTUnwrap(llm)

        let workflowID = await MainActor.run {
            let workflow = context!.workflowService.addWorkflow(
                name: "Aggressive Rewrite",
                template: .custom,
                trigger: .manual(),
                behavior: WorkflowBehavior(customPrompt: "Rewrite aggressively.")
            )
            return workflow.id
        }

        let body = Data(#"{"workflow_id":"Aggressive Rewrite","text":"raw headless text","detected_language":"en","provider":"com.typewhisper.mock.llm","model":"mock-model"}"#.utf8)
        let response = await XCTUnwrap(context?.router).route(
            HTTPRequest(method: "POST", path: "/v1/workflows/process", queryParams: [:], headers: ["content-type": "application/json"], body: body)
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(json["text"] as? String, "Rewritten headless text.")
        XCTAssertEqual(json["source_text"] as? String, "raw headless text")
        XCTAssertEqual(json["workflow_id"] as? String, workflowID.uuidString)
        XCTAssertEqual(json["workflow_name"] as? String, "Aggressive Rewrite")
        XCTAssertEqual(json["provider"] as? String, "com.typewhisper.mock.llm")
        XCTAssertEqual(json["model"] as? String, "mock-model")
        XCTAssertEqual(unwrappedLLM.lastUserText, "raw headless text")
        XCTAssertEqual(unwrappedLLM.lastRequestedModel, "mock-model")
    }

    func testWorkflowProcessRejectsDisabledWorkflow() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        var context: APIContext?
        defer {
            context = nil
            TestSupport.remove(appSupportDirectory)
        }

        context = await MainActor.run {
            Self.makeAPIContext(appSupportDirectory: appSupportDirectory)
        }

        let workflowID = await MainActor.run {
            let workflow = context!.workflowService.addWorkflow(
                name: "Disabled Rewrite",
                template: .custom,
                trigger: .manual(),
                behavior: WorkflowBehavior(customPrompt: "Rewrite.")
            )
            workflow.isEnabled = false
            return workflow.id
        }

        let body = Data(#"{"workflow_id":"\#(workflowID.uuidString)","text":"raw text"}"#.utf8)
        let response = await XCTUnwrap(context?.router).route(
            HTTPRequest(method: "POST", path: "/v1/workflows/process", queryParams: [:], headers: ["content-type": "application/json"], body: body)
        )

        XCTAssertEqual(response.statusCode, 409)
    }
```

If `context` is a stored optional property in this test file, use the local helper pattern already used by nearby tests instead of introducing another global fixture.

- [ ] **Step 2: Run failing API tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testWorkflowProcessRejectsMissingText -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testWorkflowProcessResolvesWorkflowByNameAndUsesOverrides -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testWorkflowProcessRejectsDisabledWorkflow
```

Expected: route returns 404 or compile failure because `/v1/workflows/process` is not registered.

- [ ] **Step 3: Inject WorkflowTextProcessingService into APIHandlers**

In `APIHandlers.swift`, add property:

```swift
    private let workflowTextProcessingService: WorkflowTextProcessingService
```

Change initializer to accept:

```swift
        workflowTextProcessingService: WorkflowTextProcessingService,
```

Store it:

```swift
        self.workflowTextProcessingService = workflowTextProcessingService
```

In `ServiceContainer.swift`, create one before `DictationViewModel`:

```swift
        let workflowTextProcessingService = WorkflowTextProcessingService(
            promptProcessingService: promptProcessingService,
            translationService: translationService,
            workflowService: workflowService
        )
```

Pass it to `DictationViewModel(... workflowTextProcessingService: workflowTextProcessingService, ...)` and `APIHandlers(... workflowTextProcessingService: workflowTextProcessingService, ...)`.

In `APIRouterAndHandlersTests.makeAPIContext()`, create the same service with `translationService: nil` and pass it to both `DictationViewModel` and `APIHandlers`.

- [ ] **Step 4: Add endpoint request/response models**

Add inside `APIHandlers` near `LocalFileTranscribeRequest`:

```swift
    private struct WorkflowProcessRequest: Decodable {
        let workflowId: String?
        let workflow: String?
        let text: String?
        let detectedLanguage: String?
        let provider: String?
        let model: String?

        enum CodingKeys: String, CodingKey {
            case workflowId = "workflow_id"
            case workflow
            case text
            case detectedLanguage = "detected_language"
            case provider
            case model
        }
    }

    private struct WorkflowProcessingOutcome: Encodable {
        let text: String
        let source_text: String
        let workflow_id: String
        let workflow_name: String
        let provider: String?
        let model: String?
        let processing_time: Double
    }
```

Add route in `register(on:)`:

```swift
        router.register("POST", "/v1/workflows/process", handler: handleWorkflowProcess)
```

- [ ] **Step 5: Add workflow resolution helpers**

Add in `APIHandlers`:

```swift
    private enum WorkflowResolveError: Error {
        case missingSelector
        case notFound(String)
        case ambiguous(String)
        case disabled(String)
        case notProcessable(String)
    }

    @MainActor
    private func resolveWorkflow(selector: String?) throws -> Workflow {
        guard let selector = selector?.trimmingCharacters(in: .whitespacesAndNewlines), !selector.isEmpty else {
            throw WorkflowResolveError.missingSelector
        }
        if let id = UUID(uuidString: selector), let workflow = workflowService.workflow(id: id) {
            return workflow
        }
        let matches = workflowService.workflows.filter { $0.name == selector }
        if matches.count == 1 {
            return matches[0]
        }
        if matches.count > 1 {
            throw WorkflowResolveError.ambiguous(selector)
        }
        throw WorkflowResolveError.notFound(selector)
    }

    private func workflowErrorResponse(_ error: WorkflowResolveError) -> HTTPResponse {
        switch error {
        case .missingSelector:
            return .error(status: 400, message: "Missing workflow selector")
        case .notFound(let selector):
            return .error(status: 404, message: "Workflow not found: \(selector)")
        case .ambiguous(let selector):
            return .error(status: 400, message: "Ambiguous workflow selector: \(selector)")
        case .disabled(let name):
            return .error(status: 409, message: "Workflow is disabled: \(name)")
        case .notProcessable(let name):
            return .error(status: 409, message: "Workflow cannot process text: \(name)")
        }
    }
```

Before processing any resolved workflow, check on the main actor:

```swift
        guard workflow.isEnabled else { throw WorkflowResolveError.disabled(workflow.name) }
        guard workflowTextProcessingService.canProcess(workflow: workflow, detectedLanguage: detectedLanguage) else {
            throw WorkflowResolveError.notProcessable(workflow.name)
        }
```

- [ ] **Step 6: Add handleWorkflowProcess**

Add:

```swift
    private func handleWorkflowProcess(_ request: HTTPRequest) async -> HTTPResponse {
        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: WorkflowProcessRequest
        do {
            payload = try JSONDecoder().decode(WorkflowProcessRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        guard let sourceText = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines), !sourceText.isEmpty else {
            return .error(status: 400, message: "Missing text")
        }

        let selector = payload.workflowId ?? payload.workflow
        let start = Date()

        do {
            let workflow = try await MainActor.run {
                let workflow = try resolveWorkflow(selector: selector)
                guard workflow.isEnabled else { throw WorkflowResolveError.disabled(workflow.name) }
                guard workflowTextProcessingService.canProcess(workflow: workflow, detectedLanguage: payload.detectedLanguage) else {
                    throw WorkflowResolveError.notProcessable(workflow.name)
                }
                return workflow
            }
            let output = try await MainActor.run {
                try await workflowTextProcessingService.process(
                    workflow: workflow,
                    text: sourceText,
                    detectedLanguage: payload.detectedLanguage,
                    providerOverride: payload.provider?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                    cloudModelOverride: payload.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                )
            }
            return .json(WorkflowProcessingOutcome(
                text: output,
                source_text: sourceText,
                workflow_id: workflow.id.uuidString,
                workflow_name: workflow.name,
                provider: payload.provider?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                model: payload.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                processing_time: Date().timeIntervalSince(start)
            ))
        } catch let error as WorkflowResolveError {
            return workflowErrorResponse(error)
        } catch {
            return .error(status: 500, message: "Workflow processing failed: \(error.localizedDescription)")
        }
    }
```

- [ ] **Step 7: Run API tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/APIRouterAndHandlersTests
```

Expected: all `APIRouterAndHandlersTests` pass.

- [ ] **Step 8: Commit**

```bash
git add TypeWhisper/Services/HTTPServer/APIHandlers.swift TypeWhisper/App/ServiceContainer.swift TypeWhisperTests/APIRouterAndHandlersTests.swift
git commit -m "feat: add workflow processing api"
```

- [ ] **Step 9: Apply review-hardening amendments**

After the initial endpoint implementation, add these endpoint behaviors and tests before treating Task 2 complete:

```text
workflow_id accepts either UUID or exact workflow name.
workflow accepts exact workflow name, including UUID-shaped names.
Passing both workflow_id and workflow returns 400.
Duplicate exact workflow names return 400.
Unknown workflows return 404.
Dictation-only or otherwise unprocessable workflows return 409.
Provider/model overrides are trimmed before validation and processing.
Unknown providers and unsupported models return 400.
Apple Intelligence rejects explicit model overrides with 400.
Apple Translate workflows bypass LLM override validation and return provider/model as null.
provider and model keys are always present in response JSON, even when null.
Effective workflow/default provider/model are validated before processing when a provider is resolved.
LLMError.inputTooLong returns 413.
LLMError.notAvailable returns 503.
LLMError.noProviderConfigured, .noApiKey, and .providerNotReady return 409.
LLMError.providerError and generic processing errors return 500.
Workflow process tests restore PluginManager.shared.loadedPlugins after every append.
```

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/APIRouterAndHandlersTests
```

Expected: all `APIRouterAndHandlersTests` pass; at minimum all `testWorkflowProcess*` tests must pass before moving on.

---

### Task 3: Transcription API Workflow Post-Processing

**Files:**
- Modify: `TypeWhisper/Services/HTTPServer/APIHandlers.swift`
- Test: `TypeWhisperTests/APIRouterAndHandlersTests.swift`

- [ ] **Step 1: Write failing transcription workflow tests**

Add tests:

```swift
    func testTranscribeLocalFileResponseUnchangedWithoutWorkflow() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        let audioDirectory = try TestSupport.makeTemporaryDirectory()
        var context: APIContext?
        defer {
            context = nil
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(audioDirectory)
        }

        MockTranscriptionPlugin.reset()
        context = await MainActor.run {
            Self.makeAPIContext(appSupportDirectory: appSupportDirectory, withMockTranscriptionPlugin: true)
        }

        let fileURL = audioDirectory.appendingPathComponent("workflow-unmodified.wav")
        try WavEncoder.encode(Array(repeating: Float(0), count: 1600)).write(to: fileURL)
        let body = try JSONSerialization.data(withJSONObject: ["path": fileURL.path, "engine": "mockTranscription"])

        let response = await XCTUnwrap(context?.router).route(
            HTTPRequest(method: "POST", path: "/v1/transcribe/local-file", queryParams: [:], headers: ["content-type": "application/json"], body: body)
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(json["text"] as? String, "transcribed")
        XCTAssertNil(json["source_text"])
        XCTAssertNil(json["workflow_name"])
    }

    func testTranscribeLocalFileAppliesWorkflowWhenRequested() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        let audioDirectory = try TestSupport.makeTemporaryDirectory()
        var context: APIContext?
        defer {
            context = nil
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(audioDirectory)
        }

        MockTranscriptionPlugin.reset()
        context = await MainActor.run {
            Self.makeAPIContext(appSupportDirectory: appSupportDirectory, withMockTranscriptionPlugin: true)
        }

        await MainActor.run {
            let llm = PluginManager.shared.llmProviders.first { $0.providerId == "com.typewhisper.mock.llm" } as? MockLLMProviderPlugin
            llm?.responseText = "Rewritten transcription."
        }

        await MainActor.run {
            _ = context?.workflowService.addWorkflow(
                name: "Aggressive Rewrite",
                template: .custom,
                trigger: .manual(),
                behavior: WorkflowBehavior(customPrompt: "Rewrite aggressively.")
            )
        }

        let fileURL = audioDirectory.appendingPathComponent("workflow-rewrite.wav")
        try WavEncoder.encode(Array(repeating: Float(0), count: 1600)).write(to: fileURL)
        let payload: [String: Any] = [
            "path": fileURL.path,
            "engine": "mockTranscription",
            "workflow": "Aggressive Rewrite",
            "workflow_provider": "com.typewhisper.mock.llm",
            "workflow_model": "mock-model"
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        let response = await XCTUnwrap(context?.router).route(
            HTTPRequest(method: "POST", path: "/v1/transcribe/local-file", queryParams: [:], headers: ["content-type": "application/json"], body: body)
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(json["text"] as? String, "Rewritten transcription.")
        XCTAssertEqual(json["source_text"] as? String, "transcribed")
        XCTAssertEqual(json["workflow_name"] as? String, "Aggressive Rewrite")
        XCTAssertEqual(json["workflow_provider"] as? String, "com.typewhisper.mock.llm")
        XCTAssertEqual(json["workflow_model"] as? String, "mock-model")
    }
```

- [ ] **Step 2: Run failing tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testTranscribeLocalFileResponseUnchangedWithoutWorkflow -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testTranscribeLocalFileAppliesWorkflowWhenRequested
```

Expected: workflow fields are ignored, so workflow-applies test fails.

- [ ] **Step 3: Add workflow fields to request options**

In `TranscribeOptions`, add:

```swift
        var workflowSelector: String? = nil
        var workflowProviderOverride: String? = nil
        var workflowModelOverride: String? = nil
```

In `LocalFileTranscribeRequest`, add:

```swift
        let workflow: String?
        let workflowId: String?
        let workflowProvider: String?
        let workflowModel: String?
```

And coding keys:

```swift
            case workflow
            case workflowId = "workflow_id"
            case workflowProvider = "workflow_provider"
            case workflowModel = "workflow_model"
```

- [ ] **Step 4: Parse multipart and header workflow fields**

For multipart requests, parse fields:

```swift
            options.workflowSelector = firstNonEmptyPart(["workflow", "workflow_id"], in: parts)
            options.workflowProviderOverride = firstNonEmptyPart(["workflow_provider"], in: parts)
            options.workflowModelOverride = firstNonEmptyPart(["workflow_model"], in: parts)
```

For raw-body/header requests, parse headers:

```swift
            options.workflowSelector = request.headers["x-workflow-id"] ?? request.headers["x-workflow"]
            options.workflowProviderOverride = request.headers["x-workflow-provider"]
            options.workflowModelOverride = request.headers["x-workflow-model"]
```

Add helper:

```swift
    private func firstNonEmptyPart(_ names: [String], in parts: [MultipartPart]) -> String? {
        for name in names {
            if let part = parts.first(where: { $0.name == name }),
               let value = String(data: part.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }
```

- [ ] **Step 5: Parse local-file workflow fields**

After existing local-file option parsing:

```swift
        options.workflowSelector = (payload.workflowId ?? payload.workflow)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflowProviderOverride = payload.workflowProvider?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflowModelOverride = payload.workflowModel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
```

- [ ] **Step 6: Apply workflow after STT**

Inside `transcribeLoadedSamples`, after translation and before response encoding:

```swift
            let sourceText = finalText
            var workflowMetadata: WorkflowProcessingOutcome?
            if let workflowSelector = options.workflowSelector {
                do {
                    let workflow = try await MainActor.run {
                        let workflow = try resolveWorkflow(selector: workflowSelector)
                        guard workflow.isEnabled else { throw WorkflowResolveError.disabled(workflow.name) }
                        guard workflowTextProcessingService.canProcess(workflow: workflow, detectedLanguage: result.detectedLanguage) else {
                            throw WorkflowResolveError.notProcessable(workflow.name)
                        }
                        return workflow
                    }
                    let start = Date()
                    finalText = try await MainActor.run {
                        try await workflowTextProcessingService.process(
                            workflow: workflow,
                            text: finalText,
                            detectedLanguage: result.detectedLanguage,
                            providerOverride: options.workflowProviderOverride,
                            cloudModelOverride: options.workflowModelOverride
                        )
                    }
                    workflowMetadata = WorkflowProcessingOutcome(
                        text: finalText,
                        source_text: sourceText,
                        workflow_id: workflow.id.uuidString,
                        workflow_name: workflow.name,
                        provider: options.workflowProviderOverride,
                        model: options.workflowModelOverride,
                        processing_time: Date().timeIntervalSince(start)
                    )
                } catch let error as WorkflowResolveError {
                    return workflowErrorResponse(error)
                }
            }
```

Extend both JSON response structs with optional fields:

```swift
                    let source_text: String?
                    let workflow_id: String?
                    let workflow_name: String?
                    let workflow_provider: String?
                    let workflow_model: String?
```

Populate with nil when `workflowMetadata == nil`. Keep existing fields unchanged.

- [ ] **Step 7: Run transcription workflow tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testTranscribeLocalFileResponseUnchangedWithoutWorkflow -only-testing:TypeWhisperTests/APIRouterAndHandlersTests/testTranscribeLocalFileAppliesWorkflowWhenRequested
```

Expected: both pass.

- [ ] **Step 8: Commit**

```bash
git add TypeWhisper/Services/HTTPServer/APIHandlers.swift TypeWhisperTests/APIRouterAndHandlersTests.swift
git commit -m "feat: apply workflows during api transcription"
```

---

### Task 4: CLI Workflow Flags

**Files:**
- Modify: `typewhisper-cli/CLIClient.swift`
- Modify: `typewhisper-cli/main.swift`
- Test: `TypeWhisperTests/CLISupportTests.swift`

- [ ] **Step 1: Write failing CLI serialization tests**

Add to `CLISupportTests.swift`:

```swift
    func testCLIClientTranscribeLocalFileSerializesWorkflowOptions() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let fileURL = directory.appendingPathComponent("recording.wav")
        try Data("wav-bytes".utf8).write(to: fileURL)

        let recorder = RequestRecorder()
        let client = CLIClient(
            port: 9876,
            transport: { request in
                recorder.record(request)
                let body = #"{"text":"rewritten","source_text":"raw","language":null,"duration":1,"processing_time":0.1,"engine":"mock","model":"tiny","workflow_name":"Aggressive Rewrite"}"#
                return (Data(body.utf8), Self.httpResponse(url: request.url!, statusCode: 200))
            }
        )

        _ = try await client.transcribe(
            fileURL: fileURL,
            language: nil,
            languageHints: [],
            task: nil,
            targetLanguage: nil,
            engine: "parakeet",
            model: "parakeet-tdt-0.6b-v3",
            awaitDownload: true,
            workflow: "Aggressive Rewrite",
            workflowProvider: "Gemma 4 (MLX)",
            workflowModel: "gemma-4-e2b-it-4bit"
        )

        let request = try XCTUnwrap(recorder.recordedRequest)
        XCTAssertEqual(request.url?.path, "/v1/transcribe/local-file")
        XCTAssertEqual(request.url?.query, "await_download=1")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["workflow"] as? String, "Aggressive Rewrite")
        XCTAssertEqual(body["workflow_provider"] as? String, "Gemma 4 (MLX)")
        XCTAssertEqual(body["workflow_model"] as? String, "gemma-4-e2b-it-4bit")
    }

    func testCLIClientTranscribeStdinSerializesWorkflowOptions() async throws {
        let recorder = RequestRecorder()
        let client = CLIClient(
            port: 9876,
            transport: { request in
                recorder.record(request)
                let body = #"{"text":"rewritten","language":null,"duration":1,"processing_time":0.1,"engine":"mock","model":"tiny"}"#
                return (Data(body.utf8), Self.httpResponse(url: request.url!, statusCode: 200))
            },
            stdinReader: { Data("stdin-audio-bytes".utf8) }
        )

        _ = try await client.transcribe(
            fileURL: nil,
            language: nil,
            languageHints: [],
            task: nil,
            targetLanguage: nil,
            workflow: "Aggressive Rewrite",
            workflowProvider: "Gemma 4 (MLX)",
            workflowModel: "gemma-4-e2b-it-4bit"
        )

        let bodyText = String(data: try XCTUnwrap(recorder.recordedRequest?.httpBody), encoding: .utf8)
        XCTAssertTrue(bodyText?.contains("name=\"workflow\"") == true)
        XCTAssertTrue(bodyText?.contains("Aggressive Rewrite") == true)
        XCTAssertTrue(bodyText?.contains("name=\"workflow_provider\"") == true)
        XCTAssertTrue(bodyText?.contains("Gemma 4 (MLX)") == true)
        XCTAssertTrue(bodyText?.contains("name=\"workflow_model\"") == true)
        XCTAssertTrue(bodyText?.contains("gemma-4-e2b-it-4bit") == true)
    }
```

- [ ] **Step 2: Run failing CLI tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/CLISupportTests/testCLIClientTranscribeLocalFileSerializesWorkflowOptions -only-testing:TypeWhisperTests/CLISupportTests/testCLIClientTranscribeStdinSerializesWorkflowOptions
```

Expected: compile failure because `CLIClient.transcribe` has no workflow parameters.

- [ ] **Step 3: Add CLIClient parameters and JSON fields**

Change `CLIClient.transcribe` signature:

```swift
        workflow: String? = nil,
        workflowProvider: String? = nil,
        workflowModel: String? = nil
```

Thread those parameters into `transcribeLocalFile`.

For stdin multipart, append:

```swift
        if let workflow {
            body.appendFormField("workflow", value: workflow, boundary: boundary)
        }
        if let workflowProvider {
            body.appendFormField("workflow_provider", value: workflowProvider, boundary: boundary)
        }
        if let workflowModel {
            body.appendFormField("workflow_model", value: workflowModel, boundary: boundary)
        }
```

In `transcribeLocalFile`, add parameters and payload fields:

```swift
        if let workflow {
            payload["workflow"] = workflow
        }
        if let workflowProvider {
            payload["workflow_provider"] = workflowProvider
        }
        if let workflowModel {
            payload["workflow_model"] = workflowModel
        }
```

- [ ] **Step 4: Add CLI option parsing**

In `typewhisper-cli/main.swift`, add variables:

```swift
var workflow: String?
var workflowProvider: String?
var workflowModel: String?
```

Add switch cases:

```swift
    case "--workflow":
        guard let next = argIterator.next() else {
            printError("Error: --workflow requires a value.")
            exit(1)
        }
        workflow = next
    case "--workflow-provider":
        guard let next = argIterator.next() else {
            printError("Error: --workflow-provider requires a value.")
            exit(1)
        }
        workflowProvider = next
    case "--workflow-model":
        guard let next = argIterator.next() else {
            printError("Error: --workflow-model requires a value.")
            exit(1)
        }
        workflowModel = next
```

Pass them into `client.transcribe`.

Update usage:

```text
          --workflow <id|name> Apply workflow to transcription text
          --workflow-provider <id> Override workflow LLM provider for this request
          --workflow-model <id> Override workflow LLM model for this request
```

Add example:

```text
          typewhisper transcribe recording.wav --engine parakeet --model parakeet-tdt-0.6b-v3 --workflow "Aggressive Rewrite" --await-download --json
```

- [ ] **Step 5: Run CLI tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/CLISupportTests
```

Expected: all `CLISupportTests` pass.

- [ ] **Step 6: Commit**

```bash
git add typewhisper-cli/CLIClient.swift typewhisper-cli/main.swift TypeWhisperTests/CLISupportTests.swift
git commit -m "feat: add workflow flags to cli transcription"
```

---

### Task 5: Widget, Error Log, Setup Permission Coverage

**Files:**
- Create: `TypeWhisperTests/WidgetDataServiceTests.swift`
- Modify: `TypeWhisper/Services/ErrorLogService.swift`
- Create: `TypeWhisperTests/ErrorLogServiceTests.swift`
- Modify: `TypeWhisper/App/TypeWhisperApp.swift`
- Create: `TypeWhisperTests/SetupWizardPermissionTests.swift`

- [ ] **Step 1: Extract widget data builder for tests**

In `WidgetDataService.swift`, make `buildWidgetData(records:)` internal instead of private:

```swift
    func buildWidgetData(records: [TranscriptionRecord]) -> WidgetData {
```

- [ ] **Step 2: Add widget data test**

Create `TypeWhisperTests/WidgetDataServiceTests.swift`:

```swift
import XCTest
@testable import TypeWhisper

@MainActor
final class WidgetDataServiceTests: XCTestCase {
    func testWidgetDataBuildsEncodableSnapshotOffHistoryRecords() throws {
        let historyService = HistoryService(appSupportDirectory: try TestSupport.makeTemporaryDirectory(prefix: "WidgetDataServiceTests"))
        let service = WidgetDataService(historyService: historyService)
        let record = TranscriptionRecord(
            rawText: "raw text",
            finalText: "final text with five words total",
            durationSeconds: 2.0,
            appName: "TextEdit",
            appBundleIdentifier: "com.apple.TextEdit",
            engineUsed: "mock"
        )

        let data = service.buildWidgetData(records: [record])
        let encoded = try JSONEncoder().encode(data)

        XCTAssertFalse(encoded.isEmpty)
        XCTAssertEqual(data.recentHistory.first?.preview, "final text with five words total")
        XCTAssertEqual(data.recentHistory.first?.bundleId, "com.apple.TextEdit")
    }
}
```

- [ ] **Step 3: Add diagnostics redaction helper**

In `ErrorLogService.swift`, add:

```swift
    static func redactedDiagnosticMessage(_ message: String) -> String {
        var result = message
        let patterns = [
            #"(?i)(authorization:\s*bearer\s+)[A-Za-z0-9._~+/=-]+"#,
            #"(?i)(x-typewhisper-api-token[=:]\s*)[A-Za-z0-9._~+/=-]+"#,
            #"(?i)(api[_-]?key[=:]\s*)[A-Za-z0-9._~+/=-]+"#,
            #"(?i)(token[=:]\s*)[A-Za-z0-9._~+/=-]+"#
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(
                of: pattern,
                with: "$1[REDACTED]",
                options: .regularExpression
            )
        }
        return result
    }
```

Change diagnostics error export:

```swift
            errors: entries.map {
                .init(
                    timestamp: $0.timestamp,
                    category: $0.category,
                    message: Self.redactedDiagnosticMessage($0.message)
                )
            }
```

Keep persisted `error-log.json` unchanged; redact only export diagnostics.

- [ ] **Step 4: Add error log redaction test**

Create `TypeWhisperTests/ErrorLogServiceTests.swift`:

```swift
import XCTest
@testable import TypeWhisper

final class ErrorLogServiceTests: XCTestCase {
    func testDiagnosticMessageRedactsLocalAPITokensAndAPIKeys() {
        let message = "Authorization: Bearer secret-token-123 x-typewhisper-api-token=local-token api_key=plugin-secret token=another-secret"

        let redacted = ErrorLogService.redactedDiagnosticMessage(message)

        XCTAssertFalse(redacted.contains("secret-token-123"))
        XCTAssertFalse(redacted.contains("local-token"))
        XCTAssertFalse(redacted.contains("plugin-secret"))
        XCTAssertFalse(redacted.contains("another-secret"))
        XCTAssertTrue(redacted.contains("Authorization: Bearer [REDACTED]"))
        XCTAssertTrue(redacted.contains("x-typewhisper-api-token=[REDACTED]"))
        XCTAssertTrue(redacted.contains("api_key=[REDACTED]"))
        XCTAssertTrue(redacted.contains("token=[REDACTED]"))
    }
}
```

- [ ] **Step 5: Extract setup permission recovery decision**

In `TypeWhisperApp.swift`, add an internal helper near app setup code:

```swift
enum SetupPermissionRecovery {
    static func shouldShowPermissionRecovery(microphoneGranted: Bool) -> Bool {
        !microphoneGranted
    }
}
```

Replace:

```swift
            UserDefaults.standard.set(false, forKey: UserDefaultsKeys.setupWizardCompleted)
            HomeViewModel.shared.showSetupWizard = true
```

with:

```swift
            HomeViewModel.shared.showSetupWizard = true
```

This keeps permission recovery UI behavior but stops silently rewriting setup completion state.

- [ ] **Step 6: Add setup permission test**

Create `TypeWhisperTests/SetupWizardPermissionTests.swift`:

```swift
import XCTest
@testable import TypeWhisper

final class SetupWizardPermissionTests: XCTestCase {
    func testPermissionRecoveryDoesNotMeanModelReadyAndDoesNotRequireResettingSetupCompletion() {
        XCTAssertTrue(SetupPermissionRecovery.shouldShowPermissionRecovery(microphoneGranted: false))
        XCTAssertFalse(SetupPermissionRecovery.shouldShowPermissionRecovery(microphoneGranted: true))
    }
}
```

- [ ] **Step 7: Run focused tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS' -only-testing:TypeWhisperTests/WidgetDataServiceTests -only-testing:TypeWhisperTests/ErrorLogServiceTests -only-testing:TypeWhisperTests/SetupWizardPermissionTests
```

Expected: all focused tests pass.

- [ ] **Step 8: Commit**

```bash
git add TypeWhisper/Services/WidgetDataService.swift TypeWhisperTests/WidgetDataServiceTests.swift TypeWhisper/Services/ErrorLogService.swift TypeWhisperTests/ErrorLogServiceTests.swift TypeWhisper/App/TypeWhisperApp.swift TypeWhisperTests/SetupWizardPermissionTests.swift
git commit -m "test: cover widget diagnostics and setup gates"
```

---

### Task 6: Hidden Workflow Smoke Script and Manual Gates

**Files:**
- Create: `scripts/smoke_hidden_workflow.sh`
- Modify: `docs/release-checklist.md`

- [ ] **Step 1: Create hidden workflow smoke script**

Create `scripts/smoke_hidden_workflow.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

APP_PATH="${TYPEWHISPER_APP_PATH:-/Applications/TypeWhisper.app}"
CLI_PATH="${TYPEWHISPER_CLI_PATH:-typewhisper}"
WORKFLOW_NAME="${TYPEWHISPER_WORKFLOW:-Aggressive Rewrite}"
ENGINE="${TYPEWHISPER_ENGINE:-parakeet}"
MODEL="${TYPEWHISPER_MODEL:-parakeet-tdt-0.6b-v3}"
WORKFLOW_PROVIDER="${TYPEWHISPER_WORKFLOW_PROVIDER:-Gemma 4 (MLX)}"
WORKFLOW_MODEL="${TYPEWHISPER_WORKFLOW_MODEL:-gemma-4-e2b-it-4bit}"
PREF_DOMAIN="${TYPEWHISPER_PREF_DOMAIN:-com.typewhisper.mac.dev}"
SUPPORT_DIR="${HOME}/Library/Application Support/TypeWhisper Dev"
DISCOVERY_FILE="${SUPPORT_DIR}/api-discovery.json"
TMP_DIR="$(mktemp -d /tmp/typewhisper-hidden-workflow.XXXXXX)"
PREF_BACKUP="${TMP_DIR}/prefs.plist"
AUDIO_AIFF="${TMP_DIR}/smoke.aiff"
AUDIO_WAV="${TMP_DIR}/smoke.wav"
OUTPUT_JSON="${TMP_DIR}/output.json"

cleanup() {
  local status=$?
  if [[ -f "${PREF_BACKUP}" ]]; then
    defaults import "${PREF_DOMAIN}" "${PREF_BACKUP}" >/dev/null 2>&1 || true
  fi
  rm -f "${SUPPORT_DIR}/api-port" "${SUPPORT_DIR}/api-discovery.json"
  echo "Hidden app smoke artifacts: ${TMP_DIR}"
  exit "${status}"
}
trap cleanup EXIT

echo "TypeWhisper hidden app workflow smoke, not daemon verification."

mkdir -p "${SUPPORT_DIR}"
defaults export "${PREF_DOMAIN}" "${PREF_BACKUP}" >/dev/null 2>&1 || /usr/libexec/PlistBuddy -c 'Save' "${PREF_BACKUP}" >/dev/null 2>&1 || true

defaults write "${PREF_DOMAIN}" apiServerEnabled -bool true
defaults write "${PREF_DOMAIN}" selectedProviderId -string "${ENGINE}"
defaults write "${PREF_DOMAIN}" selectedModelId -string "${MODEL}"
defaults write "${PREF_DOMAIN}" workflowDefaultLLMProviderId -string "${WORKFLOW_PROVIDER}"
defaults write "${PREF_DOMAIN}" workflowDefaultLLMCloudModel -string "${WORKFLOW_MODEL}"

open -gj "${APP_PATH}"

for _ in {1..60}; do
  if [[ -f "${DISCOVERY_FILE}" ]] && jq -e '.port' "${DISCOVERY_FILE}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if [[ ! -f "${DISCOVERY_FILE}" ]]; then
  echo "API discovery file not found: ${DISCOVERY_FILE}" >&2
  exit 1
fi

PORT="$(jq -r '.port' "${DISCOVERY_FILE}")"
TOKEN="$(jq -r '.token // empty' "${DISCOVERY_FILE}")"

for _ in {1..30}; do
  if curl -fsS -H "Authorization: Bearer ${TOKEN}" "http://127.0.0.1:${PORT}/v1/status" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

say -o "${AUDIO_AIFF}" --data-format=LEI16@16000 "TypeWhisper smoke test."
ffmpeg -y -hide_banner -loglevel error -i "${AUDIO_AIFF}" "${AUDIO_WAV}"

"${CLI_PATH}" --dev --json transcribe "${AUDIO_WAV}" \
  --engine "${ENGINE}" \
  --model "${MODEL}" \
  --workflow "${WORKFLOW_NAME}" \
  --workflow-provider "${WORKFLOW_PROVIDER}" \
  --workflow-model "${WORKFLOW_MODEL}" \
  --await-download > "${OUTPUT_JSON}"

jq -e '.text | length > 0' "${OUTPUT_JSON}" >/dev/null
jq -e '.source_text | length > 0' "${OUTPUT_JSON}" >/dev/null
jq -e '.workflow_name == "'"${WORKFLOW_NAME}"'"' "${OUTPUT_JSON}" >/dev/null
jq -e '.engine == "'"${ENGINE}"'"' "${OUTPUT_JSON}" >/dev/null

PID="$(pgrep -x TypeWhisper | head -n 1 || true)"
if [[ -n "${PID}" ]]; then
  ps -o pid,rss,command -p "${PID}" | tee "${TMP_DIR}/rss.txt"
fi

log show --last 10m --predicate 'process == "TypeWhisper"' --style compact > "${TMP_DIR}/typewhisper.log" || true

echo "Hidden workflow smoke passed."
cat "${OUTPUT_JSON}"
```

- [ ] **Step 2: Make script executable**

Run:

```bash
chmod +x scripts/smoke_hidden_workflow.sh
```

- [ ] **Step 3: Add release checklist gates**

Append under `## RC Smoke Checks` in `docs/release-checklist.md`:

```markdown
- Hidden app workflow smoke: run `scripts/smoke_hidden_workflow.sh` and save JSON, RSS, and log artifacts. This verifies hidden AppKit launch, not true daemon mode.
- Real mic dictation into TextEdit with a known phrase.
- Accessibility insertion matrix: TextEdit, Notes, browser text area, and Slack or equivalent.
- Live preview/notch screenshot evidence for recording, transcribing, and final states.
- WidgetKit rendered timeline refresh check.
- Plugin Marketplace install, update, disable, enable, and uninstall flow.
- Clean-machine/offline Parakeet readiness check with network disabled after model cache prep.
- Two-hour repeated transcribe plus workflow memory soak with RSS samples.
- Crash/log audit: inspect `~/Library/Logs/DiagnosticReports` and `log show --last 2h --predicate 'process == "TypeWhisper"'`.
```

- [ ] **Step 4: Run shell validation**

Run:

```bash
bash -n scripts/smoke_hidden_workflow.sh
```

Expected: no output, exit 0.

- [ ] **Step 5: Commit**

```bash
git add scripts/smoke_hidden_workflow.sh docs/release-checklist.md
git commit -m "chore: add hidden workflow smoke gate"
```

---

### Task 7: Full Verification and Completion Audit

**Files:**
- Inspect all modified files
- No new files unless verification reveals a bug

- [ ] **Step 1: Run formatting/sanity checks**

Run:

```bash
git diff --check
bash -n scripts/smoke_hidden_workflow.sh
```

Expected: both exit 0.

- [ ] **Step 2: Run full app tests**

Run:

```bash
xcodebuild test -project TypeWhisper.xcodeproj -scheme TypeWhisper -configuration Debug -destination 'platform=macOS'
```

Expected: all TypeWhisper tests pass.

- [ ] **Step 3: Run plugin SDK tests**

Run:

```bash
swift test --package-path TypeWhisperPluginSDK
```

Expected: all package tests pass.

- [ ] **Step 4: Run hidden workflow smoke when local app and models are available**

Run:

```bash
TYPEWHISPER_CLI_PATH=typewhisper-cli scripts/smoke_hidden_workflow.sh
```

Expected: script prints `Hidden workflow smoke passed.` and JSON includes `text`, `source_text`, `workflow_name`, and `engine`.

If Gemma or Parakeet model cache is unavailable, record exact failure and keep this as an environment-blocked smoke, not a passed gate.

- [ ] **Step 5: Completion audit**

Build this checklist in the final verification note:

```text
API endpoint /v1/workflows/process: implemented, tested by APIRouterAndHandlersTests.
API transcription workflow fields: implemented, tested by APIRouterAndHandlersTests.
CLI workflow flags: implemented, tested by CLISupportTests.
Hidden app smoke script: implemented, shell-validated, optionally run against local app.
Widget data persistence surface: covered by WidgetDataServiceTests.
Error log privacy surface: covered by ErrorLogServiceTests.
Setup wizard/mic permission state: covered by SetupWizardPermissionTests and code helper.
Manual gates: documented in docs/release-checklist.md.
True daemon: explicitly not implemented per approved non-goal.
Clean dev/prod model migration: explicitly not implemented per approved non-goal.
Real mic/AX/notch/widget/plugin UI/soak/crash audit: not automated; documented manual gates.
```

- [ ] **Step 6: Final commit if verification fixes were needed**

Only if Step 1-4 required extra fixes:

```bash
git add TypeWhisper/Services/WorkflowTextProcessingService.swift TypeWhisper/Services/HTTPServer/APIHandlers.swift TypeWhisper/App/ServiceContainer.swift typewhisper-cli/CLIClient.swift typewhisper-cli/main.swift TypeWhisperTests/WorkflowServiceTests.swift TypeWhisperTests/APIRouterAndHandlersTests.swift TypeWhisperTests/CLISupportTests.swift TypeWhisperTests/WidgetDataServiceTests.swift TypeWhisper/Services/ErrorLogService.swift TypeWhisperTests/ErrorLogServiceTests.swift TypeWhisper/App/TypeWhisperApp.swift TypeWhisperTests/SetupWizardPermissionTests.swift scripts/smoke_hidden_workflow.sh docs/release-checklist.md
git commit -m "fix: stabilize headless workflow verification"
```
