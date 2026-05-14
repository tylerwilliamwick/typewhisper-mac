import Foundation
import TypeWhisperPluginSDK
import os

private let apiLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "APIHandlers")

final class APIHandlers: @unchecked Sendable {
    private let modelManager: ModelManagerService
    private let audioFileService: AudioFileService
    private let translationService: AnyObject? // TranslationService (macOS 15+)
    private let historyService: HistoryService
    private let workflowService: WorkflowService
    private let workflowTextProcessingService: WorkflowTextProcessingService
    private let dictionaryService: DictionaryService
    private let dictationViewModel: DictationViewModel

    init(
        modelManager: ModelManagerService,
        audioFileService: AudioFileService,
        translationService: AnyObject?,
        historyService: HistoryService,
        workflowService: WorkflowService,
        workflowTextProcessingService: WorkflowTextProcessingService,
        dictionaryService: DictionaryService,
        dictationViewModel: DictationViewModel
    ) {
        self.modelManager = modelManager
        self.audioFileService = audioFileService
        self.translationService = translationService
        self.historyService = historyService
        self.workflowService = workflowService
        self.workflowTextProcessingService = workflowTextProcessingService
        self.dictionaryService = dictionaryService
        self.dictationViewModel = dictationViewModel
    }

    func register(on router: APIRouter) {
        router.register("POST", "/v1/transcribe", handler: handleTranscribe)
        router.register("POST", "/v1/transcribe/local-file", handler: handleTranscribeLocalFile)
        router.register("GET", "/v1/status", handler: handleStatus)
        router.register("GET", "/v1/models", handler: handleModels)
        router.register("GET", "/v1/history", handler: handleGetHistory)
        router.register("DELETE", "/v1/history", handler: handleDeleteHistory)
        router.register("GET", "/v1/rules", handler: handleGetRules)
        router.register("PUT", "/v1/rules/toggle", handler: handleToggleRule)
        router.register("GET", "/v1/profiles", handler: handleGetRules)
        router.register("PUT", "/v1/profiles/toggle", handler: handleToggleRule)
        router.register("POST", "/v1/workflows/process", handler: handleProcessWorkflow)
        router.register("POST", "/v1/dictation/start", handler: handleStartDictation)
        router.register("POST", "/v1/dictation/stop", handler: handleStopDictation)
        router.register("GET", "/v1/dictation/status", handler: handleDictationStatus)
        router.register("GET", "/v1/dictation/transcription", handler: handleDictationTranscription)
        router.register("GET", "/v1/dictionary/terms", handler: handleGetDictionaryTerms)
        router.register("PUT", "/v1/dictionary/terms", handler: handlePutDictionaryTerms)
        router.register("DELETE", "/v1/dictionary/terms", handler: handleDeleteDictionaryTerms)
    }

    // MARK: - POST /v1/transcribe

    private struct TranscribeOptions {
        var language: String? = nil
        var languageHints: [String] = []
        var task: TranscriptionTask = .transcribe
        var targetLanguage: String? = nil
        var responseFormat = "json"
        var requestPrompt: String? = nil
        var engineOverride: String? = nil
        var modelOverride: String? = nil
        var workflowId: String? = nil
        var workflow: String? = nil
        var workflowProvider: String? = nil
        var workflowModel: String? = nil
        var awaitDownload = false
    }

    private struct LocalFileTranscribeRequest: Decodable {
        let path: String
        let language: String?
        let languageHints: [String]?
        let task: String?
        let targetLanguage: String?
        let responseFormat: String?
        let prompt: String?
        let engine: String?
        let model: String?
        let workflow: String?
        let workflowId: String?
        let workflowProvider: String?
        let workflowModel: String?

        enum CodingKeys: String, CodingKey {
            case path
            case language
            case languageHints = "language_hints"
            case task
            case targetLanguage = "target_language"
            case responseFormat = "response_format"
            case prompt
            case engine
            case model
            case workflow
            case workflowId = "workflow_id"
            case workflowProvider = "workflow_provider"
            case workflowModel = "workflow_model"
        }
    }

    private func handleTranscribe(_ request: HTTPRequest) async -> HTTPResponse {
        let audioData: Data
        var fileExtension = "wav"
        var options = TranscribeOptions(awaitDownload: request.queryParams["await_download"] == "1")

        let contentType = request.headers["content-type"] ?? ""

        if contentType.contains("multipart/form-data"),
           let boundary = extractBoundary(from: contentType) {
            let parts = HTTPRequestParser.parseMultipart(body: request.body, boundary: boundary)

            guard let filePart = parts.first(where: { $0.name == "file" }) else {
                return .error(status: 400, message: "Missing 'file' part in multipart form data")
            }

            audioData = filePart.data

            if let fn = filePart.filename, let ext = fn.split(separator: ".").last {
                fileExtension = String(ext).lowercased()
            } else if let ct = filePart.contentType {
                fileExtension = extensionFromMIME(ct)
            }

            if let langPart = parts.first(where: { $0.name == "language" }),
               let val = String(data: langPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.language = val
            }

            options.languageHints = parts
                .filter { $0.name == "language_hint" }
                .compactMap { String(data: $0.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            if let taskPart = parts.first(where: { $0.name == "task" }),
               let val = String(data: taskPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = TranscriptionTask(rawValue: val) {
                options.task = parsed
            }

            if let targetPart = parts.first(where: { $0.name == "target_language" }),
               let val = String(data: targetPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.targetLanguage = val
            }

            if let formatPart = parts.first(where: { $0.name == "response_format" }),
               let val = String(data: formatPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.responseFormat = val
            }

            if let promptPart = parts.first(where: { $0.name == "prompt" }),
               let val = String(data: promptPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.requestPrompt = val
            }

            if let enginePart = parts.first(where: { $0.name == "engine" }),
               let val = String(data: enginePart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.engineOverride = val
            }

            if let modelPart = parts.first(where: { $0.name == "model" }),
               let val = String(data: modelPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.modelOverride = val
            }

            options.workflow = multipartValue(named: "workflow", in: parts)
            options.workflowId = multipartValue(named: "workflow_id", in: parts)
            options.workflowProvider = multipartValue(named: "workflow_provider", in: parts)
            options.workflowModel = multipartValue(named: "workflow_model", in: parts)
        } else if !request.body.isEmpty {
            audioData = request.body
            fileExtension = extensionFromMIME(contentType)
            options.language = request.headers["x-language"]
            options.languageHints = request.headers["x-language-hints"]?
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            if let taskStr = request.headers["x-task"], let parsed = TranscriptionTask(rawValue: taskStr) {
                options.task = parsed
            }
            options.targetLanguage = request.headers["x-target-language"]
            if let format = request.headers["x-response-format"], !format.isEmpty {
                options.responseFormat = format
            }
            if let prompt = request.headers["x-prompt"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                options.requestPrompt = prompt
            }
            if let engine = request.headers["x-engine"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !engine.isEmpty {
                options.engineOverride = engine
            }
            if let model = request.headers["x-model"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !model.isEmpty {
                options.modelOverride = model
            }
            options.workflow = cleaned(request.headers["x-workflow"])
            options.workflowId = cleaned(request.headers["x-workflow-id"])
            options.workflowProvider = cleaned(request.headers["x-workflow-provider"])
            options.workflowModel = cleaned(request.headers["x-workflow-model"])
        } else {
            return .error(status: 400, message: "No audio data provided")
        }

        guard !audioData.isEmpty else {
            return .error(status: 400, message: "Empty audio data")
        }

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".\(fileExtension)")

        do {
            try audioData.write(to: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let samples = try await audioFileService.loadAudioSamples(from: tempURL)
            return await transcribeLoadedSamples(samples, options: options)
        } catch {
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    private func handleTranscribeLocalFile(_ request: HTTPRequest) async -> HTTPResponse {
        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: LocalFileTranscribeRequest
        do {
            payload = try JSONDecoder().decode(LocalFileTranscribeRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        let fileURL = URL(fileURLWithPath: payload.path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .error(status: 400, message: "File not found")
        }

        guard AudioFileService.supportedExtensions.contains(fileURL.pathExtension.lowercased()) else {
            return .error(status: 400, message: "Unsupported audio format")
        }

        var options = TranscribeOptions(awaitDownload: request.queryParams["await_download"] == "1")
        options.language = payload.language?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.languageHints = payload.languageHints?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
        if let task = payload.task.flatMap(TranscriptionTask.init(rawValue:)) {
            options.task = task
        }
        options.targetLanguage = payload.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let responseFormat = payload.responseFormat?.trimmingCharacters(in: .whitespacesAndNewlines), !responseFormat.isEmpty {
            options.responseFormat = responseFormat
        }
        options.requestPrompt = payload.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.engineOverride = payload.engine?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.modelOverride = payload.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflow = payload.workflow?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflowId = payload.workflowId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflowProvider = payload.workflowProvider?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.workflowModel = payload.workflowModel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        do {
            let samples = try await audioFileService.loadAudioSamples(from: fileURL)
            return await transcribeLoadedSamples(samples, options: options)
        } catch {
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    private func transcribeLoadedSamples(_ samples: [Float], options: TranscribeOptions) async -> HTTPResponse {
        if options.language != nil, !options.languageHints.isEmpty {
            return .error(status: 400, message: "Use either 'language' or 'language_hint', not both")
        }

        let resolvedOverride: ResolvedOverride
        switch await resolveEngineModelOverride(
            engine: options.engineOverride,
            model: options.modelOverride,
            awaitDownload: options.awaitDownload
        ) {
        case .use(let value):
            resolvedOverride = value
        case .reject(let response):
            return response
        }

        if resolvedOverride.engineId == nil {
            let hasEngine = await modelManager.selectedProviderId != nil
            guard hasEngine else {
                return .error(status: 503, message: "No engine selected. Select an engine in TypeWhisper first.")
            }
        }

        do {
            let effectiveProviderId: String?
            if let engineId = resolvedOverride.engineId {
                effectiveProviderId = engineId
            } else {
                effectiveProviderId = await modelManager.selectedProviderId
            }
            let dictionaryPrompt = await MainActor.run {
                dictionaryService.getTermsForPrompt(providerId: effectiveProviderId)
            }
            let prompt = mergedPrompt(requestPrompt: options.requestPrompt, dictionaryPrompt: dictionaryPrompt)
            let languageSelection: LanguageSelection
            if !options.languageHints.isEmpty {
                languageSelection = LanguageSelection.auto.withSelectedCodes(options.languageHints, nilBehavior: .auto)
            } else if let language = options.language {
                languageSelection = .exact(language)
            } else {
                languageSelection = .auto
            }
            let result = try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: languageSelection,
                task: options.task,
                engineOverrideId: resolvedOverride.engineId,
                cloudModelOverride: resolvedOverride.modelId,
                prompt: prompt
            )

            var finalText = result.text
            if let targetCode = options.targetLanguage {
                #if canImport(Translation)
                if #available(macOS 15, *), let ts = translationService as? TranslationService {
                    if let targetNormalized = TranslationService.normalizedLanguageIdentifier(from: targetCode) {
                        if targetCode.caseInsensitiveCompare(targetNormalized) != .orderedSame {
                            apiLogger.info("API translation target normalized \(targetCode, privacy: .public) -> \(targetNormalized, privacy: .public)")
                        }
                        let target = Locale.Language(identifier: targetNormalized)
                        let sourceRaw = result.detectedLanguage
                        let sourceNormalized = TranslationService.normalizedLanguageIdentifier(from: sourceRaw)
                        if let sourceRaw {
                            if let sourceNormalized {
                                if sourceRaw.caseInsensitiveCompare(sourceNormalized) != .orderedSame {
                                    apiLogger.info("API translation source normalized \(sourceRaw, privacy: .public) -> \(sourceNormalized, privacy: .public)")
                                }
                            } else {
                                apiLogger.warning("API translation source language \(sourceRaw, privacy: .public) invalid, using auto source")
                            }
                        }
                        let sourceLanguage = sourceNormalized.map { Locale.Language(identifier: $0) }
                        finalText = try await ts.translate(
                            text: finalText,
                            to: target,
                            source: sourceLanguage
                        )
                    } else {
                        apiLogger.error("API translation target language invalid: \(targetCode, privacy: .public)")
                    }
                } else {
                    return .error(status: 501, message: "Translation requires macOS 15 or later")
                }
                #else
                return .error(status: 501, message: "Translation requires macOS 15 or later")
                #endif
            }

            let modelId = await resolveResponseModelId(
                override: resolvedOverride,
                engineUsed: result.engineUsed
            )
            let workflowResult: WorkflowProcessOutcome?
            if options.workflowId != nil || options.workflow != nil {
                let payload = WorkflowProcessRequest(
                    workflow_id: options.workflowId,
                    workflow: options.workflow,
                    text: finalText,
                    detected_language: result.detectedLanguage,
                    provider: options.workflowProvider,
                    model: options.workflowModel
                )
                switch await performWorkflowProcessing(payload) {
                case .success(let outcome):
                    workflowResult = outcome
                    finalText = outcome.text
                case .failure(let response):
                    return response
                }
            } else {
                workflowResult = nil
            }
            let totalProcessingTime = result.processingTime + (workflowResult?.processingTime ?? 0)

            if options.responseFormat == "verbose_json" {
                struct SegmentEntry: Encodable {
                    let start: Double
                    let end: Double
                    let text: String
                    let speaker: String?
                    let speakerConfidence: Double?

                    enum CodingKeys: String, CodingKey {
                        case start
                        case end
                        case text
                        case speaker
                        case speakerConfidence = "speaker_confidence"
                    }

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.container(keyedBy: CodingKeys.self)
                        try container.encode(start, forKey: .start)
                        try container.encode(end, forKey: .end)
                        try container.encode(text, forKey: .text)
                        try container.encodeIfPresent(speaker, forKey: .speaker)
                        try container.encodeIfPresent(speakerConfidence, forKey: .speakerConfidence)
                    }
                }

                struct VerboseResponse: Encodable {
                    let text: String
                    let source_text: String?
                    let workflow_id: String?
                    let workflow_name: String?
                    let workflow_provider: String?
                    let workflow_model: String?
                    let language: String?
                    let duration: Double
                    let processing_time: Double
                    let engine: String
                    let model: String?
                    let segments: [SegmentEntry]
                }

                let segments = result.segments.map {
                    SegmentEntry(
                        start: $0.start,
                        end: $0.end,
                        text: $0.text,
                        speaker: $0.speakerLabel,
                        speakerConfidence: $0.speakerConfidence
                    )
                }

                return .json(VerboseResponse(
                    text: finalText,
                    source_text: workflowResult?.sourceText,
                    workflow_id: workflowResult?.workflowId,
                    workflow_name: workflowResult?.workflowName,
                    workflow_provider: workflowResult?.provider,
                    workflow_model: workflowResult?.model,
                    language: result.detectedLanguage,
                    duration: result.duration,
                    processing_time: totalProcessingTime,
                    engine: result.engineUsed,
                    model: modelId,
                    segments: segments
                ))
            } else {
                struct TranscribeResponse: Encodable {
                    let text: String
                    let source_text: String?
                    let workflow_id: String?
                    let workflow_name: String?
                    let workflow_provider: String?
                    let workflow_model: String?
                    let language: String?
                    let duration: Double
                    let processing_time: Double
                    let engine: String
                    let model: String?
                }

                return .json(TranscribeResponse(
                    text: finalText,
                    source_text: workflowResult?.sourceText,
                    workflow_id: workflowResult?.workflowId,
                    workflow_name: workflowResult?.workflowName,
                    workflow_provider: workflowResult?.provider,
                    workflow_model: workflowResult?.model,
                    language: result.detectedLanguage,
                    duration: result.duration,
                    processing_time: totalProcessingTime,
                    engine: result.engineUsed,
                    model: modelId
                ))
            }
        } catch {
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Engine/Model Override Resolution

    private struct ResolvedOverride {
        let engineId: String?
        let modelId: String?
    }

    private enum OverrideResolution {
        case use(ResolvedOverride)
        case reject(HTTPResponse)
    }

    /// Resolve per-request `engine` / `model` overrides against the full set of loaded
    /// transcription plugins. Implements the matrix from issue #317:
    ///
    /// - both nil -> use GUI selection
    /// - engine only -> use that engine's default model
    /// - model only -> infer engine by scanning the model catalog across all engines
    /// - both set   -> use as-is
    ///
    /// Also enforces configuration: an unconfigured engine returns 409 by default (to
    /// distinguish "typo" from "needs setup") unless the caller passed `?await_download=1`,
    /// in which case the usual `triggerRestoreModel` retry path is allowed to run.
    @MainActor
    private func resolveEngineModelOverride(
        engine: String?,
        model: String?,
        awaitDownload: Bool
    ) -> OverrideResolution {
        if engine == nil, model == nil {
            return .use(ResolvedOverride(engineId: nil, modelId: nil))
        }

        let engines = PluginManager.shared.transcriptionEngines

        let resolvedEngineId: String?
        if let engine {
            guard let match = engines.first(where: { $0.providerId == engine }) else {
                return .reject(.error(status: 400, message: "Unknown engine '\(engine)'"))
            }
            resolvedEngineId = match.providerId
        } else if let model {
            let matches = engines.filter { engine in
                engine.modelCatalog.contains(where: { $0.id == model })
            }
            if matches.isEmpty {
                return .reject(.error(status: 400, message: "Unknown model '\(model)'"))
            }
            if matches.count > 1 {
                let engineIds = matches.map { $0.providerId }.joined(separator: ", ")
                return .reject(.error(
                    status: 400,
                    message: "Ambiguous model id '\(model)' -- matches engines: \(engineIds). Specify 'engine' too."
                ))
            }
            resolvedEngineId = matches[0].providerId
        } else {
            resolvedEngineId = nil
        }

        if let engineId = resolvedEngineId,
           let model,
           let plugin = engines.first(where: { $0.providerId == engineId }) {
            let ids = Set(plugin.modelCatalog.map { $0.id })
            if !ids.isEmpty, !ids.contains(model) {
                return .reject(.error(
                    status: 400,
                    message: "Model '\(model)' is not offered by engine '\(engineId)'"
                ))
            }
        }

        if let engineId = resolvedEngineId,
           let plugin = engines.first(where: { $0.providerId == engineId }),
           !plugin.isConfigured,
           !awaitDownload {
            return .reject(.error(
                status: 409,
                message: "Engine '\(engineId)' is not configured (missing API key or downloaded weights). Pass ?await_download=1 to wait for restore."
            ))
        }

        return .use(ResolvedOverride(engineId: resolvedEngineId, modelId: model))
    }

    @MainActor
    private func resolveResponseModelId(override: ResolvedOverride, engineUsed: String) -> String? {
        if let modelId = override.modelId { return modelId }
        if let engineId = override.engineId,
           let plugin = PluginManager.shared.transcriptionEngine(for: engineId) {
            return plugin.selectedModelId
        }
        if let plugin = PluginManager.shared.transcriptionEngine(for: engineUsed) {
            return plugin.selectedModelId
        }
        return nil
    }

    private func mergedPrompt(requestPrompt: String?, dictionaryPrompt: String?) -> String? {
        let components = [requestPrompt, dictionaryPrompt]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "\n")
    }

    // MARK: - GET /v1/status

    private func handleStatus(_ request: HTTPRequest) async -> HTTPResponse {
        let providerId = await modelManager.selectedProviderId
        let modelId = await modelManager.selectedModelId
        let isReady = await modelManager.isModelReady
        let supportsStreaming = await modelManager.supportsStreaming
        let supportsTranslation = await modelManager.supportsTranslation

        struct StatusResponse: Encodable {
            let status: String
            let engine: String?
            let model: String?
            let supports_streaming: Bool
            let supports_translation: Bool
        }

        let response = StatusResponse(
            status: isReady ? "ready" : "no_model",
            engine: providerId,
            model: modelId,
            supports_streaming: supportsStreaming,
            supports_translation: supportsTranslation
        )
        return .json(response)
    }

    // MARK: - GET /v1/models

    @MainActor
    private func handleModels(_ request: HTTPRequest) async -> HTTPResponse {
        struct ModelEntry: Encodable {
            let id: String
            let engine: String
            let name: String
            let size_description: String
            let language_count: Int
            let status: String
            let selected: Bool
            let downloaded: Bool?
            let loaded: Bool?
        }

        let selectedProviderId = modelManager.selectedProviderId
        var models: [ModelEntry] = []

        for engine in PluginManager.shared.transcriptionEngines {
            let isSelected = engine.providerId == selectedProviderId
            for model in engine.modelCatalog {
                models.append(ModelEntry(
                    id: model.id,
                    engine: engine.providerId,
                    name: model.displayName,
                    size_description: model.sizeDescription,
                    language_count: model.languageCount,
                    status: engine.isConfigured ? "ready" : "not_configured",
                    selected: isSelected && engine.selectedModelId == model.id,
                    downloaded: model.downloaded,
                    loaded: model.loaded
                ))
            }
        }

        struct ModelsResponse: Encodable { let models: [ModelEntry] }
        return .json(ModelsResponse(models: models))
    }

    // MARK: - GET /v1/history

    private func handleGetHistory(_ request: HTTPRequest) async -> HTTPResponse {
        let query = request.queryParams["q"]
        let limit = min(Int(request.queryParams["limit"] ?? "") ?? 50, 200)
        let offset = max(Int(request.queryParams["offset"] ?? "") ?? 0, 0)

        let historyService = self.historyService
        return await MainActor.run {
            let allRecords: [TranscriptionRecord]
            if let query, !query.isEmpty {
                allRecords = historyService.searchRecords(query: query)
            } else {
                allRecords = historyService.records
            }

            let total = allRecords.count
            let sliceEnd = min(offset + limit, total)
            let sliceStart = min(offset, total)
            let page = Array(allRecords[sliceStart..<sliceEnd])

            struct HistoryEntry: Encodable {
                let id: String
                let text: String
                let raw_text: String
                let timestamp: Date
                let app_name: String?
                let app_bundle_id: String?
                let app_url: String?
                let duration: Double
                let language: String?
                let engine: String
                let model: String?
                let words_count: Int
            }

            struct HistoryResponse: Encodable {
                let entries: [HistoryEntry]
                let total: Int
                let limit: Int
                let offset: Int
            }

            let entries = page.map { record in
                HistoryEntry(
                    id: record.id.uuidString,
                    text: record.finalText,
                    raw_text: record.rawText,
                    timestamp: record.timestamp,
                    app_name: record.appName,
                    app_bundle_id: record.appBundleIdentifier,
                    app_url: record.appURL,
                    duration: record.durationSeconds,
                    language: record.language,
                    engine: record.engineUsed,
                    model: record.modelUsed,
                    words_count: record.wordsCount
                )
            }

            return .json(HistoryResponse(entries: entries, total: total, limit: limit, offset: offset))
        }
    }

    // MARK: - DELETE /v1/history

    private func handleDeleteHistory(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let historyService = self.historyService
        return await MainActor.run {
            guard let record = historyService.records.first(where: { $0.id == uuid }) else {
                return .error(status: 404, message: "History entry not found")
            }

            historyService.deleteRecord(record)
            return .json(["deleted": true])
        }
    }

    // MARK: - /v1/dictionary/terms

    private func handleGetDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DictionaryTermsResponse: Encodable {
            let terms: [String]
            let count: Int
        }

        return await MainActor.run {
            let terms = dictionaryService.enabledTerms()
            return .json(DictionaryTermsResponse(terms: terms, count: terms.count))
        }
    }

    private func handlePutDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DictionaryTermsRequest: Decodable {
            let terms: [String]
            let replace: Bool?
        }

        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: DictionaryTermsRequest
        do {
            payload = try JSONDecoder().decode(DictionaryTermsRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        struct DictionaryTermsResponse: Encodable {
            let terms: [String]
            let count: Int
        }

        return await MainActor.run {
            dictionaryService.setTerms(payload.terms, replaceExisting: payload.replace ?? false)
            let terms = dictionaryService.enabledTerms()
            return .json(DictionaryTermsResponse(terms: terms, count: terms.count))
        }
    }

    private func handleDeleteDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DeleteResponse: Encodable {
            let deleted: Bool
            let count: Int
        }

        return await MainActor.run {
            dictionaryService.removeAllTerms()
            return .json(DeleteResponse(deleted: true, count: 0))
        }
    }

    // MARK: - GET /v1/rules

    private func handleGetRules(_ request: HTTPRequest) async -> HTTPResponse {
        let workflowService = self.workflowService
        return await MainActor.run {
            struct RuleEntry: Encodable {
                let id: String
                let name: String
                let is_enabled: Bool
                let priority: Int
                let bundle_identifiers: [String]
                let url_patterns: [String]
                let input_language: String?
                let language_mode: String
                let language_hints: [String]
                let translation_target_language: String?
            }

            struct RulesResponse: Encodable {
                let rules: [RuleEntry]
                let profiles: [RuleEntry]
            }

            let entries = workflowService.workflows.map { workflow in
                let selection = workflow.inputLanguageSelection
                let legacyInputLanguage: String?
                switch selection {
                case .auto:
                    legacyInputLanguage = "auto"
                case .exact(let code):
                    legacyInputLanguage = code
                case .inheritGlobal, .hints:
                    legacyInputLanguage = nil
                }

                return RuleEntry(
                    id: workflow.id.uuidString,
                    name: workflow.name,
                    is_enabled: workflow.isEnabled,
                    priority: workflow.sortOrder,
                    bundle_identifiers: workflow.trigger?.appBundleIdentifiers ?? [],
                    url_patterns: workflow.trigger?.websitePatterns ?? [],
                    input_language: legacyInputLanguage,
                    language_mode: selection.mode.rawValue,
                    language_hints: selection.selectedCodes,
                    translation_target_language: workflow.translationTargetLanguage
                )
            }

            return .json(RulesResponse(rules: entries, profiles: entries))
        }
    }

    // MARK: - PUT /v1/rules/toggle

    private func handleToggleRule(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let workflowService = self.workflowService
        return await MainActor.run {
            guard let workflow = workflowService.workflows.first(where: { $0.id == uuid }) else {
                return .error(status: 404, message: "Rule not found")
            }

            workflowService.toggleWorkflow(workflow)

            struct ToggleResponse: Encodable {
                let id: String
                let name: String
                let rule_name: String
                let profile_name: String
                let is_enabled: Bool
            }

            return .json(ToggleResponse(
                id: workflow.id.uuidString,
                name: workflow.name,
                rule_name: workflow.name,
                profile_name: workflow.name,
                is_enabled: workflow.isEnabled
            ))
        }
    }

    // MARK: - POST /v1/workflows/process

    private struct WorkflowProcessRequest: Decodable {
        let workflow_id: String?
        let workflow: String?
        let text: String?
        let detected_language: String?
        let provider: String?
        let model: String?
    }

    private struct WorkflowProcessResponse: Encodable {
        let text: String
        let source_text: String
        let workflow_id: String
        let workflow_name: String
        let provider: String?
        let model: String?
        let processing_time: Double

        enum CodingKeys: String, CodingKey {
            case text
            case source_text
            case workflow_id
            case workflow_name
            case provider
            case model
            case processing_time
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(text, forKey: .text)
            try container.encode(source_text, forKey: .source_text)
            try container.encode(workflow_id, forKey: .workflow_id)
            try container.encode(workflow_name, forKey: .workflow_name)
            if let provider {
                try container.encode(provider, forKey: .provider)
            } else {
                try container.encodeNil(forKey: .provider)
            }
            if let model {
                try container.encode(model, forKey: .model)
            } else {
                try container.encodeNil(forKey: .model)
            }
            try container.encode(processing_time, forKey: .processing_time)
        }
    }

    private struct WorkflowProcessOutcome {
        let text: String
        let sourceText: String
        let workflowId: String
        let workflowName: String
        let provider: String?
        let model: String?
        let processingTime: Double
    }

    private enum WorkflowProcessingResult {
        case success(WorkflowProcessOutcome)
        case failure(HTTPResponse)
    }

    private enum WorkflowResolveError: Error {
        case missingSelector
        case multipleSelectors
        case invalidWorkflowId
        case notFound
        case ambiguous
    }

    private struct WorkflowLLMResolution {
        let provider: String?
        let model: String?
    }

    private struct ResolvedLLMProvider {
        let providerName: String
        let supportedModels: [PluginModelInfo]
        let acceptsModelOverride: Bool
    }

    private enum WorkflowLLMOverrideError: Error {
        case unknownProvider
        case unsupportedModel
    }

    private func handleProcessWorkflow(_ request: HTTPRequest) async -> HTTPResponse {
        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: WorkflowProcessRequest
        do {
            payload = try JSONDecoder().decode(WorkflowProcessRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        return await processWorkflowRequest(payload)
    }

    @MainActor
    private func processWorkflowRequest(_ payload: WorkflowProcessRequest) async -> HTTPResponse {
        switch await performWorkflowProcessing(payload) {
        case .success(let outcome):
            return .json(WorkflowProcessResponse(
                text: outcome.text,
                source_text: outcome.sourceText,
                workflow_id: outcome.workflowId,
                workflow_name: outcome.workflowName,
                provider: outcome.provider,
                model: outcome.model,
                processing_time: outcome.processingTime
            ))
        case .failure(let response):
            return response
        }
    }

    @MainActor
    private func performWorkflowProcessing(_ payload: WorkflowProcessRequest) async -> WorkflowProcessingResult {
        guard let sourceText = payload.text,
              !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.error(status: 400, message: "Missing text"))
        }

        let workflow: Workflow
        do {
            workflow = try resolveWorkflow(from: payload)
        } catch WorkflowResolveError.missingSelector {
            return .failure(.error(status: 400, message: "Missing workflow selector"))
        } catch WorkflowResolveError.multipleSelectors {
            return .failure(.error(status: 400, message: "Provide either workflow_id or workflow, not both"))
        } catch WorkflowResolveError.invalidWorkflowId {
            return .failure(.error(status: 400, message: "workflow_id must be a UUID"))
        } catch WorkflowResolveError.ambiguous {
            return .failure(.error(status: 400, message: "Ambiguous workflow selector"))
        } catch WorkflowResolveError.notFound {
            return .failure(.error(status: 404, message: "Workflow not found"))
        } catch {
            return .failure(.error(status: 500, message: "Workflow resolution failed"))
        }

        guard workflow.isEnabled else {
            return .failure(.error(status: 409, message: "Workflow is disabled"))
        }

        guard workflowTextProcessingService.canProcess(
            workflow: workflow,
            detectedLanguage: payload.detected_language
        ) else {
            return .failure(.error(status: 409, message: "Workflow is not processable"))
        }

        let llmResolution: WorkflowLLMResolution
        if workflow.usesAppleTranslate {
            llmResolution = WorkflowLLMResolution(provider: nil, model: nil)
        } else {
            do {
                llmResolution = try resolveLLMOverrides(for: workflow, payload: payload)
            } catch WorkflowLLMOverrideError.unknownProvider {
                return .failure(.error(status: 400, message: "Unknown provider"))
            } catch WorkflowLLMOverrideError.unsupportedModel {
                return .failure(.error(status: 400, message: "Model is not supported by provider"))
            } catch {
                return .failure(.error(status: 500, message: "Workflow override resolution failed"))
            }
        }

        let start = Date()

        do {
            let processedText = try await workflowTextProcessingService.process(
                workflow: workflow,
                text: sourceText,
                detectedLanguage: payload.detected_language,
                providerOverride: llmResolution.provider,
                cloudModelOverride: llmResolution.model
            )

            return .success(WorkflowProcessOutcome(
                text: processedText,
                sourceText: sourceText,
                workflowId: workflow.id.uuidString,
                workflowName: workflow.name,
                provider: llmResolution.provider,
                model: llmResolution.model,
                processingTime: Date().timeIntervalSince(start)
            ))
        } catch let error as LLMError {
            return .failure(.error(status: statusCode(for: error), message: "Workflow processing failed: \(error.localizedDescription)"))
        } catch {
            return .failure(.error(status: 500, message: "Workflow processing failed: \(error.localizedDescription)"))
        }
    }

    @MainActor
    private func resolveWorkflow(from payload: WorkflowProcessRequest) throws -> Workflow {
        let workflowId = cleaned(payload.workflow_id)
        let workflowName = cleaned(payload.workflow)

        if workflowId != nil, workflowName != nil {
            throw WorkflowResolveError.multipleSelectors
        }

        if let workflowId {
            if let uuid = UUID(uuidString: workflowId) {
                guard let workflow = workflowService.workflow(id: uuid) else {
                    throw WorkflowResolveError.notFound
                }
                return workflow
            }

            return try resolveWorkflowByExactName(workflowId)
        }

        guard let workflowName else {
            throw WorkflowResolveError.missingSelector
        }

        return try resolveWorkflowByExactName(workflowName)
    }

    @MainActor
    private func resolveWorkflowByExactName(_ workflowName: String) throws -> Workflow {
        let matches = workflowService.workflows.filter { $0.name == workflowName }
        guard !matches.isEmpty else {
            throw WorkflowResolveError.notFound
        }
        guard matches.count == 1, let workflow = matches.first else {
            throw WorkflowResolveError.ambiguous
        }
        return workflow
    }

    private func statusCode(for error: LLMError) -> Int {
        switch error {
        case .inputTooLong:
            413
        case .noProviderConfigured, .noApiKey, .providerNotReady:
            409
        case .notAvailable:
            503
        case .providerError:
            500
        }
    }

    @MainActor
    private func resolveLLMOverrides(for workflow: Workflow, payload: WorkflowProcessRequest) throws -> WorkflowLLMResolution {
        let requestedProvider = cleaned(payload.provider)
        let requestedModel = cleaned(payload.model)
        let workflowProvider = cleaned(workflowService.llmProviderId(for: workflow))
        let workflowModel = cleaned(workflowService.llmCloudModel(for: workflow))
        let effectiveProvider = requestedProvider ?? workflowProvider
        let effectiveModel = requestedModel ?? workflowModel

        guard effectiveProvider != nil || effectiveModel != nil else {
            return WorkflowLLMResolution(provider: nil, model: nil)
        }

        guard let providerInput = effectiveProvider,
              let provider = resolvedLLMProvider(for: providerInput) else {
            throw WorkflowLLMOverrideError.unknownProvider
        }

        if let effectiveModel {
            guard provider.acceptsModelOverride else {
                throw WorkflowLLMOverrideError.unsupportedModel
            }
            let models = provider.supportedModels
            if !models.isEmpty,
               !models.contains(where: { $0.id == effectiveModel }) {
                throw WorkflowLLMOverrideError.unsupportedModel
            }
        }

        return WorkflowLLMResolution(provider: provider.providerName, model: effectiveModel)
    }

    @MainActor
    private func resolvedLLMProvider(for providerInput: String) -> ResolvedLLMProvider? {
        if providerInput == PromptProcessingService.appleIntelligenceId {
            return ResolvedLLMProvider(
                providerName: providerInput,
                supportedModels: [],
                acceptsModelOverride: false
            )
        }

        for loadedPlugin in PluginManager.shared.loadedPlugins where loadedPlugin.isEnabled {
            guard let provider = loadedPlugin.instance as? any LLMProviderPlugin else { continue }
            if loadedPlugin.manifest.id == providerInput ||
                provider.providerName.caseInsensitiveCompare(providerInput) == .orderedSame {
                return ResolvedLLMProvider(
                    providerName: provider.providerName,
                    supportedModels: provider.supportedModels,
                    acceptsModelOverride: true
                )
            }
        }

        return nil
    }

    private func cleaned(_ string: String?) -> String? {
        let trimmed = string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private func multipartValue(named name: String, in parts: [MultipartPart]) -> String? {
        guard let part = parts.first(where: { $0.name == name }),
              let value = String(data: part.data, encoding: .utf8) else {
            return nil
        }
        return cleaned(value)
    }

    // MARK: - POST /v1/dictation/start

    private func handleStartDictation(_ request: HTTPRequest) async -> HTTPResponse {
        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            guard !dictationViewModel.isRecording else {
                return .error(status: 409, message: "Already recording")
            }

            let id = dictationViewModel.apiStartRecording()
            if let session = dictationViewModel.apiDictationSession(id: id), session.status == .failed {
                return .error(status: 409, message: session.error ?? "Failed to start dictation")
            }

            struct StartResponse: Encodable {
                let id: String
                let status: String
            }
            return .json(StartResponse(id: id.uuidString, status: "recording"))
        }
    }

    // MARK: - POST /v1/dictation/stop

    private func handleStopDictation(_ request: HTTPRequest) async -> HTTPResponse {
        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            guard dictationViewModel.isRecording else {
                return .error(status: 409, message: "Not recording")
            }
            guard let id = dictationViewModel.apiStopRecording() else {
                return .error(status: 500, message: "Missing active dictation session")
            }

            struct StopResponse: Encodable {
                let id: String
                let status: String
            }
            return .json(StopResponse(id: id.uuidString, status: "stopped"))
        }
    }

    // MARK: - GET /v1/dictation/status

    private func handleDictationStatus(_ request: HTTPRequest) async -> HTTPResponse {
        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            struct DictationStatusResponse: Encodable { let is_recording: Bool }
            return .json(DictationStatusResponse(is_recording: dictationViewModel.isRecording))
        }
    }

    // MARK: - GET /v1/dictation/transcription

    private func handleDictationTranscription(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            guard let session = dictationViewModel.apiDictationSession(id: uuid) else {
                return .error(status: 404, message: "Dictation session not found")
            }

            struct DictationTranscriptionPayload: Encodable {
                let text: String
                let raw_text: String
                let timestamp: Date
                let app_name: String?
                let app_bundle_id: String?
                let app_url: String?
                let duration: Double
                let language: String?
                let engine: String
                let model: String?
                let words_count: Int
            }

            struct DictationTranscriptionResponse: Encodable {
                let id: String
                let status: String
                let transcription: DictationTranscriptionPayload?
                let error: String?
            }

            let transcription = session.transcription.map {
                DictationTranscriptionPayload(
                    text: $0.text,
                    raw_text: $0.rawText,
                    timestamp: $0.timestamp,
                    app_name: $0.appName,
                    app_bundle_id: $0.appBundleIdentifier,
                    app_url: $0.appURL,
                    duration: $0.duration,
                    language: $0.language,
                    engine: $0.engine,
                    model: $0.model,
                    words_count: $0.wordsCount
                )
            }

            return .json(DictationTranscriptionResponse(
                id: session.id.uuidString,
                status: session.status.rawValue,
                transcription: transcription,
                error: session.error
            ))
        }
    }

    // MARK: - Helpers

    private func extractBoundary(from contentType: String) -> String? {
        for part in contentType.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var boundary = String(trimmed.dropFirst("boundary=".count))
                if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") {
                    boundary = String(boundary.dropFirst().dropLast())
                }
                return boundary
            }
        }
        return nil
    }

    private func extensionFromMIME(_ mime: String) -> String {
        let lower = mime.lowercased().trimmingCharacters(in: .whitespaces)
        if lower.contains("wav") || lower.contains("wave") { return "wav" }
        if lower.contains("mp3") || lower.contains("mpeg") { return "mp3" }
        if lower.contains("m4a") || lower.contains("mp4") { return "m4a" }
        if lower.contains("flac") { return "flac" }
        if lower.contains("ogg") { return "ogg" }
        if lower.contains("aac") { return "aac" }
        return "wav"
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
