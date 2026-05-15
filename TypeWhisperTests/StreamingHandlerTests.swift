import XCTest
import os
import TypeWhisperPluginSDK
@testable import TypeWhisper

@MainActor
final class StreamingHandlerTests: XCTestCase {
    private func waitForAutoUnloadCount(
        _ expectedCount: Int,
        timeoutMilliseconds: Int = 1_000,
        pollIntervalMilliseconds: Int = 50,
        file: StaticString = #filePath,
        line: UInt = #line,
        count: @MainActor () -> Int
    ) async throws {
        let attempts = max(1, timeoutMilliseconds / pollIntervalMilliseconds)
        for _ in 0..<attempts where count() != expectedCount {
            try await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
        }
        XCTAssertEqual(count(), expectedCount, file: file, line: line)
    }

    private final class MockBatchPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.batch" }
        static var pluginName: String { "Mock Batch" }

        var providerId: String { "mock-batch" }
        var providerDisplayName: String { "Mock Batch" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        private(set) var transcribeCallCount = 0
        private(set) var lastPrompt: String?

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            transcribeCallCount += 1
            lastPrompt = prompt
            return PluginTranscriptionResult(text: "final", detectedLanguage: language)
        }
    }

    private final class MockStreamingFallbackPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.streaming-fallback" }
        static var pluginName: String { "Mock Streaming Fallback" }

        var providerIdentifier = "mock-streaming-fallback"
        var displayName = "Mock Streaming Fallback"
        var providerId: String { providerIdentifier }
        var providerDisplayName: String { displayName }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["en"] }
        private let requestLock = NSLock()
        private(set) var transcribeCallCount = 0
        private(set) var recordedSampleCounts: [Int] = []
        private(set) var lastPrompt: String?
        var transcribeDelayNanoseconds: UInt64 = 0
        var transcribeGate: SlowPreviewFallbackGate?
        private let recorder = SlowPreviewFallbackRecorder()
        nonisolated(unsafe) private var _autoUnloadCount = 0

        var autoUnloadCount: Int {
            requestLock.withLock { _autoUnloadCount }
        }

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            transcribeCallCount += 1
            recordedSampleCounts.append(audio.samples.count)
            lastPrompt = prompt
            if transcribeDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: transcribeDelayNanoseconds)
            }
            return PluginTranscriptionResult(text: "fallback-\(audio.samples.count)", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            await recorder.begin(prompt: prompt)
            transcribeCallCount += 1
            recordedSampleCounts.append(audio.samples.count)
            lastPrompt = prompt
            if let transcribeGate {
                await transcribeGate.wait()
            } else if transcribeDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: transcribeDelayNanoseconds)
            }
            if Task.isCancelled {
                await recorder.recordCancellationObserved()
            }
            _ = onProgress("preview-\(audio.samples.count)")
            await recorder.end()
            return PluginTranscriptionResult(text: "fallback-\(audio.samples.count)", detectedLanguage: language)
        }

        func snapshot() async -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            await recorder.snapshot()
        }

        func cancellationObservedDuringTranscribe() async -> Bool {
            await recorder.cancellationObserved()
        }

        func waitForActiveTranscriptionsToFinish() async {
            await recorder.waitForActiveTranscriptionsToFinish()
        }

        @objc func triggerAutoUnload() {
            requestLock.withLock {
                _autoUnloadCount += 1
            }
        }
    }

    private actor SlowPreviewFallbackGate {
        private var isReleased = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isReleased else { return }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func releaseAll() {
            isReleased = true
            let continuations = continuations
            self.continuations = []
            for continuation in continuations {
                continuation.resume()
            }
        }
    }

    private actor SlowPreviewFallbackRecorder {
        private var activeTranscriptions = 0
        private var maxConcurrentTranscriptions = 0
        private var prompts: [String?] = []
        private var observedCancellation = false
        private var completionContinuations: [CheckedContinuation<Void, Never>] = []

        func begin(prompt: String?) {
            activeTranscriptions += 1
            maxConcurrentTranscriptions = max(maxConcurrentTranscriptions, activeTranscriptions)
            prompts.append(prompt)
        }

        func end() {
            activeTranscriptions -= 1
            let continuations = completionContinuations
            completionContinuations = []
            for continuation in continuations {
                continuation.resume()
            }
        }

        func snapshot() -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            (prompts.count, maxConcurrentTranscriptions, prompts)
        }

        func recordCancellationObserved() {
            observedCancellation = true
        }

        func cancellationObserved() -> Bool {
            observedCancellation
        }

        func waitForActiveTranscriptionsToFinish() async {
            guard activeTranscriptions > 0 else { return }
            await withCheckedContinuation { continuation in
                completionContinuations.append(continuation)
            }
        }
    }

    private final class MockPreviewFallbackOptOutPlugin: NSObject, TranscriptionEnginePlugin, TranscriptPreviewFallbackPolicyProviding, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.preview-opt-out" }
        static var pluginName: String { "Mock Preview Opt Out" }

        var providerIdentifier = "mock-preview-opt-out"
        var displayName = "Mock Preview Opt Out"
        var providerId: String { providerIdentifier }
        var providerDisplayName: String { displayName }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var allowsTranscriptPreviewFallback: Bool { false }

        private let requestLock = NSLock()
        private let recorder = SlowPreviewFallbackRecorder()
        nonisolated(unsafe) private var _autoUnloadCount = 0

        var autoUnloadCount: Int {
            requestLock.withLock { _autoUnloadCount }
        }

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            await recorder.begin(prompt: prompt)
            try await Task.sleep(for: .milliseconds(500))
            await recorder.end()
            return PluginTranscriptionResult(text: "final-\(prompt ?? "none")", detectedLanguage: language)
        }

        func snapshot() async -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            await recorder.snapshot()
        }

        func waitForActiveTranscriptionsToFinish() async {
            await recorder.waitForActiveTranscriptionsToFinish()
        }

        @objc func triggerAutoUnload() {
            requestLock.withLock {
                _autoUnloadCount += 1
            }
        }
    }

    private final class MockHintPlugin: NSObject, LanguageHintTranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.hints" }
        static var pluginName: String { "Mock Hints" }

        var providerId: String { "mock-hints" }
        var providerDisplayName: String { "Mock Hints" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var supportedLanguages: [String] { ["de", "en", "nl"] }
        private(set) var lastSelection = PluginLanguageSelection()

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy language API should not be used when hints are available")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            languageSelection: PluginLanguageSelection,
            translate: Bool,
            prompt: String?
        ) async throws -> PluginTranscriptionResult {
            lastSelection = languageSelection
            return PluginTranscriptionResult(text: "hinted", detectedLanguage: languageSelection.languageHints.first)
        }
    }

    private final class MockLivePlugin: NSObject, LiveTranscriptionCapablePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.live" }
        static var pluginName: String { "Mock Live" }

        var providerIdentifier = "mock-live"
        var displayName = "Mock Live"
        var providerId: String { providerIdentifier }
        var providerDisplayName: String { displayName }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["en"] }
        let session = MockLiveSession()
        private let requestLock = NSLock()
        private(set) var lastPrompt: String?
        var createLiveSessionDelayNanoseconds: UInt64 = 0
        nonisolated(unsafe) private var _autoUnloadCount = 0
        nonisolated(unsafe) private var _createLiveSessionStarted = false

        var autoUnloadCount: Int {
            requestLock.withLock { _autoUnloadCount }
        }

        var createLiveSessionStarted: Bool {
            requestLock.withLock { _createLiveSessionStarted }
        }

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Batch transcribe should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy streaming should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func createLiveTranscriptionSession(
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            requestLock.withLock {
                _createLiveSessionStarted = true
            }
            if createLiveSessionDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: createLiveSessionDelayNanoseconds)
            }
            lastPrompt = prompt
            await session.setOnProgress(onProgress)
            return session
        }

        @objc func triggerAutoUnload() {
            requestLock.withLock {
                _autoUnloadCount += 1
            }
        }
    }

    private final class MockHintLivePlugin: NSObject, LiveLanguageHintTranscriptionCapablePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.live-hints" }
        static var pluginName: String { "Mock Live Hints" }

        var providerId: String { "mock-live-hints" }
        var providerDisplayName: String { "Mock Live Hints" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["de", "en"] }
        let session = MockLiveSession()
        private(set) var lastSelection = PluginLanguageSelection()
        private(set) var lastPrompt: String?

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Batch transcribe should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy streaming should not be used for the hint-aware live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func createLiveTranscriptionSession(
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            XCTFail("Legacy live-session API should not be used when hint-aware API exists")
            return session
        }

        func createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            lastSelection = languageSelection
            lastPrompt = prompt
            await session.setOnProgress(onProgress)
            return session
        }
    }

    private actor MockLiveSession: LiveTranscriptionSession {
        private var appendedChunkSizes: [Int] = []
        private var appendError: Error?
        private var appendDelayNanoseconds: UInt64 = 0
        private var finishDelayNanoseconds: UInt64 = 0
        private var activeAppends = 0
        private var maxConcurrentAppends = 0
        private var cancelCount = 0
        private var onProgress: (@Sendable (String) -> Bool)?

        func setOnProgress(_ onProgress: @escaping @Sendable (String) -> Bool) {
            self.onProgress = onProgress
        }

        func setAppendError(_ error: Error?) {
            appendError = error
        }

        func setAppendDelayNanoseconds(_ delay: UInt64) {
            appendDelayNanoseconds = delay
        }

        func setFinishDelayNanoseconds(_ delay: UInt64) {
            finishDelayNanoseconds = delay
        }

        func emitProgress(_ text: String) {
            _ = onProgress?(text)
        }

        func appendAudio(samples: [Float]) async throws {
            activeAppends += 1
            maxConcurrentAppends = max(maxConcurrentAppends, activeAppends)
            defer { activeAppends -= 1 }

            if appendDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: appendDelayNanoseconds)
            }
            if let appendError {
                throw appendError
            }
            appendedChunkSizes.append(samples.count)
            _ = onProgress?("chunk-\(samples.count)")
        }

        func finish() async throws -> PluginTranscriptionResult {
            if finishDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: finishDelayNanoseconds)
            }
            return PluginTranscriptionResult(text: "finished", detectedLanguage: "en")
        }

        func cancel() async {
            cancelCount += 1
        }

        func recordedChunks() -> [Int] {
            appendedChunkSizes
        }

        func recordedMaxConcurrentAppends() -> Int {
            maxConcurrentAppends
        }

        func recordedCancelCount() -> Int {
            cancelCount
        }

        func isAppending() -> Bool {
            activeAppends > 0
        }
    }

    override func tearDown() {
        PluginManager.shared = nil
        super.tearDown()
    }

    func testModelManagerAutoUnloadPruningToleratesMissingPluginManager() {
        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }

        PluginManager.shared = nil
        let modelManager = ModelManagerService()

        modelManager.autoUnloadSeconds = -1

        XCTAssertEqual(modelManager.beginAutoUnloadActivitiesForLoadedTranscriptionEngines().count, 0)
    }

    func testMeteredBatchPluginStillUsesIntermediatePreviewCalls() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin",
                    requiresAPIKey: true
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Batch Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 1)
        XCTAssertEqual(plugin.lastPrompt, "Batch Terms")
    }

    func testDisabledLiveTranscriptionPreventsAnyIntermediateWork() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.local",
                    name: "Mock Local",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(plugin.transcribeCallCount, 0)
    }

    func testDisabledLiveTranscriptionKeepsProviderLoadedUntilStop() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        modelManager.scheduleAutoUnloadIfNeeded(for: plugin)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(plugin.autoUnloadCount, 0)

        handler.stop()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testDisabledLiveTranscriptionRefreshesProviderLeaseWhenProviderChanges() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let firstPlugin = MockStreamingFallbackPlugin()
        firstPlugin.providerIdentifier = "first-provider"
        firstPlugin.displayName = "First Provider"
        let secondPlugin = MockStreamingFallbackPlugin()
        secondPlugin.providerIdentifier = "second-provider"
        secondPlugin.displayName = "Second Provider"

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.first",
                    name: "First Provider",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: firstPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.second",
                    name: "Second Provider",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: secondPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(firstPlugin.providerId)
        modelManager.scheduleAutoUnloadIfNeeded(for: firstPlugin)
        modelManager.scheduleAutoUnloadIfNeeded(for: secondPlugin)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: firstPlugin.providerId,
            selectedProviderId: firstPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(firstPlugin.autoUnloadCount, 0)
        try await waitForAutoUnloadCount(1, count: { secondPlugin.autoUnloadCount })

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: secondPlugin.providerId,
            selectedProviderId: secondPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        try await waitForAutoUnloadCount(1, count: { firstPlugin.autoUnloadCount })
        XCTAssertEqual(secondPlugin.autoUnloadCount, 1)

        handler.stop()
        try await waitForAutoUnloadCount(2, count: { secondPlugin.autoUnloadCount })
    }

    func testStreamingFallbackDoesNotPreviewBeforeThreeSeconds() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(2500))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 0)
    }

    func testStreamingFallbackKeepsProviderLoadedBeforeFirstPreview() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockPreviewFallbackOptOutPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        modelManager.scheduleAutoUnloadIfNeeded(for: plugin)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(2500))
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        _ = await handler.finish()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testStreamingFallbackCallsPreviewAfterThreeSecondsEvenWithoutLiveSession() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 1)
        XCTAssertEqual(plugin.lastPrompt, "Fallback Terms")
    }

    func testStreamingFallbackUsesRecentWindowProviderInsteadOfFullBuffer() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let requestedWindowLock = OSAllocatedUnfairLock(initialState: Optional<TimeInterval>.none)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { window in
                requestedWindowLock.withLock { requestedWindow in
                    requestedWindow = window
                }
                return Array(repeating: 0.5, count: 16_000)
            },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        let finalRequestedWindow = requestedWindowLock.withLock { $0 }

        XCTAssertEqual(finalRequestedWindow, 10)
        XCTAssertEqual(plugin.recordedSampleCounts, [16_000])
    }

    func testPreviewFallbackOptOutSkipsIntermediateWorkAndAllowsFinalTranscription() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockPreviewFallbackOptOutPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.preview-opt-out",
                    name: "Mock Preview Opt Out",
                    version: "1.0.0",
                    principalClass: "MockPreviewFallbackOptOutPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        let liveResult = await handler.finish()
        let finalResult = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.5, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            engineOverrideId: plugin.providerId,
            cloudModelOverride: nil,
            prompt: "Final Terms"
        )
        let snapshot = await plugin.snapshot()

        XCTAssertNil(liveResult)
        XCTAssertEqual(finalResult.text, "final-Final Terms")
        XCTAssertEqual(snapshot.callCount, 1)
        XCTAssertEqual(snapshot.maxConcurrentTranscriptions, 1)
        XCTAssertEqual(snapshot.prompts, ["Final Terms"])
    }

    func testStreamingHandlerWaitsForFallbackPreviewBeforeFinalization() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3_600))
        let finishTask = Task { await handler.finish() }
        try await Task.sleep(for: .milliseconds(100))

        let inFlightSnapshot = await plugin.snapshot()
        XCTAssertEqual(inFlightSnapshot.callCount, 1)
        XCTAssertEqual(inFlightSnapshot.maxConcurrentTranscriptions, 1)

        await plugin.waitForActiveTranscriptionsToFinish()
        _ = await finishTask.value

        let finalSnapshot = await plugin.snapshot()
        XCTAssertEqual(finalSnapshot.maxConcurrentTranscriptions, 1)
    }

    func testStreamingHandlerCancelsInFlightFallbackPreviewWhenStopped() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        plugin.transcribeDelayNanoseconds = 400_000_000
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<80 {
            let snapshot = await plugin.snapshot()
            if snapshot.callCount > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let activeSnapshot = await plugin.snapshot()
        XCTAssertEqual(activeSnapshot.callCount, 1)

        handler.stop()
        await plugin.waitForActiveTranscriptionsToFinish()

        let cancellationObserved = await plugin.cancellationObservedDuringTranscribe()
        XCTAssertTrue(cancellationObserved)
    }

    func testPreviewFallbackOptOutDoesNotAutoUnloadDuringActiveRecording() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockPreviewFallbackOptOutPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.preview-opt-out",
                    name: "Mock Preview Opt Out",
                    version: "1.0.0",
                    principalClass: "MockPreviewFallbackOptOutPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        modelManager.scheduleAutoUnloadIfNeeded(for: plugin)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(2500))
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        let liveResult = await handler.finish()
        XCTAssertNil(liveResult)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testLiveSessionConsumesOnlyIncrementalAudioDeltas() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let chunks = [
            Array(repeating: Float(0.2), count: 4000),
            Array(repeating: Float(0.3), count: 2500),
            Array(repeating: Float(0.4), count: 1500),
        ]
        let indexLock = NSLock()
        var index = 0
        var nextOffset = 0

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                indexLock.lock()
                defer { indexLock.unlock() }
                guard index < chunks.count else {
                    return ([], nextOffset)
                }
                let chunk = chunks[index]
                index += 1
                nextOffset += chunk.count
                return (chunk, nextOffset)
            },
            bufferedDurationProvider: { 0.5 }
        )

        var activeChecks = 0
        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: {
                activeChecks += 1
                return activeChecks <= 4
            }
        )

        try await Task.sleep(for: .milliseconds(1200))
        let result = await handler.finish()

        XCTAssertEqual(result?.text, "finished")
        let recorded = await plugin.session.recordedChunks()
        XCTAssertEqual(recorded, chunks.map(\.count))
        XCTAssertEqual(plugin.lastPrompt, "Live Terms")
    }

    func testModelManagerUsesHintAwarePluginWhenMultipleHintsAreSelected() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockHintPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.hints",
                    name: "Mock Hints",
                    version: "1.0.0",
                    principalClass: "MockHintPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        _ = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )

        XCTAssertEqual(plugin.lastSelection.languageHints, ["de", "en"])
        XCTAssertNil(plugin.lastSelection.requestedLanguage)
    }

    func testModelManagerFallsBackToAutoDetectForLegacyPluginsWithMultipleHints() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let result = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )

        XCTAssertNil(result.detectedLanguage)
    }

    func testStreamingHandlerUsesHintAwareLiveSessionWhenAvailable() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockHintLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live-hints",
                    name: "Mock Live Hints",
                    version: "1.0.0",
                    principalClass: "MockHintLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in (Array(repeating: 0.1, count: 4000), 4000) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Hint Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .hints(["de", "en"]),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(150))
        _ = await handler.finish()

        XCTAssertEqual(plugin.lastSelection.languageHints, ["de", "en"])
        XCTAssertNil(plugin.lastSelection.requestedLanguage)
        XCTAssertEqual(plugin.lastPrompt, "Hint Terms")
    }

    func testStreamingHandlerAutoUnloadsLiveSessionWhenStateEndsBeforeFinish() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { false }
        )

        try await Task.sleep(for: .milliseconds(250))
        let cancelCount = await plugin.session.recordedCancelCount()
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testStreamingHandlerAutoUnloadsLiveSessionWhenAppendFailsDuringPreview() async throws {
        struct ExpectedFailure: Error {}

        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockLivePlugin()
        await plugin.session.setAppendError(ExpectedFailure())
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in (Array(repeating: 0.1, count: 4000), 4000) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(250))
        let cancelCount = await plugin.session.recordedCancelCount()
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testStreamingHandlerCancelsDelayedLiveSessionCreatedAfterFinish() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockLivePlugin()
        plugin.createLiveSessionDelayNanoseconds = 250_000_000
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<50 {
            if plugin.createLiveSessionStarted { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(plugin.createLiveSessionStarted)

        let result = await handler.finish()
        XCTAssertNil(result)

        try await Task.sleep(for: .milliseconds(300))
        let cancelCount = await plugin.session.recordedCancelCount()
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(plugin.autoUnloadCount, 0)

        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }

    func testStreamingHandlerWaitsForLivePreviewAppendBeforeFinalizing() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        await plugin.session.setAppendDelayNanoseconds(400_000_000)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        var offset = 0
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { currentOffset in
                let nextOffset = currentOffset + 4000
                offset = nextOffset
                return (Array(repeating: 0.1, count: 4000), nextOffset)
            },
            bufferedDurationProvider: { Double(offset) / 16000.0 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<20 {
            if await plugin.session.isAppending() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let didStartAppending = await plugin.session.isAppending()
        XCTAssertTrue(didStartAppending)
        _ = await handler.finish()

        let maxConcurrentAppends = await plugin.session.recordedMaxConcurrentAppends()
        XCTAssertEqual(maxConcurrentAppends, 1)
        let chunks = await plugin.session.recordedChunks()
        XCTAssertEqual(chunks, [4000, 4000])
    }

    func testStreamingHandlerIgnoresLateLiveProgressAfterStop() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 0.25 }
        )

        var updates: [String] = []
        handler.onPartialTextUpdate = { updates.append($0) }

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(100))
        handler.stop()
        await plugin.session.emitProgress("late")
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(updates, [])
    }

    func testStreamingHandlerDoesNotAppendQueuedPreviewChunkAfterFinish() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        await plugin.session.setAppendDelayNanoseconds(2_000_000_000)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { currentOffset in
                let nextOffset = currentOffset + 4000
                return (Array(repeating: 0.1, count: 4000), nextOffset)
            },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<20 {
            if await plugin.session.isAppending() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let didStartAppending = await plugin.session.isAppending()
        XCTAssertTrue(didStartAppending)
        _ = await handler.finish()

        let chunks = await plugin.session.recordedChunks()
        XCTAssertEqual(chunks, [4000, 4000])
    }

    func testStreamingHandlerFinalizesWithStoppedRecordingBufferTail() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        var buffer = Array(repeating: Float(0.1), count: 4000)
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { currentOffset in
                let clampedOffset = max(0, min(currentOffset, buffer.count))
                return (Array(buffer.dropFirst(clampedOffset)), buffer.count)
            },
            bufferedDurationProvider: { Double(buffer.count) / 16000.0 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<20 {
            let chunks = await plugin.session.recordedChunks()
            if chunks == [4000] { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let previewChunks = await plugin.session.recordedChunks()
        XCTAssertEqual(previewChunks, [4000])

        buffer = Array(repeating: Float(0.1), count: 9000)
        _ = await handler.finish(finalSamples: buffer)

        let chunks = await plugin.session.recordedChunks()
        XCTAssertEqual(chunks, [4000, 5000])
    }

    func testStreamingHandlerWaitsForLiveAppendBeforeStopCancelsSession() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        await plugin.session.setAppendDelayNanoseconds(500_000_000)

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { currentOffset in
                let nextOffset = currentOffset + 4000
                return (Array(repeating: 0.1, count: 4000), nextOffset)
            },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<20 {
            if await plugin.session.isAppending() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let didStartAppending = await plugin.session.isAppending()
        XCTAssertTrue(didStartAppending)

        handler.stop()
        try await Task.sleep(for: .milliseconds(100))
        let cancelCountBeforeAppendFinished = await plugin.session.recordedCancelCount()
        XCTAssertEqual(cancelCountBeforeAppendFinished, 1)

        try await Task.sleep(for: .milliseconds(2200))
        let cancelCountAfterAppendFinished = await plugin.session.recordedCancelCount()
        let chunks = await plugin.session.recordedChunks()
        XCTAssertEqual(cancelCountAfterAppendFinished, 1)
        XCTAssertEqual(chunks, [])
    }

    func testStreamingHandlerDoesNotLetStaleFinishClearRestartedSession() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let oldPlugin = MockLivePlugin()
        oldPlugin.providerIdentifier = "mock-live-old"
        oldPlugin.displayName = "Mock Live Old"
        await oldPlugin.session.setFinishDelayNanoseconds(300_000_000)

        let newPlugin = MockLivePlugin()
        newPlugin.providerIdentifier = "mock-live-new"
        newPlugin.displayName = "Mock Live New"

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live.old",
                    name: "Mock Live Old",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: oldPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live.new",
                    name: "Mock Live New",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: newPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(oldPlugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 0.25 }
        )

        var updates: [String] = []
        handler.onPartialTextUpdate = { updates.append($0) }

        handler.start(
            streamPrompt: "Old Terms",
            engineOverrideId: oldPlugin.providerId,
            selectedProviderId: oldPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(100))
        let finishTask = Task { await handler.finish() }
        try await Task.sleep(for: .milliseconds(50))

        modelManager.selectProvider(newPlugin.providerId)
        handler.start(
            streamPrompt: "New Terms",
            engineOverrideId: newPlugin.providerId,
            selectedProviderId: newPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(100))
        _ = await finishTask.value

        await newPlugin.session.emitProgress("new-progress")
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(updates, ["new-progress"])
    }

    func testStaleFinishReleaseDoesNotReleaseRestartedRecordingActivity() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let oldPlugin = MockStreamingFallbackPlugin()
        oldPlugin.providerIdentifier = "mock-fallback-old"
        oldPlugin.displayName = "Mock Fallback Old"
        oldPlugin.transcribeDelayNanoseconds = 300_000_000

        let newPlugin = MockStreamingFallbackPlugin()
        newPlugin.providerIdentifier = "mock-fallback-new"
        newPlugin.displayName = "Mock Fallback New"

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.fallback.old",
                    name: "Mock Fallback Old",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: oldPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.fallback.new",
                    name: "Mock Fallback New",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: newPlugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(oldPlugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in Array(repeating: 0.1, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Old Terms",
            engineOverrideId: oldPlugin.providerId,
            selectedProviderId: oldPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3_100))
        let finishTask = Task { await handler.finish() }
        try await Task.sleep(for: .milliseconds(50))

        modelManager.selectProvider(newPlugin.providerId)
        handler.start(
            streamPrompt: "New Terms",
            engineOverrideId: newPlugin.providerId,
            selectedProviderId: newPlugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        _ = await finishTask.value
        handler.releaseRecordingAutoUnloadActivity()

        try await waitForAutoUnloadCount(1, count: { oldPlugin.autoUnloadCount })
        XCTAssertEqual(newPlugin.autoUnloadCount, 0)

        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { newPlugin.autoUnloadCount })
    }

    func testFallbackPreviewFinishDoesNotWaitForSlowPreviewTranscription() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        let transcribeGate = SlowPreviewFallbackGate()
        plugin.transcribeGate = transcribeGate

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in Array(repeating: 0.1, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<40 {
            let snapshot = await plugin.snapshot()
            if snapshot.callCount > 0 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let activeSnapshot = await plugin.snapshot()
        XCTAssertEqual(activeSnapshot.callCount, 1)

        let start = ContinuousClock.now
        _ = await handler.finish()
        let elapsed = start.duration(to: ContinuousClock.now)

        XCTAssertLessThan(elapsed, .milliseconds(750))
        await transcribeGate.releaseAll()
        await plugin.waitForActiveTranscriptionsToFinish()
    }

    func testStreamingHandlerAutoUnloadsLiveSessionWhenFinalAppendFails() async throws {
        struct ExpectedFailure: Error {}

        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let originalAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            if let originalAutoUnload {
                UserDefaults.standard.set(originalAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            }
        }
        UserDefaults.standard.set(-1, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        var finalizing = false
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                finalizing ? (Array(repeating: 0.1, count: 4000), 4000) : ([], 0)
            },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(100))
        await plugin.session.setAppendError(ExpectedFailure())
        finalizing = true

        let result = await handler.finish()

        XCTAssertNil(result)
        try await Task.sleep(for: .milliseconds(150))
        let cancelCount = await plugin.session.recordedCancelCount()
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(plugin.autoUnloadCount, 0)
        handler.releaseRecordingAutoUnloadActivity()
        try await waitForAutoUnloadCount(1, count: { plugin.autoUnloadCount })
    }
}
