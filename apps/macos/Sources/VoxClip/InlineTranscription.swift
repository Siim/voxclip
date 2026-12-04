import Foundation
import Observation
import VoxClipCore
import VoxClipMedia

/// The transcript buffer owns the choice, download and run. A paid engine never inherits an automatic continuation.
@MainActor @Observable final class InlineTranscription {
    enum Phase: Equatable { case hidden, choosing, running, folded }
    var phase = Phase.hidden
    var engine = "apple"
    var language = "en"
    var modelID = ""
    var remember = true
    var speakers = "off"
    var keyterms = ""
    var key = ""
    var hasKey = false
    var savingKey = false
    var error: String?
    var readiness: Readiness?
    var appleDraftAvailability: ClaudeTranscriptionChoice.Apple?
    var claudeConfirmationEngine: TranscriptEngine?
    var selectedModel: ModelDescriptor?
    var again = false
    var againConfirmed = false
    var installing: ModelDescriptor?
    var systemDownloading = false
    var lastDownload: ModelDownloadProgress?
    var downloadFailed = false
    var downloadCancelled = false
    var uploadStarted = false
    var progress: TranscriptionProgress?
    var downloadBegan: Date?
    var runStage = 0
    var cancelledNote: String?
    var keyGuard = PaidSendKeyGuard()
    var rate: Double?
    /// Flat USD per audio hour that key terms add; transcription-models.json `keytermsSurchargePerAudioHour`.
    var keytermsSurchargePerHour = 0.0
    var spendToday = 0.0
    var spendUncertain = false
    var pendingCost: Double?
    var completion: String?
    var completedAt: Date?
    var pendingAlignment: (project: Project, retry: TranscriptionAlignmentRetry)?
    @ObservationIgnored var revision = 0
    @ObservationIgnored var activeRun: ApprovedRun?
    @ObservationIgnored private var downloadRevision = 0
    @ObservationIgnored private var downloadBaseline: Project?
    @ObservationIgnored var choiceTask: Task<Void, Never>?
    @ObservationIgnored var installTask: Task<Void, Never>?
    @ObservationIgnored private var begun = false
    /// The run under way started by itself as the video was imported; Find Clips may follow it (`findClipsIfFree`).
    @ObservationIgnored var startedOnImport = false
    @ObservationIgnored unowned let model: EditorModel
    @ObservationIgnored var scribeSession: URLSession?
    #if DEBUG
    @ObservationIgnored var readinessOverride: ((TranscriptionPlan) async -> Readiness)?
    @ObservationIgnored var runOverride: ((TranscriptionPlan) async throws -> Transcript)?
    @ObservationIgnored var runOverrideUsesAudio = false
    @ObservationIgnored var requestRunOverride: ((ApprovedRun) async throws -> TranscriptionResult)?
    @ObservationIgnored var leaseOverride: ((String) async -> CacheKeyLease)?
    @ObservationIgnored var runErrorOverride: ((any Error) async -> String)?
    #endif

    init(model: EditorModel) { self.model = model }
    var paid: Bool { engine == "elevenlabs" }
    var confirmsClaudeTranscript: Bool { model.claudeModeWaitsForTranscript && !again && model.project.transcript == nil }

    var claudeTranscriptionChoice: ClaudeTranscriptionChoice {
        let preferred = model.app.string("transcription.engineMode", fallback: "local")
        let takingChoice = confirmsClaudeTranscript && phase != .hidden
        let spoken = takingChoice ? language : model.app.string("transcription.language", fallback: "auto")
        let availability = appleDraftAvailability ?? (spoken == "auto" ? .unavailable : .unknown)
        let mode: String
        if takingChoice, preferred != "ask" { mode = engine }
        else if let claudeConfirmationEngine { mode = claudeConfirmationEngine == .elevenlabs ? "elevenlabs" : "local" }
        else { mode = preferred }
        return ClaudeTranscriptionChoice(mode: mode, apple: availability)
    }
    var isVisible: Bool { phase != .hidden || cancelledNote != nil || spotNotice != nil || (spotRunActive && model.progress != nil) }
    var spotRunActive = false
    var spotNotice: String?
    var isRunning: Bool { phase == .running || spotRunActive }
    var retryingAlignment: Bool { isRunning && pendingAlignment != nil }
    var alignmentRetryCopy: String { "Retry aligns the saved words on this computer. Nothing is uploaded or billed." }
    var isDownloading: Bool { installing != nil || systemDownloading }
    var terms: [String] { keyterms.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var estimate: Double? {
        guard let rate else { return nil }
        let editor: EditorModel = model
        let duration: Double = editor.sourceDuration
        let secondsPerHour: Double = 3_600
        let hours: Double = duration / secondsPerHour
        let surcharge: Double = terms.isEmpty ? 0 : keytermsSurchargePerHour
        let hourly: Double = rate + surcharge
        return hours * hourly
    }
    static func money(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "unavailable" }
        if value > 0 && value < 0.01 { return "< $0.01" }
        let scale = value > 0 ? pow(10, 1 - floor(log10(value))) : 1
        return String(format: "$%.2f", (value * scale).rounded() / scale)
    }
    var price: String { estimate.map { $0 < 0.01 ? Self.money($0) : "≈ " + Self.money($0) } ?? "Price unavailable" }
    var title: String { again ? "Transcribe this video again" : "Transcribe this video" }
    var warning: String { AppDelegate.retranscriptionWarning(for: model.project) }
    var cancelTitle: String { again ? "Cancel" : "Not now" }
    var needsDownload: Bool { if case .needsModels = readiness { return true }; if case .needsSystemAssets = readiness { return true }; return false }
    /// Apple Speech gave no locale answer in time: not ready, never unsupported. Retry asks again; Whisper and ElevenLabs stay choosable.
    var speechDidNotAnswer: Bool { readiness == .unavailable(reason: AppleSpeechTranscriber.noAnswerReason) }
    var mediaReady: Bool {
        model.capabilities.writable && model.mediaUsable && (model.mediaChecked || model.document.demo)
            && model.sourceDuration.isFinite && model.sourceDuration > 0
    }
    var canStart: Bool {
        if let pendingAlignment { return mediaReady && phase == .choosing && pendingAlignment.project == model.project }
        guard mediaReady, phase == .choosing, readiness != nil, !savingKey else { return false }
        if paid { return hasKey && estimate != nil }
        return readiness == .ready || needsDownload || speechDidNotAnswer
    }
    var primaryTitle: String {
        if pendingAlignment != nil { return "Retry" }
        if speechDidNotAnswer { return "Retry" }
        if again && !againConfirmed { return "Transcribe Again" + (paid ? " · " + price : "") }
        if paid {
            let title = model.recordingTranscriptRecipient == nil ? "Upload and Transcribe" : "Transcribe with ElevenLabs"
            return (error == nil ? title : "Retry") + " · " + price
        }
        if downloadFailed || downloadCancelled || error != nil { return "Retry" }
        return needsDownload ? "Download and Transcribe" : "Transcribe"
    }
    var cancelCopy: String {
        if retryingAlignment { return "Nothing is uploaded or billed for this retry." }
        let evidence = activeRun?.evidence.snapshot
        let uploaded = evidence.map { $0.uploadStarted && !$0.fromCache } ?? uploadStarted
        return uploaded ? "If you cancel now, ElevenLabs may still bill audio it already received." : "Nothing has been sent yet. Cancel now and nothing is billed."
    }
    var sendLine: String {
        if let error { return error }
        if paid { return "Uploads this video's audio to ElevenLabs with your key." }
        if isDownloading { return "Transcription starts by itself when the download finishes: on this Mac, in \(languageName)." }
        if needsDownload { return "Downloads \(selectedModel?.displayName ?? "Apple's \(languageName) speech model") once, then transcribes on this Mac." }
        return "Transcribes on this Mac. Nothing leaves this Mac."
    }
    var languageName: String { language == "auto" ? "the detected language" : Locale.current.localizedString(forLanguageCode: language) ?? language }
    var sendDetail: String {
        if paid {
            let duration = "\(durationLabel(model.sourceDuration)) of sound, no video frames."
            return duration + (model.app.bool("transcription.cloudConsent.elevenlabs") ? "" : " ElevenLabs stores it under its terms and may use it to improve its services unless you opt out in your ElevenLabs account. Asked once.")
        }
        if isDownloading { return "Change the language or engine now and that is what runs." }
        if needsDownload, let selectedModel { return Self.publisherTerms(selectedModel) }
        if case .unsupportedLanguage = readiness { return "Choose another language or engine." }
        return "Free. Nothing leaves this Mac."
    }
    static func publisherTerms(_ item: ModelDescriptor) -> String {
        "This model is published by \(item.publisher), not by VoxClip. It downloads from the publisher (\(ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file))) and runs on this Mac. Licence: \(item.license). By downloading you accept the publisher's terms."
    }
    var keptDownloadCopy: String? {
        guard !paid, downloadFailed || downloadCancelled, let lastDownload, selectedModel?.id == lastDownload.modelID else { return nil }
        let received = ByteCountFormatter.string(fromByteCount: lastDownload.receivedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: lastDownload.totalBytes, countStyle: .file)
        return "\(received) of \(total) kept. Retry continues from there."
    }
    var downloadProgress: ModelDownloadProgress? {
        guard let installing, model.app.modelLibrary.progress?.modelID == installing.id else { return nil }
        return model.app.modelLibrary.progress
    }
    var overallFraction: Double? {
        guard let progress, let fraction = progress.fraction else { return nil }
        switch progress.stage {
        case .preparing: return nil
        case .uploading: return 0.1 + 0.4 * fraction
        case .transcribing: return paid ? 0.5 + 0.45 * fraction : 0.1 + 0.85 * fraction
        case .aligning: return 0.95 + 0.05 * fraction
        }
    }
    var downloadRemaining: String? {
        guard let progress = downloadProgress, progress.receivedBytes > 0, let began = downloadBegan else { return nil }
        let elapsed = Date().timeIntervalSince(began)
        guard elapsed > 2 else { return nil }
        let seconds = Double(max(0, progress.totalBytes - progress.receivedBytes)) * elapsed / Double(progress.receivedBytes)
        return seconds > 60 ? "about \(Int(ceil(seconds / 60))) min left" : "less than a minute left"
    }
    var billingText: String? {
        if let pendingCost { return "ElevenLabs \(Self.money(spendToday)) today · \(pendingCost < 0.01 ? Self.money(pendingCost) : "≈ " + Self.money(pendingCost)) pending" }
        guard spendToday > 0 else { return nil }
        return "ElevenLabs \(spendUncertain ? "up to " : "")\(Self.money(spendToday)) today"
    }

    /// Automatic import is allowed only for a ready free engine, with a known language (or local detection).
    func openOnImport() async {
        guard !begun, !model.transcribed, mediaReady, !model.document.demo else { return }
        begun = true
        // A newly opened video: in Claude mode, Claude makes its clips once it is transcribed (design.md §6.6).
        model.armClaudeMode()
        await open(automatic: true)
    }
    func changeOptions() async {
        guard !isRunning else { return }
        pendingAlignment = nil
        await open(again: again)
    }
    func open(automatic: Bool = false, again: Bool = false, onThisMac: Bool = false) async {
        guard !isRunning else { return }
        spotNotice = nil
        if pendingAlignment?.project == model.project {
            phase = .choosing; cancelledNote = nil
            return
        }
        pendingAlignment = nil
        startedOnImport = false
        if model.recordingTranscriptRecipient != nil { remember = false }
        revision += 1
        let request = revision
        downloadBaseline = nil
        self.again = again; againConfirmed = false; cancelledNote = nil; completion = nil
        error = nil; downloadFailed = false; downloadCancelled = false
        readiness = nil; key = ""; savingKey = false; uploadStarted = false; progress = nil; keyGuard.reset()
        language = model.project.transcript?.language ?? model.app.string("transcription.language", fallback: "auto")
        let preferred = onThisMac ? "local" : model.app.string("transcription.engineMode", fallback: "local")
        // Settings' “On this Mac” routes English to Apple's installed engine; a Whisper choice in this block stays explicit.
        engine = preferred == "elevenlabs" ? "elevenlabs" : preferred == "apple" || (preferred == "local" && language == "en") ? "apple" : "local"
        if confirmsClaudeTranscript {
            engine = ClaudeTranscriptionChoice(mode: preferred, apple: .unknown).confirmation == .elevenlabs ? "elevenlabs" : "local"
        }
        appleDraftAvailability = nil
        claudeConfirmationEngine = nil
        modelID = ""
        phase = .choosing
        await loadPriceAndKey(request: request)
        guard request == revision, !Task.isCancelled else { return }
        await refreshChoice()
        guard request == revision, !Task.isCancelled else { return }
        if automatic && preferred != "ask" && !again && !paid && readiness == .ready && (language != "auto" || engine == "local") {
            startApprovedRun()
            startedOnImport = activeRun != nil && model.recordingTranscriptRecipient == nil
        }
    }
    func startLocalForRecordingFolder() async -> Bool {
        guard !isRunning, mediaReady, !model.transcribed else { return false }
        revision += 1
        phase = .choosing
        engine = "local"
        language = model.app.string("transcription.language", fallback: "auto")
        await refreshChoice()
        guard !Task.isCancelled, readiness == .ready, !paid else { return false }
        startApprovedRun()
        return activeRun != nil
    }
    private func loadPriceAndKey(request: Int) async {
        let available = await model.app.providerKeyStore.hasKey(for: "elevenlabs")
        guard request == revision, !Task.isCancelled else { return }
        hasKey = available
        struct Catalog: Decodable {
            struct Engine: Decodable { struct Pricing: Decodable { let perAudioHour: Double; let keytermsSurchargePerAudioHour: Double }; let id: String; let pricing: Pricing? }
            let engines: [Engine]
        }
        if let url = model.app.shared?.root.appendingPathComponent("catalog/transcription-models.json"),
           let data = try? Data(contentsOf: url), let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
           let pricing = catalog.engines.first(where: { $0.id == "elevenlabs" })?.pricing,
           pricing.perAudioHour.isFinite, pricing.perAudioHour >= 0,
           pricing.keytermsSurchargePerAudioHour.isFinite, pricing.keytermsSurchargePerAudioHour >= 0 {
            rate = pricing.perAudioHour; keytermsSurchargePerHour = pricing.keytermsSurchargePerAudioHour
        }
        let total = await model.app.transcriptionSpend.total()
        guard request == revision, !Task.isCancelled else { return }
        spendToday = total.amount; spendUncertain = total.uncertain
    }
    func choicesChanged() {
        guard !isRunning, pendingAlignment == nil else { return }
        revision += 1
        appleDraftAvailability = nil
        error = nil; cancelledNote = nil; readiness = nil; savingKey = false; key = ""; keyGuard.reset()
        choiceTask?.cancel()
        choiceTask = Task { [weak self, model] in await self?.refreshChoice(); _ = model }
    }
    func refreshChoice() async {
        let request = revision
        let selection = [engine, language, modelID]
        do {
            let selected: ModelDescriptor?
            if modelID.isEmpty { selected = try await model.app.modelLibrary.localModel(language: language) }
            else { selected = model.app.modelLibrary.models.first { $0.id == modelID } }
            guard request == revision, !Task.isCancelled, selection == [engine, language, modelID], phase == .choosing else { return }
            selectedModel = selected
            let adapter = await adapter()
            let plan = makePlan()
            let status = await status(for: plan, using: adapter)
            guard request == revision, !Task.isCancelled, selection == [engine, language, modelID], phase == .choosing else { return }
            readiness = status
            if case .needsKey = status { hasKey = false }
            if case .unsupportedLanguage = status { error = language == "auto" ? "Which language is spoken?" : "\(engine == "apple" ? "Apple Speech" : "Whisper") can't transcribe \(languageName)." }
            if case .unavailable(let reason) = status {
                error = reason == AppleSpeechTranscriber.noAnswerReason ? reason : "Transcription is not available in this build. Your video and edits are still here."
            }
            keyGuard.reset()
        } catch {
            let message = await model.app.safeError(error, context: .transcribe)
            guard request == revision, !Task.isCancelled, selection == [engine, language, modelID], phase == .choosing else { return }
            self.error = message
        }
    }

    func status(for plan: TranscriptionPlan, using engine: any Transcriber) async -> Readiness {
        #if DEBUG
        if let readinessOverride { return await readinessOverride(plan) }
        #endif
        return await engine.readiness(for: plan)
    }
    func makePlan() -> TranscriptionPlan {
        TranscriptionPlan(engine: paid ? .elevenlabs : engine == "apple" ? .appleSpeech : .whispercpp,
            model: paid ? ElevenLabsScribe.modelID : engine == "local" ? selectedModel?.id : nil, language: language == "auto" ? .auto : .forced(language),
            options: TranscriptionOptions(diarize: speakers != "off", numSpeakers: Int(speakers), keyterms: terms))
    }
    func adapter(for plan: TranscriptionPlan? = nil) async -> any Transcriber {
        switch (plan ?? makePlan()).engine {
        case .appleSpeech: return AppleSpeechTranscriber(locations: model.app.locations)
        case .elevenlabs:
            if let scribeSession, let shared = model.app.shared {
                return await ElevenLabsTranscriber(keys: model.app.secrets, settings: model.app.settings, session: scribeSession, catalog: BundledModelCatalog(shared: shared), logger: model.app.log)
            }
            return await ElevenLabsTranscriber(keys: model.app.secrets, settings: model.app.settings, logger: model.app.log)
        case .whispercpp:
            if let shared = model.app.shared {
                return WhisperCppTranscriber(catalog: BundledModelCatalog(shared: shared), locations: model.app.locations, logger: model.app.log)
            }
            return WhisperCppTranscriber(logger: model.app.log)
        }
    }
    func saveKey() async {
        guard !savingKey, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let request = revision
        savingKey = true
        defer { if request == revision { savingKey = false } }
        do {
            try await model.app.saveProviderKey(key, for: "elevenlabs")
            guard request == revision, !Task.isCancelled else { return }
            key = ""; hasKey = true; error = nil
            await refreshChoice()
            if request == revision, !Task.isCancelled { keyGuard.reset() }
        } catch {
            guard request == revision, !Task.isCancelled else { return }
            self.error = "Couldn't save the key. Try saving it again."
        }
    }
    func pressReturn(timestamp: TimeInterval, now: TimeInterval, repeatKey: Bool, command: Bool, focusedPrimary: Bool = false) {
        // f25 is destructive: neither a default Return nor ⌘Return is its confirmation.
        guard !repeatKey else { return }
        if pendingAlignment != nil {
            if focusedPrimary || command { activate() }
            return
        }
        if again {
            guard focusedPrimary, !command else { return }
        }
        guard !paid || keyGuard.accepts(timestamp: timestamp, now: now, isRepeat: repeatKey, command: command) else { return }
        activate()
    }
    /// The click is approval. Saving a key, consent already on disk and download completion never reach a paid send.
    func activate() {
        guard canStart else { return }
        if pendingAlignment != nil { startApprovedRun(); return }
        if speechDidNotAnswer { choicesChanged(); return }
        guard terms.count <= 100, !terms.contains(where: { $0.count > 50 }) else { error = "Use at most 100 keyterms, each up to 50 characters."; return }
        downloadBaseline = !paid && needsDownload ? model.project : nil
        if again && !againConfirmed {
            againConfirmed = true
        }
        if paid {
            model.app.set("transcription.cloudConsent.elevenlabs", .bool(true))
            startApprovedRun(paidApproval: true)
        } else if needsDownload { download() }
        else if readiness == .ready { startApprovedRun() }
    }
    func download() {
        guard !isDownloading else { return }
        error = nil; downloadFailed = false; downloadCancelled = false
        downloadRevision += 1
        downloadBegan = Date()
        let request = downloadRevision
        if engine == "apple" {
            systemDownloading = true
            installTask = Task { [weak self, model] in
                guard let self else { return }
                await model.app.appleSpeechAssets.check(language)
                model.app.appleSpeechAssets.download()
                await model.app.appleSpeechAssets.task?.value
                guard request == downloadRevision, !Task.isCancelled else { return }
                await finishedDownload(installed: model.app.appleSpeechAssets.state == .installed, failure: model.app.appleSpeechAssets.error)
            }
            return
        }
        guard let item = selectedModel else { return }
        installing = item
        installTask = Task { [weak self, model] in
            guard let self else { return }
            let installed = await model.app.modelLibrary.install(item, publisherTermsAccepted: true)
            guard request == downloadRevision, !Task.isCancelled else { return }
            await finishedDownload(installed: installed, failure: model.app.modelLibrary.error)
        }
    }
    func finishedDownload(installed: Bool, failure: String?) async {
        let request = revision
        lastDownload = model.app.modelLibrary.lastProgress ?? lastDownload
        installing = nil; systemDownloading = false; installTask = nil
        guard phase == .choosing else { return }
        if !installed {
            downloadBaseline = nil
            downloadFailed = true
            let message = failure ?? "Download cancelled."
            // A background local download must not reword an ElevenLabs upload as a paid Retry.
            if !paid { error = message }
            model.announce(message)
            return
        }
        await refreshChoice()
        guard request == revision, !Task.isCancelled, phase == .choosing else { return }
        // Use the current choice, even if language/model changed while downloading. Paid always waits for its own click.
        if !paid, readiness == .ready, !again || againConfirmed {
            model.announce("Download finished. Transcribing on this Mac.")
            startApprovedRun()
        }
    }
    func cancelDownload() {
        downloadBaseline = nil
        downloadRevision += 1
        lastDownload = downloadProgress ?? model.app.modelLibrary.lastProgress ?? lastDownload
        installTask?.cancel(); installTask = nil
        if let installing { model.app.modelLibrary.cancelTranscriptionDownload(modelID: installing.id) }
        if systemDownloading { model.app.appleSpeechAssets.task?.cancel() }
        installing = nil; systemDownloading = false
        downloadCancelled = true; error = "Download cancelled."
    }
    func notNow() {
        if isRunning { cancel(); return }
        if isDownloading { cancelDownload() }
        downloadBaseline = nil
        revision += 1; choiceTask?.cancel(); phase = again ? .hidden : .folded
        key = ""; model.wantsTranscriptFocus = true
        _ = focusTranscript(in: model.window)
    }
    func cancel() {
        guard isRunning else { notNow(); return }
        activeRun?.cancelled = true
        activeRun?.watch?.cancel()
        model.workTask?.cancel()
    }
    func close() {
        downloadBaseline = nil
        spotNotice = nil
        pendingAlignment = nil
        activeRun?.cancelled = true
        if let activeRun { settleRewrite(activeRun, restore: false) }
        activeRun?.watch?.cancel(); activeRun = nil
        revision += 1; choiceTask?.cancel(); installTask?.cancel(); model.workTask?.cancel()
        if let installing { model.app.modelLibrary.cancelTranscriptionDownload(modelID: installing.id) }
        if systemDownloading { model.app.appleSpeechAssets.task?.cancel() }
        installing = nil; systemDownloading = false; phase = .hidden; key = ""; savingKey = false
        cancelledNote = nil; completion = nil; completedAt = nil; error = nil; readiness = nil
        progress = nil; uploadStarted = false; runStage = 0; hasKey = false
        pendingCost = nil; model.progress = nil; model.progressFraction = nil; model.progressStage = nil
    }
    func startApprovedRun(paidApproval: Bool = false) {
        let retry = pendingAlignment?.retry
        guard mediaReady, phase == .choosing, !isRunning, !paid || paidApproval || retry != nil,
              retry == nil || canStart, !confirmsClaudeTranscript || engine != "apple" else { return }
        let turn = revision, currentProject = model.project
        if model.openRewrite?.hasUnusedPaidWork == true {
            guard model.closeRewrite(returnFocus: false, onDiscard: { [weak self] in
                guard let self, revision == turn, model.project == currentProject else { return }
                startApprovedRun(paidApproval: paidApproval)
            }) else { return }
        }
        let plan = makePlan(), cost = paid && retry == nil ? estimate : nil
        if confirmsClaudeTranscript { claudeConfirmationEngine = plan.engine }
        let baseline = pendingAlignment?.project ?? downloadBaseline ?? model.project
        downloadBaseline = nil
        if remember && retry == nil { model.app.set("transcription.language", .string(language)) }
        model.findTask?.cancel(); model.sendConfirmation.cancel()
        phase = .running; error = nil; cancelledNote = nil; progress = nil; uploadStarted = false; runStage = 0; pendingCost = cost
        revision += 1
        let request = ApprovedRun(revision: revision, project: baseline, plan: plan, cost: cost, alignmentRetry: retry)
        model.cancelRewriteOpen()
        if let rewrite = model.openRewrite {
            rewrite.sending?.cancel(); rewrite.actionTask?.cancel(); rewrite.takesTask?.cancel()
            request.suspendedRewrite = (rewrite, model.proposal)
            model.openRewrite = nil; model.proposal = nil
        }
        activeRun = request
        model.workTask = Task { [weak self, model] in
            guard let self else { return }
            await performRun(request)
            _ = model // Hold the owner until its canceled run has unwound.
        }
    }
}
