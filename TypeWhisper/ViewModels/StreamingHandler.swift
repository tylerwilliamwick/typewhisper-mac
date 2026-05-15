import Foundation
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "StreamingHandler")

final class StreamingHandler: @unchecked Sendable {
    private enum PreviewMode {
        case idle
        case starting
        case disabled
        case liveCandidate
        case liveSession
        case fallback
    }

    private actor AsyncOperationGate {
        private var isLocked = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            if !isLocked {
                isLocked = true
                return
            }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release() {
            if waiters.isEmpty {
                isLocked = false
            } else {
                waiters.removeFirst().resume()
            }
        }
    }

    private struct SharedState {
        var confirmedStreamingText = ""
        var liveSessionHandle: ModelManagerService.LiveTranscriptionSessionHandle?
        var recordingAutoUnloadActivity: ModelManagerService.AutoUnloadActivity?
        var pendingRecordingAutoUnloadActivities: [ModelManagerService.AutoUnloadActivity] = []
        var generation: UUID?
        var previewMode: PreviewMode = .idle
        var sampleCursor = 0
    }

    private static let liveSessionPollInterval: Duration = .milliseconds(350)
    private static let fallbackPollInterval: Duration = .seconds(3)
    private static let fallbackPreviewWindowDuration: TimeInterval = 10

    private var streamingTask: Task<Void, Never>?
    private let progressText = OSAllocatedUnfairLock(initialState: "")
    private let sharedState = OSAllocatedUnfairLock(initialState: SharedState())
    private let liveSessionOperationGate = AsyncOperationGate()

    private let modelManager: ModelManagerService
    private let bufferProvider: () -> [Float]
    private let recentBufferProvider: (TimeInterval) -> [Float]
    private let bufferDeltaProvider: (Int) -> (samples: [Float], nextOffset: Int)
    private let bufferedDurationProvider: () -> Double

    var onPartialTextUpdate: ((String) -> Void)?
    var onStreamingStateChange: ((Bool) -> Void)?

    init(
        modelManager: ModelManagerService,
        bufferProvider: @escaping () -> [Float],
        recentBufferProvider: @escaping (TimeInterval) -> [Float],
        bufferDeltaProvider: @escaping (Int) -> (samples: [Float], nextOffset: Int),
        bufferedDurationProvider: @escaping () -> Double
    ) {
        self.modelManager = modelManager
        self.bufferProvider = bufferProvider
        self.recentBufferProvider = recentBufferProvider
        self.bufferDeltaProvider = bufferDeltaProvider
        self.bufferedDurationProvider = bufferedDurationProvider
    }

    @MainActor
    func start(
        streamPrompt: String,
        engineOverrideId: String?,
        selectedProviderId: String?,
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        cloudModelOverride: String?,
        allowLiveTranscription: Bool,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) {
        stop()

        let providerId = engineOverrideId ?? selectedProviderId
        guard let providerId,
              PluginManager.shared.transcriptionEngine(for: providerId) != nil else {
            logger.info("Live transcript preview skipped: provider unavailable")
            return
        }

        let generation = UUID()
        resetStreamingState(generation: generation, previewMode: allowLiveTranscription ? .starting : .disabled)
        let recordingAutoUnloadActivity = beginProviderAutoUnloadActivity(providerId: providerId)
        sharedState.withLock { $0.recordingAutoUnloadActivity = recordingAutoUnloadActivity }
        guard allowLiveTranscription else {
            logger.info("Live transcript preview skipped: disabled")
            return
        }

        onStreamingStateChange?(true)

        streamingTask = Task { [weak self] in
            guard let self else { return }

            let supportsLiveSession = await MainActor.run {
                self.modelManager.supportsLiveTranscriptionSession(engineOverrideId: engineOverrideId)
            }

            if supportsLiveSession {
                self.setPreviewMode(.liveCandidate, generation: generation)
                if let handle = try? await self.modelManager.createLiveTranscriptionSession(
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: engineOverrideId,
                    cloudModelOverride: cloudModelOverride,
                    prompt: streamPrompt,
                    onProgress: { [weak self] text in
                        guard let self else { return false }
                        guard self.isCurrentGeneration(generation) else { return false }
                        let confirmed = self.progressText.withLock { $0 }
                        let stable = Self.stabilizeText(confirmed: confirmed, new: text)
                        self.progressText.withLock { $0 = stable }
                        self.sharedState.withLock { $0.confirmedStreamingText = stable }
                        Task { @MainActor [weak self] in
                            guard self?.isCurrentGeneration(generation) == true else { return }
                            self?.onPartialTextUpdate?(stable)
                        }
                        return true
                    }
                ) {
                    guard self.storeLiveSessionHandle(handle, generation: generation) else {
                        await self.modelManager.cancelLiveTranscriptionSession(handle)
                        return
                    }
                    self.setPreviewMode(.liveSession, generation: generation)
                    logger.info("Live transcript preview using live session providerId=\(handle.providerId, privacy: .public)")
                    await self.runLiveSessionLoop(generation: generation, stateCheck: stateCheck)
                    await self.cancelLiveSessionIfCurrent(handle, notifyStreamingStopped: true)
                    return
                }
            }

            guard self.modelManager.allowsTranscriptPreviewFallback(
                engineOverrideId: engineOverrideId,
                selectedProviderId: selectedProviderId
            ) else {
                logger.info("Live transcript preview fallback skipped providerId=\(providerId, privacy: .public) reason=policy-opt-out")
                await MainActor.run { [weak self] in
                    guard self?.isCurrentGeneration(generation) == true else { return }
                    self?.clearStreamingState(notifyStreamingStopped: true)
                }
                return
            }

            self.setPreviewMode(.fallback, generation: generation)
            logger.info("Live transcript preview using fallback batch providerId=\(providerId, privacy: .public)")
            await self.runFallbackLoop(
                streamPrompt: streamPrompt,
                engineOverrideId: engineOverrideId,
                languageSelection: languageSelection,
                task: task,
                cloudModelOverride: cloudModelOverride,
                generation: generation,
                stateCheck: stateCheck
            )
        }
    }

    @MainActor
    private func beginProviderAutoUnloadActivity(
        providerId: String
    ) -> ModelManagerService.AutoUnloadActivity? {
        guard let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return nil
        }
        return modelManager.beginAutoUnloadActivity(for: plugin)
    }

    @MainActor
    func finish(finalSamples: [Float]? = nil) async -> TranscriptionResult? {
        let generation = currentGeneration()
        deferRecordingAutoUnloadActivity(generation: generation)
        let handle = takeLiveSessionHandle(generation: generation)
        let task = streamingTask
        streamingTask = nil

        guard let handle else {
            let shouldWaitForLiveSession = shouldWaitForLiveSessionOperation(generation: generation)
            let lateHandle = cancelStreamingGeneration(generation, notifyStreamingStopped: true)
            task?.cancel()
            if shouldWaitForLiveSession {
                await waitForCurrentOperationToFinish()
            }
            if let lateHandle {
                await modelManager.cancelLiveTranscriptionSession(lateHandle)
            }
            return nil
        }

        do {
            await liveSessionOperationGate.acquire()
            task?.cancel()
            let result: TranscriptionResult
            do {
                if let generation, isCurrentGeneration(generation) {
                    let delta = if let finalSamples {
                        bufferDeltaFromCurrentCursor(finalSamples: finalSamples)
                    } else {
                        bufferDeltaFromCurrentCursor()
                    }
                    if !delta.samples.isEmpty {
                        try await handle.session.appendAudio(samples: delta.samples)
                        setSampleCursor(delta.nextOffset, generation: generation)
                    }
                }
                result = try await modelManager.finishLiveTranscriptionSession(
                    handle,
                    bufferedDuration: finalSamples.map { Double($0.count) / 16000.0 } ?? bufferedDurationProvider()
                )
                await liveSessionOperationGate.release()
            } catch {
                await liveSessionOperationGate.release()
                throw error
            }
            guard let generation, isCurrentGeneration(generation) else {
                return result
            }
            clearStreamingState(notifyStreamingStopped: true)

            let finalText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            progressText.withLock { $0 = finalText }
            sharedState.withLock { $0.confirmedStreamingText = finalText }
            return result
        } catch {
            logger.warning("Finalizing live transcription failed: \(error.localizedDescription)")
            await modelManager.cancelLiveTranscriptionSession(handle)
            if let generation, isCurrentGeneration(generation) {
                clearStreamingState(notifyStreamingStopped: true)
            }
            return nil
        }
    }

    @MainActor
    func stop() {
        let task = streamingTask
        streamingTask = nil

        let (handle, activity) = sharedState.withLock { state in
            let handle = state.liveSessionHandle
            state.liveSessionHandle = nil
            let activity = state.recordingAutoUnloadActivity
            state.recordingAutoUnloadActivity = nil
            return (handle, activity)
        }
        if task == nil, handle == nil {
            modelManager.endAutoUnloadActivity(activity)
        } else if task != nil || handle != nil || activity != nil {
            Task { [modelManager, liveSessionOperationGate] in
                task?.cancel()
                await liveSessionOperationGate.acquire()
                await liveSessionOperationGate.release()
                if let handle {
                    await modelManager.cancelLiveTranscriptionSession(handle)
                }
                await MainActor.run {
                    modelManager.endAutoUnloadActivity(activity)
                }
            }
        }

        clearStreamingState(notifyStreamingStopped: true)
    }

    private func runLiveSessionLoop(
        generation: UUID,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) async {
        while !Task.isCancelled {
            guard await stateCheck() else { break }

            do {
                await liveSessionOperationGate.acquire()
                do {
                    guard !Task.isCancelled else {
                        await liveSessionOperationGate.release()
                        break
                    }
                    guard let handle = liveSessionHandle(for: generation) else {
                        await liveSessionOperationGate.release()
                        break
                    }
                    let delta = bufferDeltaFromCurrentCursor()
                    if !delta.samples.isEmpty {
                        try await handle.session.appendAudio(samples: delta.samples)
                        setSampleCursor(delta.nextOffset, generation: generation)
                    }
                    await liveSessionOperationGate.release()
                } catch {
                    await liveSessionOperationGate.release()
                    throw error
                }
            } catch {
                logger.warning("Live transcription append failed: \(error.localizedDescription)")
                break
            }

            try? await Task.sleep(for: Self.liveSessionPollInterval)
        }
    }

    private func takeLiveSessionHandle(
        matching expectedHandle: ModelManagerService.LiveTranscriptionSessionHandle? = nil,
        generation: UUID? = nil
    ) -> ModelManagerService.LiveTranscriptionSessionHandle? {
        sharedState.withLock { state in
            if let generation, state.generation != generation {
                return nil
            }
            guard let currentHandle = state.liveSessionHandle else {
                return nil
            }
            if let expectedHandle,
               ObjectIdentifier(currentHandle.session) != ObjectIdentifier(expectedHandle.session) {
                return nil
            }
            state.liveSessionHandle = nil
            return currentHandle
        }
    }

    private func storeLiveSessionHandle(
        _ handle: ModelManagerService.LiveTranscriptionSessionHandle,
        generation: UUID
    ) -> Bool {
        sharedState.withLock { state in
            guard state.generation == generation else {
                return false
            }
            state.liveSessionHandle = handle
            return true
        }
    }

    private func cancelLiveSessionIfCurrent(
        _ expectedHandle: ModelManagerService.LiveTranscriptionSessionHandle,
        notifyStreamingStopped: Bool
    ) async {
        let generation = currentGeneration()
        guard let handle = takeLiveSessionHandle(matching: expectedHandle, generation: generation) else {
            return
        }
        await modelManager.cancelLiveTranscriptionSession(handle)
        await MainActor.run { [weak self] in
            if let generation {
                guard self?.isCurrentGeneration(generation) == true else { return }
            }
            self?.clearStreamingState(notifyStreamingStopped: notifyStreamingStopped)
        }
    }

    private func takeRecordingAutoUnloadActivity() -> ModelManagerService.AutoUnloadActivity? {
        sharedState.withLock { state in
            if !state.pendingRecordingAutoUnloadActivities.isEmpty {
                return state.pendingRecordingAutoUnloadActivities.removeFirst()
            }
            let activity = state.recordingAutoUnloadActivity
            state.recordingAutoUnloadActivity = nil
            return activity
        }
    }

    private func deferRecordingAutoUnloadActivity(generation: UUID?) {
        sharedState.withLock { state in
            if let generation, state.generation != generation {
                return
            }
            guard let activity = state.recordingAutoUnloadActivity else { return }
            state.recordingAutoUnloadActivity = nil
            state.pendingRecordingAutoUnloadActivities.append(activity)
        }
    }

    @MainActor
    private func releaseCurrentRecordingAutoUnloadActivity() {
        let activity = sharedState.withLock { state in
            let activity = state.recordingAutoUnloadActivity
            state.recordingAutoUnloadActivity = nil
            return activity
        }
        modelManager.endAutoUnloadActivity(activity)
    }

    @MainActor
    func releaseRecordingAutoUnloadActivity() {
        let activity = takeRecordingAutoUnloadActivity()
        modelManager.endAutoUnloadActivity(activity)
    }

    private func runFallbackLoop(
        streamPrompt: String,
        engineOverrideId: String?,
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        cloudModelOverride: String?,
        generation: UUID,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) async {
        try? await Task.sleep(for: Self.fallbackPollInterval)

        while !Task.isCancelled {
            guard isCurrentGeneration(generation) else { break }
            guard await stateCheck() else { break }
            let buffer = recentBufferProvider(Self.fallbackPreviewWindowDuration)
            let bufferDuration = Double(buffer.count) / 16000.0

            if bufferDuration > 0.5 {
                do {
                    await liveSessionOperationGate.acquire()
                    let result: TranscriptionResult
                    do {
                        guard !Task.isCancelled, isCurrentGeneration(generation) else {
                            await liveSessionOperationGate.release()
                            break
                        }
                        result = try await modelManager.transcribe(
                            audioSamples: buffer,
                            languageSelection: languageSelection,
                            task: task,
                            engineOverrideId: engineOverrideId,
                            cloudModelOverride: cloudModelOverride,
                            prompt: streamPrompt,
                            onProgress: { [weak self] text in
                                guard let self, !Task.isCancelled else { return false }
                                let confirmed = self.progressText.withLock { $0 }
                                let stable = Self.stabilizeText(confirmed: confirmed, new: text)
                                Task { @MainActor [weak self] in
                                    guard self?.isCurrentGeneration(generation) == true else { return }
                                    self?.onPartialTextUpdate?(stable)
                                }
                                return true
                            }
                        )
                        await liveSessionOperationGate.release()
                    } catch {
                        await liveSessionOperationGate.release()
                        throw error
                    }
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        guard isCurrentGeneration(generation) else { break }
                        let confirmed = confirmedStreamingText()
                        let stable = Self.stabilizeText(confirmed: confirmed, new: text)
                        progressText.withLock { $0 = stable }
                        sharedState.withLock { $0.confirmedStreamingText = stable }
                        await MainActor.run { [weak self] in
                            guard self?.isCurrentGeneration(generation) == true else { return }
                            self?.onPartialTextUpdate?(stable)
                        }
                    }
                } catch {
                    logger.warning("Streaming preview error: \(error.localizedDescription)")
                }
            }

            try? await Task.sleep(for: Self.fallbackPollInterval)
        }
    }

    private func bufferDeltaFromCurrentCursor() -> (samples: [Float], nextOffset: Int) {
        let sampleCursor = sharedState.withLock { $0.sampleCursor }
        return bufferDeltaProvider(sampleCursor)
    }

    private func bufferDeltaFromCurrentCursor(finalSamples: [Float]) -> (samples: [Float], nextOffset: Int) {
        let sampleCursor = sharedState.withLock { $0.sampleCursor }
        let clampedOffset = max(0, min(sampleCursor, finalSamples.count))
        return (Array(finalSamples.dropFirst(clampedOffset)), finalSamples.count)
    }

    private func setSampleCursor(_ sampleCursor: Int) {
        sharedState.withLock { $0.sampleCursor = sampleCursor }
    }

    private func setSampleCursor(_ sampleCursor: Int, generation: UUID) {
        sharedState.withLock { state in
            guard state.generation == generation else { return }
            state.sampleCursor = sampleCursor
        }
    }

    private func resetStreamingState(generation: UUID? = nil) {
        sharedState.withLock { state in
            state.confirmedStreamingText = ""
            state.liveSessionHandle = nil
            state.generation = generation
            state.previewMode = generation == nil ? .idle : .starting
            state.sampleCursor = 0
        }
        progressText.withLock { $0 = "" }
    }

    private func resetStreamingState(generation: UUID?, previewMode: PreviewMode) {
        sharedState.withLock { state in
            state.confirmedStreamingText = ""
            state.liveSessionHandle = nil
            state.generation = generation
            state.previewMode = previewMode
            state.sampleCursor = 0
        }
        progressText.withLock { $0 = "" }
    }

    @MainActor
    private func cancelStreamingGeneration(
        _ generation: UUID?,
        notifyStreamingStopped: Bool
    ) -> ModelManagerService.LiveTranscriptionSessionHandle? {
        let handle: ModelManagerService.LiveTranscriptionSessionHandle? = sharedState.withLock { state in
            if let generation, state.generation != generation {
                return nil
            }
            let handle = state.liveSessionHandle
            state.confirmedStreamingText = ""
            state.liveSessionHandle = nil
            state.generation = nil
            state.previewMode = .idle
            state.sampleCursor = 0
            return handle
        }
        progressText.withLock { $0 = "" }
        if notifyStreamingStopped {
            onStreamingStateChange?(false)
        }
        return handle
    }

    private func isCurrentGeneration(_ generation: UUID) -> Bool {
        sharedState.withLock { $0.generation == generation }
    }

    private func currentGeneration() -> UUID? {
        sharedState.withLock { $0.generation }
    }

    private func setPreviewMode(_ previewMode: PreviewMode, generation: UUID) {
        sharedState.withLock { state in
            guard state.generation == generation else { return }
            state.previewMode = previewMode
        }
    }

    private func shouldWaitForLiveSessionOperation(generation: UUID?) -> Bool {
        sharedState.withLock { state in
            if let generation, state.generation != generation {
                return false
            }
            switch state.previewMode {
            case .starting, .liveCandidate, .liveSession:
                return true
            case .idle, .disabled, .fallback:
                return false
            }
        }
    }

    private func waitForCurrentOperationToFinish() async {
        await liveSessionOperationGate.acquire()
        await liveSessionOperationGate.release()
    }

    private func liveSessionHandle(
        for generation: UUID
    ) -> ModelManagerService.LiveTranscriptionSessionHandle? {
        sharedState.withLock { state in
            guard state.generation == generation else {
                return nil
            }
            return state.liveSessionHandle
        }
    }

    @MainActor
    private func clearStreamingState(notifyStreamingStopped: Bool) {
        resetStreamingState()
        if notifyStreamingStopped {
            onStreamingStateChange?(false)
        }
    }

    private func confirmedStreamingText() -> String {
        sharedState.withLock { $0.confirmedStreamingText }
    }

    /// Keeps confirmed text stable and only appends new content.
    nonisolated static func stabilizeText(confirmed: String, new: String) -> String {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !confirmed.isEmpty else { return new }
        guard !new.isEmpty else { return confirmed }

        if new.hasPrefix(confirmed) { return new }

        let confirmedChars = Array(confirmed.unicodeScalars)
        let newChars = Array(new.unicodeScalars)
        var matchEnd = 0
        for i in 0..<min(confirmedChars.count, newChars.count) {
            if confirmedChars[i] == newChars[i] {
                matchEnd = i + 1
            } else {
                break
            }
        }

        if matchEnd > confirmed.count / 2 {
            let newContent = String(new.unicodeScalars.dropFirst(matchEnd))
            return confirmed + newContent
        }

        let minOverlap = min(20, confirmedChars.count / 4)
        let maxShift = min(confirmedChars.count - minOverlap, 150)
        if maxShift > 0 {
            for dropCount in 1...maxShift {
                let suffix = String(confirmed.unicodeScalars.dropFirst(dropCount))
                if new.hasPrefix(suffix) {
                    let newTail = String(new.unicodeScalars.dropFirst(confirmed.unicodeScalars.count - dropCount))
                    return newTail.isEmpty ? confirmed : confirmed + newTail
                }
            }
        }

        return new
    }
}
