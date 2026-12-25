import SwiftUI
import Observation
import OSLog
import VoxClipCore
import VoxClipMedia

struct ProviderChoice: Decodable, Identifiable, Sendable {
    struct Auth: Decodable, Sendable { let keyAccount: String?; let keyHint: String? }
    struct Model: Decodable, Identifiable, Sendable { let id: String; let name: String; let tier: String? }
    struct CLI: Decodable, Sendable { let executable: String; let signInHint: String; let installHint: String }
    /// The catalog's `effort.values`; absent or null for a connector that ignores effort.
    struct EffortLevels: Decodable, Sendable { let values: [String] }
    let id: String
    let label: String
    let group: String
    let privacy: String
    let enabled: Bool?
    let platforms: [String]
    let auth: Auth?
    let cli: CLI?
    let defaultModel: String?
    let baseUrl: String?
    let models: [Model]
    let effort: EffortLevels?
}

struct ProviderCatalogue: Decodable { let connectors: [ProviderChoice] }
protocol ProviderKeyStore: Sendable {
    func hasKey(for provider: String) async -> Bool
    func save(_ value: String, for provider: String) async throws
}
extension SecretStore: ProviderKeyStore {}
enum ConnectorConsentAction { case findClips, rewrite, test, pickCaptions, askClaude }
extension ProviderChoice {
    /// The effort AI decisions send on this connector (ai.md §2.1): Claude Code and Anthropic "extra high", OpenAI,
    /// Gemini and the Codex default "high"; nil for xAI, local servers and Apple, which ignore effort.
    var decisionEffort: Effort? { Effort.resolved(.decision, supported: effort?.values ?? []) }
    /// "AI decisions use extra high effort." for Settings; nil when the connector ignores effort.
    var decisionEffortNote: String? { decisionEffort.map { "AI decisions use \($0.label) effort." } }
    func detectedBillingMethod(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let method = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: ".", with: "_")
        if ["api_key", "apikey"].contains(method) { return "api_key" }
        let plans = id == "claude-code" ? ["plan", "claude_ai", "claudeai", "oauth", "oauth_token"] : ["plan", "chatgpt"]
        return plans.contains(method) ? "plan" : nil
    }
    func consentCopy(action: ConnectorConsentAction, wordCount: Int, authMethod: String? = nil, serverHost: String? = nil) -> String {
        if let name = cliName {
            let vendor = pricingName
            let plan = id == "claude-code" ? "Claude" : "ChatGPT"
            let subject = action == .rewrite ? "These words are sent" : action == .test ? "A short test request is sent" : action == .pickCaptions ? "These clips' words are sent" : action == .askClaude ? "Your request and these words are sent" : "The transcript is sent"
            guard let key = detectedBillingMethod(authMethod) else { return "" }
            let billing: String
            if key == "api_key" { billing = "and billed to the API key \(name) is signed in with." }
            else { billing = "and \(action == .rewrite || action == .pickCaptions || action == .askClaude ? "count" : "counts") toward your \(plan) plan's usage." }
            return "VoxClip will run your installed \(name) with your own sign-in. \(subject) to \(vendor) \(billing)"
        }
        if action == .askClaude { return "Ask Claude sends your request and these \(wordCount) words, with what is detected on screen (no audio or video), to \(serverHost.map { "the \(label) server at \($0)" } ?? "\(label) using your API key")." }
        if action == .pickCaptions { return "Pick styles sends the words of these clips (\(wordCount) words, no audio or video) to \(serverHost.map { "the \(label) server at \($0)" } ?? "\(label) using your API key")." }
        if let serverHost {
            if action == .rewrite { return "Rewrite sends these \(wordCount) words (no audio or video) to the \(label) server at \(serverHost)." }
            if action == .test { return "Test sends a short test request to the \(label) server at \(serverHost). Nothing from your projects is sent." }
            return "Find clips sends this project's transcript (\(wordCount) words, no audio or video) to the \(label) server at \(serverHost)."
        }
        if action == .rewrite { return "Rewrite sends these \(wordCount) words (no audio or video) to \(label) using your API key." }
        if action == .test { return "Test sends a short test request to \(label) using your API key. Nothing from your projects is sent." }
        return "Find clips sends this project's transcript (\(wordCount) words, no audio or video) to \(label) using your API key."
    }
}

@MainActor @Observable public final class AppModel {
    @ObservationIgnored private var llmLeases: [String: ProjectLlmRuns] = [:]
    func projectLlmRuns(_ id: String) -> ProjectLlmRuns {
        if let runs = llmLeases[id] { return runs }
        let runs = ProjectLlmRuns()
        llmLeases[id] = runs
        return runs
    }
    /// The app's own model. Outside harness sessions a development build reads unset Voice Lab settings as on (voice-lab §5).
    static let sharedModel = AppModel(developmentDefaults: !isTestSession)
    nonisolated static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    public var startupError: VoxClipError?
    let monthlySpend = MonthlySpend()
    @ObservationIgnored lazy var harnessSignIn = HarnessSignIn(app: self)
    let settingsSendConfirmation = ConnectorConfirmation()
    @ObservationIgnored lazy var transcriptionSpend = TranscriptionSpend(locations: locations)
    var notice: String?
    var settingErrors: [String: String] = [:]
    var settings = SettingsDocument() {
        didSet {
            if oldValue.values[ProjectGroups.key] != settings.values[ProjectGroups.key],
               let notice = shell.groupNotice, notice.after != projectGroups { shell.clearGroupNotice() }
        }
    }
    var providers: [ProviderChoice] = []
    var styles: [CaptionStyle] = []
    var recent: [URL] = []
    /// Rewrite's recent instructions per project ID, most recent first (`rewriteSuggestions(for:)`). In memory only.
    var rewriteRecents: [String: [String]] = [:]
    func lastOpenedAt(for url: URL) -> Date? {
        RecentOpenHistory(settings.values[RecentOpenHistory.settingsKey]).openedAt(for: url.path)
    }
    func noteRecent(_ url: URL, opened: Bool = false, at date: Date = .now) {
        if !Self.isTestSession { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        recent.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        recent.insert(url, at: 0)
        recent = Array(recent.prefix(20))
        guard opened else { return }
        var history = RecentOpenHistory(settings.values[RecentOpenHistory.settingsKey])
        history.record(path: url.path, at: date)
        set(RecentOpenHistory.settingsKey, history.encoded())
    }
    func forgetRecentOpenedAt(_ url: URL) {
        var history = RecentOpenHistory(settings.values[RecentOpenHistory.settingsKey])
        history.remove(path: url.path)
        set(RecentOpenHistory.settingsKey, history.encoded())
    }

    func saveShelf(_ changes: [String: JSONValue], recent ordered: [URL]) async throws {
        settingsTask?.cancel()
        await settingsTask?.value
        let original = settings.values
        let oldRecent = recent
        var proposed = settings
        proposed.values.merge(changes) { _, value in value }
        try proposed.validate()
        try await settingsStore.save(proposed)
        try await settingsStore.flush()
        guard oldRecent == recent, changes.keys.allSatisfy({ settings.values[$0] == original[$0] }) else {
            try await settingsStore.save(settings)
            throw CancellationError()
        }
        settings.values.merge(changes) { _, value in value }
        if recent != ordered {
            recent = ordered
            if !Self.isTestSession {
                NSDocumentController.shared.clearRecentDocuments(nil)
                for url in recent.reversed() { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
            }
        }
        recentProjects.shelfExtras = []
        recentProjects.refresh(recent)
    }
    /// A recent project's name for File > Open Recent (design §2): the open project's
    /// title, else the title read from its file, else the file name.
    func recentTitle(_ url: URL) -> String {
        if let open = shell.document?.fileURL, open.standardizedFileURL == url.standardizedFileURL { return shell.projectTitle }
        return recentProjects.items[url]?.title ?? url.deletingPathExtension().lastPathComponent
    }
    func moveRecent(from oldURL: URL, to newURL: URL, at date: Date = .now) {
        recent.removeAll { $0.standardizedFileURL == oldURL.standardizedFileURL || $0.standardizedFileURL == newURL.standardizedFileURL }
        recent.insert(newURL, at: 0)
        var history = RecentOpenHistory(settings.values[RecentOpenHistory.settingsKey])
        history.move(from: oldURL.path, to: newURL.path, at: date)
        set(RecentOpenHistory.settingsKey, history.encoded())
        if !Self.isTestSession {
            NSDocumentController.shared.clearRecentDocuments(nil)
            for url in recent.reversed() { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        }
    }
    var update: UpdateRelease?
    var showTour = false
    let fileRouter = FileOpenRouter()
    /// The one main window's state (ADR-R29).
    @ObservationIgnored lazy var shell = WorkspaceShell(app: self)
    @ObservationIgnored lazy var recentProjects = RecentProjects(app: self)
    /// The bundled caption resources that VoxClipCore's caption cards read (design §5.4.2).
    @ObservationIgnored lazy var captionResources: CaptionResources? = shared.flatMap { try? CaptionResources.load(shared: $0) }
    /// The style a project's caption cards use (design §5.4.2): its own, or with captions
    /// off `captions.defaultStyleId`, or Highlight when that is off too.
    func cardStyle(for project: Project) -> CaptionStyle? {
        Self.cardStyle(project.captions.styleId, default: string("captions.defaultStyleId", fallback: "vox-highlight"), in: styles)
    }
    nonisolated static func cardStyle(_ id: String, default fallback: String, in styles: [CaptionStyle]) -> CaptionStyle? {
        [id, fallback, "vox-highlight"].lazy.compactMap { id in styles.first { $0.id == id } }.first
    }
    /// Each caption style's declared preview.background, read from its file because a
    /// decoded style fills in a default (design §5.4.3).
    @ObservationIgnored lazy var previewBackgrounds: [String: String] = {
        guard let folder = shared?.root.appendingPathComponent("caption-styles/styles"),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [:] }
        var backgrounds: [String: String] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String, let background = (object["preview"] as? [String: Any])?["background"] as? String else { continue }
            backgrounds[id] = background
        }
        return backgrounds
    }()
    /// The Settings tab to show; Set Up AI… and Change… open "ai".
    var settingsPane = "general"
    let skillsSettings = SkillsSettingsModel()
    let learnings = LearningsModel()
    /// Projects whose chat is open, so Learnings can open evidence and approve with that video's cap and key approval.
    private(set) var openLearningProjects: Set<String> = []
    @ObservationIgnored private var openChats: [String: WeakChat] = [:]
    private struct WeakChat { weak var chat: AgentChatViewModel? }

    func registerChat(_ chat: AgentChatViewModel, project: String) {
        openChats[project] = WeakChat(chat: chat)
        openLearningProjects.insert(project)
    }

    func unregisterChat(_ chat: AgentChatViewModel, project: String) {
        guard openChats[project]?.chat === chat || openChats[project]?.chat == nil else { return }
        openChats[project] = nil
        openLearningProjects.remove(project)
    }

    func openChat(project: String) -> AgentChatViewModel? {
        guard openLearningProjects.contains(project) else { return nil }
        return openChats[project]?.chat
    }
    var styleKitRevision = 0
    @ObservationIgnored lazy var voiceLabSession = VoiceLabSession(app: self)
    @ObservationIgnored lazy var speakerModelLibrary = SpeakerModelLibrary(app: self)
    var activeEditor: EditorModel? { shell.editor }
    private(set) var settingsLoaded = false
    private(set) var loadingSettings = true
    private(set) var pauseBreathRevision = 0
    private(set) var connectorReadinessRevision = 0
    /// Counts successful connector sends (a Rewrite's answer) and Settings window closes: a card blocked on the AI's
    /// readiness looks again on either (design.md §6.7).
    private(set) var connectorSendRevision = 0
    private(set) var settingsClosedRevision = 0
    func connectorSendSucceeded() { connectorSendRevision &+= 1 }
    func settingsClosed() { settingsClosedRevision &+= 1 }
    var providerStatus: [String: String] = [:]
    var knownCLIAuthMethods: [String: String] = [:] {
        didSet {
            // A changed sign-in is a newer probe of that connector and CLI path (#112).
            for key in Set(oldValue.keys).union(knownCLIAuthMethods.keys) where oldValue[key] != knownCLIAuthMethods[key] {
                cliProbeRecency[key] = BillingRecency.next()
            }
        }
    }
    /// When each connector and CLI path's sign-in was last probed, on the recency counter chat checks also use (#112). Every
    /// completed probe takes a new number, the same answer included.
    private(set) var cliProbeRecency: [String: UInt64] = [:]
    struct ConnectorEndpoint: Hashable {
        let providerID: String
        let model: String
        let baseURL: String
        let cliPath: String
    }

    private var connectorStatuses: [ConnectorEndpoint: ConnectorStatus] = [:]
    @ObservationIgnored private var currentProbes: [String: UUID] = [:]

    func connectorEndpoint(_ provider: ProviderChoice) -> ConnectorEndpoint {
        let address = string("llm.baseUrl.\(provider.id)")
        return ConnectorEndpoint(providerID: provider.id, model: effectiveModel(for: provider),
                                 baseURL: address.isEmpty ? provider.baseUrl ?? "" : address,
                                 cliPath: string("llm.cliPath.\(provider.id)"))
    }

    func detectedStatus(_ provider: ProviderChoice) -> ConnectorStatus? {
        connectorStatuses[connectorEndpoint(provider)]
    }

    var detectedConnectorStatus: [String: ConnectorStatus] {
        get { Dictionary(uniqueKeysWithValues: providers.compactMap { provider in detectedStatus(provider).map { (provider.id, $0) } }) }
        set {
            for provider in providers { connectorStatuses[connectorEndpoint(provider)] = newValue[provider.id] }
        }
    }
    var codexDraftModel: String?
    private(set) var codexLiveModels: [LLMModel]?
    private(set) var codexModelListWarning: String?
    private(set) var codexModelsRefreshing = false
    private(set) var codexFallbacks: [String: String] = [:]
    @ObservationIgnored private var codexConnector: (path: String, cli: CLIConnector)?
    @ObservationIgnored private var codexRefreshID: UUID?
    func consentCopy(_ provider: ProviderChoice, action: ConnectorConsentAction, wordCount: Int) -> String {
        provider.consentCopy(action: action, wordCount: wordCount, authMethod: knownCLIAuthMethods[provider.id + ":" + string("llm.cliPath.\(provider.id)")],
                             serverHost: localServerHost(provider))
    }
    func localServerHost(_ provider: ProviderChoice) -> String? {
        guard provider.privacy == "localServer" else { return nil }
        return LocalServerAddress.remoteHost(connectorEndpoint(provider).baseURL)
    }

    private func beginProbe(_ provider: ProviderChoice) -> (ConnectorStatus) -> Bool {
        let endpoint = connectorEndpoint(provider)
        let generation = UUID()
        currentProbes[provider.id] = generation
        return { [weak self] status in
            guard let self, !Task.isCancelled, status != .cancelled, status != .unavailable(reason: ""),
                  self.currentProbes[provider.id] == generation, self.connectorEndpoint(provider) == endpoint else { return false }
            self.connectorStatuses[endpoint] = status
            return true
        }
    }

    func beginChatProbe(_ binding: AgentChatBinding) -> ((ConnectorStatus) -> Void)? {
        guard let provider = providers.first(where: { $0.id == binding.connectorID.rawValue }),
              connectorEndpoint(provider) == ConnectorEndpoint(providerID: provider.id, model: binding.model,
                                                               baseURL: binding.baseURL, cliPath: binding.cliPath) else { return nil }
        let record = beginProbe(provider)
        return { _ = record($0) }
    }

    func connectorStatus(_ provider: ProviderChoice, using supplied: (any LLMConnector)? = nil) async -> ConnectorStatus? {
        guard !Task.isCancelled, supplied != nil || !Self.isTestSession || connectorOverride != nil else { return nil }
        let record = beginProbe(provider)
        let path = string("llm.cliPath.\(provider.id)")
        let connector = supplied ?? connector(provider.id)
        var result = await connector.status()
        var method: String?
        if provider.group == "cli" {
            if result == .ready {
                method = provider.detectedBillingMethod(await connector.knownCLIAuthMethod())
                if method == nil { result = .cliSignedOut }
            }
        }
        guard record(result) else { return nil }
        if provider.group == "cli" {
            knownCLIAuthMethods[provider.id + ":" + path] = method
            cliProbeRecency[provider.id + ":" + path] = BillingRecency.next()
        }
        return result
    }

    func savedModel(for provider: ProviderChoice) -> String {
        string("llm.model.\(provider.id)", fallback: provider.defaultModel ?? "")
    }

    func effectiveModel(for provider: ProviderChoice) -> String {
        let saved = savedModel(for: provider)
        return provider.id == "codex" ? codexFallbacks[saved] ?? saved : saved
    }

    func codexFallbackMessage(for model: String) -> String? {
        guard let fallback = codexFallbacks[model] else { return nil }
        return "Using \(fallback) this session. Codex doesn't offer \(model)."
    }

    func modelChoices(for provider: ProviderChoice, refreshed: [LLMModel] = []) -> [ProviderChoice.Model] {
        let live = provider.id == "codex" ? codexLiveModels ?? [] : refreshed
        let known = Set(provider.models.map(\.id))
        return provider.models + live.filter { !known.contains($0.id) }.map {
            ProviderChoice.Model(id: $0.id, name: $0.name, tier: $0.tier)
        }
    }

    func modelUnavailable(_ model: String, for provider: ProviderChoice) -> Bool {
        guard provider.id == "codex", let codexLiveModels,
              provider.models.contains(where: { $0.id == model }) else { return false }
        return !codexLiveModels.contains { $0.id == model }
    }

    func chooseModel(_ model: String, for provider: ProviderChoice) {
        guard !modelUnavailable(model, for: provider) else { return }
        if provider.id == "codex" { codexDraftModel = model == savedModel(for: provider) ? nil : model }
        else { set("llm.model.\(provider.id)", .string(model)) }
    }

    func refreshCodexModels(force: Bool = false) async {
        guard !(Self.isTestSession || TestProcess.isRunning) || connectorOverride != nil else { return }
        guard !codexModelsRefreshing, let cli = connector("codex") as? CLIConnector else { return }
        let path = string("llm.cliPath.codex")
        let refreshID = UUID()
        codexRefreshID = refreshID
        codexModelsRefreshing = true
        defer { if codexRefreshID == refreshID { codexModelsRefreshing = false } }
        if !force, codexLiveModels != nil, await cli.hasLiveModels { return }
        guard let models = try? await cli.models(refresh: true) else { return }
        let isLive = await cli.hasLiveModels
        let warning = await cli.refreshWarning
        guard !Task.isCancelled, codexRefreshID == refreshID, path == string("llm.cliPath.codex") else { return }
        codexLiveModels = isLive ? models : nil
        codexModelListWarning = warning
    }
    /// Each open project's content key by project id, read from the editors' own entries (`setOpenProject`), the latest
    /// set winning. The cache leases of open projects are held per editor (`EditorModel.holdCacheEntry`), not here,
    /// because two windows, or a window and a card, can show the same project id.
    var openProjectKeys: [String: String] {
        openProjects.reduce(into: [:]) { keys, entry in if entry.editor != nil { keys[entry.id] = entry.key } }
    }
    private struct OpenProject { weak var editor: EditorModel?; let id: String; let key: String }
    private var openProjects: [OpenProject] = []
    /// Sets `editor`'s own entry, or removes it (`key` nil); an editor never changes another's, and a freed editor's goes.
    func setOpenProject(_ editor: EditorModel, id: String, key: String?) {
        openProjects.removeAll { $0.editor == nil || $0.editor === editor }
        if let key { openProjects.append(OpenProject(editor: editor, id: id, key: key)) }
    }
    /// The last `lastAccessAt` update for a project that opened; each waits for the one before it.
    @ObservationIgnored private(set) var cacheTouches: Task<Void, Never>?
    /// Leases an open project's content key at once, so eviction never strips or removes its cache entry, and marks the
    /// entry used in the background (architecture §8.2). Each editor holds its own lease and releases it as it closes.
    func leaseOpenProject(contentKey key: String) -> CacheKeyLease {
        let lease = cacheKeys.leaseNow(key)
        let store = CacheStore(locations: locations), previous = cacheTouches
        cacheTouches = Task.detached(priority: .utility) {
            await previous?.value
            await store.touch(contentKey: key)
        }
        return lease
    }
    /// The content keys in use in this data folder's cache (architecture §8.2).
    var cacheKeys: CacheKeyRegistry { CacheKeyRegistry.shared(cache: locations.cache) }
    /// Background eviction, Clear cache and Clear everything for this data folder (architecture §8.2). Tests may replace it
    /// before launch.
    @ObservationIgnored lazy var cacheEviction = CacheEvictionScheduler(store: CacheStore(locations: locations), log: log, limitBytes: { [weak self] in
        await self?.cacheLimitBytes ?? CacheEvictionScheduler.defaultLimitBytes
    })
    /// Settings → General → "Cache size limit" in bytes.
    var cacheLimitBytes: Int64 { CacheEvictionScheduler.limitBytes(gigabytes: number("cache.limitGB", fallback: 5)) }
    /// A background eviction pass, after each import and when the limit is lowered (architecture §8.2). Harness sessions
    /// keep their cache, as they skip the launch pass and the scratch sweep.
    func requestCacheEviction() {
        guard !Self.isTestSession else { return }
        cacheEviction.requestRun()
    }
    let log: RedactingLogger
    let secrets: SecretStore
    let settingsStore: any SettingsStore
    /// Read for keys the user's settings leave unset and never saved. Only the user's own settings file in a development
    /// build has any; injected stores and Release builds have none (voice-lab §5).
    let unsetDefaults: [String: JSONValue]
    let projectStore: JSONProjectStore
    let updates: any UpdateChecking
    let shared: SharedResources?
    let locations: DataLocations
    private var settingsTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var memoryPressure: (any DispatchSourceMemoryPressure)?
    private var voiceRecoveryTask: Task<Void, Never>?
    private var rateCalibrationTask: Task<Void, Never>?
    /// Each voice's speaking-rate calibration across projects (ADR-R43), by consent record ID, as loaded at launch and
    /// kept current as takes are measured.
    private(set) var rateCalibrations: [String: VoiceLabVoiceCalibration] = [:]
    @ObservationIgnored lazy var rateCalibrationStore = VoiceLabRateCalibrationStore(locations: locations)
    #if DEBUG
    var voiceRecoveryForTests: (@MainActor () async -> Void)?
    #endif
    private var updateTask: Task<Void, Never>?
    private var pendingSettings: [String: JSONValue] = [:]
    var modelLibrary: ModelLibrary {
        if let library { return library }
        let value = ModelLibrary(app: self, store: modelDownloader)
        library = value
        return value
    }
    @ObservationIgnored private var library: ModelLibrary?
    @ObservationIgnored private let modelDownloader: (any ModelDownloader)?
    @ObservationIgnored var connectorOverride: ((String) -> any LLMConnector)?
    /// Answers the send sheets (`ConnectorSendPrompt`: the privacy consent and the cost confirmation) in harness sessions and tests.
    @ObservationIgnored var connectorConsentOverride: (@MainActor (ProviderChoice, ConnectorConsentAction, ConnectorSendPrompt) async -> Bool)?
    var testingProviders: Set<String> = []
    @ObservationIgnored var providerKeyStoreOverride: (any ProviderKeyStore)?
    var providerKeyStore: any ProviderKeyStore { providerKeyStoreOverride ?? secrets }
    let falLipsyncCleanupNotice = FalLipsyncCleanupNotice()
    @ObservationIgnored lazy var captions = CaptionHandoff(shared: shared)
    @ObservationIgnored lazy var exportLedger = ExportLedger(file: locations.root.appendingPathComponent("exports.json"))
    var projectSummaries = ProjectSummaryStore()
    let summaryFile: ProjectSummaryFile?
    @ObservationIgnored var summaryWrite: Task<Void, Never>?
    @ObservationIgnored lazy var postingHelpArchive = PostingHelpArchive(root: locations.root.appendingPathComponent("PostingHelp", isDirectory: true))
    @ObservationIgnored lazy var voxConvo = VoxConvoConnection(secrets: secrets)
    @ObservationIgnored lazy var appleSpeechAssets = AppleSpeechAssetLibrary(app: self)

    /// `locations` defaults to the user's data folder, or `VOXCLIP_DATA_DIR`; tests pass their own.
    public init(settingsStore: (any SettingsStore)? = nil, updates: any UpdateChecking = UpdateChecker(), modelDownloader: (any ModelDownloader)? = nil,
                developmentDefaults: Bool = false, locations: DataLocations? = nil) {
        let data = locations ?? DataLocations()
        self.locations = data
        summaryFile = settingsStore != nil && locations == nil ? nil : ProjectSummaryFile(dataDirectory: data.root)
        let directory = data.logs
        let logger = RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path, directory: directory) { entry in
            let logger = os.Logger(subsystem: "com.voxconvo.voxclip", category: entry.category)
            switch entry.level {
            case .debug: logger.debug("\(entry.message, privacy: .private)")
            case .info: logger.info("\(entry.message, privacy: .private)")
            case .warn: logger.warning("\(entry.message, privacy: .private)")
            case .error: logger.error("\(entry.message, privacy: .private)")
            }
        }
        log = logger
        secrets = SecretStore(log: logger)
        self.settingsStore = settingsStore ?? JSONSettingsStore(locations: data, logger: logger)
        unsetDefaults = developmentDefaults && settingsStore == nil ? VoiceLabGate.developmentDefaults(internalBuild: Self.internalBuild) : [:]
        projectStore = JSONProjectStore(logger: logger)
        self.updates = updates
        self.modelDownloader = modelDownloader
        do { shared = try SharedResources.locate() }
        catch { shared = nil; reportStartupFailure(error) }
        // Share-text rules load now, so an invalid shared/data/share-text.json fails at launch, not in the Export sheet.
        if shared != nil { do { try SharePostText.preflight() } catch { reportStartupFailure(error) } }
        // The looks load now too, so a broken shared/looks/clip-looks.json fails at launch instead of hiding the look chips.
        if shared != nil, ClipLookLibrary.app == nil { reportStartupFailure(VoxClipError.sharedResourcesMissing) }
        loadCatalogue()
        learnings.attach(self)
    }

    /// Clears, under memory pressure, only what can be rebuilt: decoded frames, waveforms and the idle speaker model.
    static func relieveMemoryPressure(thumbnails: ThumbnailCache, waveforms: WaveformCache, speakerModels: SpeakerModelLibrary?) async {
        speakerModels?.forgetLoadedModel()
        await thumbnails.removeAll()
        await waveforms.removeAll()
    }

    /// The app's one memory-pressure source (memory Finding 7), from launch on.
    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                await Self.relieveMemoryPressure(thumbnails: .shared, waveforms: .shared, speakerModels: self?.speakerModelLibrary)
            }
        }
        source.resume()
        memoryPressure = source
    }

    func launch() {
        guard startupTask == nil else { return }
        watchMemoryPressure()
        startupTask = Task { await loadStartup() }
    }
    func start() async {
        launch()
        await startupTask?.value
    }
    private func loadStartup() async {
        // The saved job states (a failed export, a failed transcription) are in before Home lists a project to open:
        // opening one records its summary, and without them it would record no failure over the saved one.
        if var saved = try? await summaryFile?.load() {
            for summary in projectSummaries.projects.values { saved.recordSave(summary); if let date = summary.lastOpenedAt { saved.recordOpen(summary, at: date) } }
            projectSummaries = saved
        }
        recent = Self.isTestSession ? [] : NSDocumentController.shared.recentDocumentURLs
        let loadedSettings: Bool
        do {
            var loaded = try await settingsStore.load()
            loaded.values.merge(pendingSettings) { _, new in new }
            // The v2 shell keeps its widths under ui.layout.*; the old right-column width is retired once.
            let retired = WorkspaceLayout.retireLegacyKeys(&loaded.values)
            settings = loaded
            refreshConnectorReadiness()
            settingsLoaded = true
            loadingSettings = false
            if !pendingSettings.isEmpty || retired { scheduleSettingsSave() }
            pendingSettings.removeAll()
            // A project opened from Finder can be here before its groups are.
            shell.followOpenProject()
            loadedSettings = true
        } catch {
            loadingSettings = false
            notice = await safeError(error, context: .settings, messageContext: "Settings could not be loaded.")
            loadedSettings = false
        }
        let paidRoot = locations.root.appendingPathComponent("VoiceLab", isDirectory: true)
        let scratchRoot = locations.root.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        do {
            let swept = try await Task.detached(priority: .utility) {
                // Saved Rewrite proposals 60 days unused go at launch too, not only when one is read (voice-lab §3.5).
                RewriteSavedProposalStore.sweepStale(paidRoot: paidRoot)
                _ = try VoiceLabAssetStore.recoverStalePartials(paidRoot: paidRoot)
                try VoiceLabAssetRetention.discoverUnlisted(paidRoot: paidRoot)
                // Scratch copies of takes that a quit, crash or relaunch left behind (their owner is gone); paid files stay.
                return Result { try VoiceLabAssetStore.sweepVoiceLabScratch(root: scratchRoot) }
            }.value
            if case .failure = swept {
                await log.write(LogEntry(level: .warn, category: "voice-lab", message: "Voice Lab scratch cleanup could not finish; it runs again at the next launch."))
            }
        }
        catch { await log.write(LogEntry(level: .warn, category: "voice-lab", message: "Voice Lab partial-file recovery could not finish; paid assets were kept.")) }
        guard loadedSettings else { return }
        if !Self.isTestSession {
            let registry = locations.root.appendingPathComponent("Scratch", isDirectory: true)
            let cache = locations.cache
            let temporary = FileManager.default.temporaryDirectory
            let exports = [ExportSelection.folder(string("export.folder", fallback: "~/Movies/VoxClip"))]
                + exportLedger.records.map { URL(fileURLWithPath: $0.outputPath, isDirectory: false).deletingLastPathComponent() }
            _ = await Task.detached(priority: .utility) { ScratchCleanup.sweep(registry: registry, cache: cache, temporary: temporary, exportDirectories: exports) }.value
            // The cache size limit is kept in the background, first 30 s after launch (architecture §8.2).
            cacheEviction.scheduleAfterLaunch()
        }
        restoreCachedUpdate()
        startVoiceRecovery()
        startRateCalibration()
        #if DEBUG
        if Self.isTestSession || DebugProbes.requested { return }
        #endif
        guard bool("update.autoCheck", fallback: true) else { return }
        let last = string("update.lastCheckAt")
        if let date = UTCTimestamp.date(from: last, allowingOffset: true), Date().timeIntervalSince(date) < 86_400 { return }
        updateTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.checkUpdates(manual: false)
        }
    }
    static var isTestSession: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("-transcriptionConsentAudit") { return true }
        if CommandLine.arguments.contains("-captionGalleryAudit") { return true }
        if CommandLine.arguments.contains("-rewriteSmoke") { return true }
        return CommandLine.arguments.contains("-layoutAudit") || CommandLine.arguments.contains("-round6SelfTest") || CommandLine.arguments.contains("-round5SelfTest") || CommandLine.arguments.contains("-round4SelfTest") || CommandLine.arguments.contains("-timelineAudit") || CommandLine.arguments.contains("-demoCapture") || CommandLine.arguments.contains("-uiSelfTest") || CommandLine.arguments.contains("-uiPerformanceTest") || CommandLine.arguments.contains("-sceneAudit") || CommandLine.arguments.contains("-saveBoundaryAudit") || CommandLine.arguments.contains("-settingsAudit") || CommandLine.arguments.contains("-voiceRecipeAudit")
        #else
        false
        #endif
    }

    /// The user's value, else the build's unset default. Every typed read goes through here.
    private func lookup(_ key: String) -> JSONValue? { settings.values[key] ?? unsetDefaults[key] }
    func string(_ key: String, fallback: String = "") -> String {
        if case .string(let value) = lookup(key) { return value }
        return fallback
    }
    @discardableResult func selectOnboardingConnector(_ id: String) -> Bool {
        guard providers.contains(where: { $0.id == id }) else { return false }
        set("llm.connector", .string(id))
        return true
    }
    func bool(_ key: String, fallback: Bool = false) -> Bool {
        if case .bool(let value) = lookup(key) { return value }
        return fallback
    }
    func number(_ key: String, fallback: Double) -> Double {
        if case .number(let value) = lookup(key) { return value }
        return fallback
    }
    @discardableResult func set(_ key: String, _ value: JSONValue) -> Bool {
        do { try SettingsDocument(values: [key: value]).validate() }
        catch {
            settingErrors[key] = "Enter a valid value. The previous setting is unchanged."
            return false
        }
        settingErrors[key] = nil
        guard settings.values[key] != value else { return true }
        if key == "editing.pauseBreath", settingsLoaded, settings.values[key] != value { pauseBreathRevision += 1 }
        if key == "llm.connector" || key.hasPrefix("llm.baseUrl.") || key.hasPrefix("llm.cliPath.") { refreshConnectorReadiness() }
        let serverHost = key.hasPrefix("llm.baseUrl.") ? LocalServerAddress.remoteHost(string(key)) : nil
        // A lower cache limit is enforced at once, in the background (architecture §8.2).
        let lowersCacheLimit = if key == "cache.limitGB", case .number(let limit) = value { limit < number(key, fallback: 5) } else { false }
        let changedProvider = providers.first { key == "llm.model.\($0.id)" || key == "llm.baseUrl.\($0.id)" || key == "llm.cliPath.\($0.id)" }
        let previousEndpoint = changedProvider.map(connectorEndpoint)
        settings.values[key] = value
        if let changedProvider, previousEndpoint != connectorEndpoint(changedProvider) { currentProbes[changedProvider.id] = nil }
        if key == ClipsMode.key, settings.clipsAutopilot.mode == .claude { activeEditor?.keepSpokenRetakes() }
        if key == "llm.cliPath.codex" {
            codexConnector = nil
            codexRefreshID = nil
            codexModelsRefreshing = false
            codexLiveModels = nil
            codexModelListWarning = nil
            codexFallbacks = [:]
            codexDraftModel = nil
        }
        if lowersCacheLimit { requestCacheEviction() }
        if key.hasPrefix("llm.baseUrl."), LocalServerAddress.remoteHost(string(key)) != serverHost {
            let consent = "llm.cloudConsent.\(key.dropFirst("llm.baseUrl.".count))"
            if bool(consent) { set(consent, .bool(false)) }
        }
        if key == "voiceLab.labelPosition" { Task { await shell.editor?.updatePreview(load: false) } }
        // Text Rewrite needs no Voice Lab (design.md §6.3): turning it on or off leaves an open session, whose takes
        // follow `voiceLabRewriteEnabled` on their own (`RewriteSession.generationIsCurrent`).
        if key == "llm.connector" || key.hasPrefix("llm.model.") || key.hasPrefix("llm.baseUrl.") || key.hasPrefix("llm.cliPath.") {
            shell.editor?.rewriteConnectorChanged()
        }
        guard settingsLoaded else { if loadingSettings { pendingSettings[key] = value }; return true }
        scheduleSettingsSave()
        return true
    }
    func refreshConnectorReadiness() { connectorReadinessRevision &+= 1 }
    func saveProviderKey(_ value: String, for provider: String) async throws {
        try await providerKeyStore.save(value, for: provider)
        refreshConnectorReadiness()
    }
    private func scheduleSettingsSave() {
        settingsTask?.cancel()
        settingsTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                try await settingsStore.save(settings)
            } catch is CancellationError {} catch {
                guard let self else { return }
                notice = await safeError(error, context: .settings, messageContext: "Settings could not be saved.")
            }
        }
    }
    func flushSettings() async {
        stopVoiceRecovery()
        await startupTask?.value
        await summaryWrite?.value
        let pending = settingsTask
        settingsTask?.cancel()
        await pending?.value
        guard settingsLoaded else { return }
        do { try await settingsStore.save(settings); try await settingsStore.flush() }
        catch { notice = await safeError(error, context: .settings, messageContext: "Settings could not be saved.") }
    }
    private func startVoiceRecovery() {
        voiceRecoveryTask = Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            if let voiceRecoveryForTests { await voiceRecoveryForTests(); return }
            #endif
            await voiceLabSession.reconcileStartup()
        }
    }
    /// Loads the voices' calibrations; outside harness sessions, seeds the one active voice's once from the takes the
    /// app already has, in the background. Only counts reach the log.
    private func startRateCalibration() {
        guard persistsRateCalibration else { return }
        let store = rateCalibrationStore
        let locations = locations
        let log = log
        let seeds = !Self.isTestSession
        rateCalibrationTask = Task { [weak self] in
            let loaded = await store.all()
            self?.mergeRateCalibrations(loaded)
            #if DEBUG
            if DebugProbes.requested { return }
            #endif
            guard seeds else { return }
            let paidRoot = locations.root.appendingPathComponent("VoiceLab", isDirectory: true)
            let scratch = locations.root.appendingPathComponent("VoiceLabScratch/calibration-timing", isDirectory: true)
            let seeder = VoiceLabRateCalibrationSeeder(paidRoot: paidRoot, consent: VoiceConsentStore(locations: locations), store: store,
                timing: VoiceLabLocalTimingSource.onDevice(locations: locations, scratch: scratch))
            let outcome = await Task.detached(priority: .background) { await seeder.run() }.value
            guard outcome.reason != "seeded", outcome.reason != "voices" else { return }
            await log.write(LogEntry(level: .info, category: "voice-lab",
                message: "rate calibration seed=\(outcome.reason) measured=\(outcome.measured) skipped=\(outcome.skipped) background=true"))
            self?.mergeRateCalibrations(await store.all())
        }
    }
    private func mergeRateCalibrations(_ loaded: [String: VoiceLabVoiceCalibration]) {
        for (id, stored) in loaded {
            var merged = stored
            // A take measured while the store was being read is kept.
            for (model, samples) in rateCalibrations[id]?.models ?? [:] {
                for sample in samples where !merged.samples(model).contains(where: { $0.id == sample.id }) {
                    merged.models[model] = Array((merged.samples(model) + [sample]).suffix(VoiceLabRateCalibration.voiceSampleLimit))
                }
            }
            rateCalibrations[id] = merged
        }
    }
    /// A harness session on the user's own data folder keeps calibration in memory only: it never reads or writes it.
    private var persistsRateCalibration: Bool {
        !Self.isTestSession || locations.root.standardizedFileURL != DataLocations(environment: [:], testing: false).root.standardizedFileURL
    }
    /// The calibration a phrase's estimate starts from: the chosen voice's, else the only stored one's.
    func rateCalibration(recordID: String?) -> VoiceLabVoiceCalibration? {
        if let recordID, !recordID.isEmpty { return rateCalibrations[recordID] }
        return rateCalibrations.count == 1 ? rateCalibrations.values.first : nil
    }
    #if DEBUG
    /// The Rewrite smoke's scenarios each start from an uncalibrated voice. In memory only: estimates read the cache, and
    /// the smoke's data folder is temporary.
    func forgetRateCalibrationsForSmoke() { rateCalibrations = [:] }
    #endif
    /// A new video voice (voice-lab §6.13) starts from its anchor's length calibration; its own takes then take over.
    /// Nothing happens when the anchor has none or the new voice already has its own.
    func seedRateCalibration(from anchorID: String, to recordID: String) {
        guard VoiceLabRateCalibrationStore.isValid(recordId: recordID), rateCalibrations[recordID] == nil,
              let anchor = rateCalibrations[anchorID], !anchor.models.isEmpty else { return }
        let seeded = VoicePerVideo.seededCalibration(from: anchor, recordId: recordID)
        rateCalibrations[recordID] = seeded
        guard persistsRateCalibration else { return }
        let store = rateCalibrationStore, log = log
        Task.detached(priority: .utility) {
            do { try await store.save(seeded) }
            catch { await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rate calibration write failed")) }
        }
    }
    /// One measured take for its voice and model, kept in memory now and on disk in the background.
    func recordRateCalibration(recordID: String, model: String, take: String, measured: Double, estimated: Double) {
        guard VoiceLabRateCalibrationStore.isValid(recordId: recordID) else { return }
        let current = rateCalibrations[recordID] ?? VoiceLabVoiceCalibration(recordId: recordID)
        let next = current.recording(model, id: take, measured: measured, estimated: estimated)
        guard next != current else { return }
        rateCalibrations[recordID] = next
        guard persistsRateCalibration else { return }
        let store = rateCalibrationStore, log = log
        Task.detached(priority: .utility) {
            do { try await store.record(recordID, model: model, take: take, measured: measured, estimated: estimated) }
            catch { await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rate calibration write failed")) }
        }
    }
    func stopVoiceRecovery() {
        voiceRecoveryTask?.cancel(); voiceRecoveryTask = nil
        voiceLabSession.stopRecovery()
    }
    private func restoreCachedUpdate() {
        guard let url = URL(string: string("update.htmlURL")) else { return }
        update = UpdateChecker.available(version: string("update.latestVersion"), htmlURL: url, downloadURL: nil, currentVersion: Self.version)
    }
    var appearance: ColorScheme? {
        switch string("general.appearance", fallback: "system") { case "dark": .dark; case "light": .light; default: nil }
    }
    func safeError(_ error: any Error, context: FailureContext, messageContext: String = "") async -> String {
        guard !FailureDiagnostic.isCancellation(error) else { return "" }
        let provider = providers.first { messageContext == "ai:\($0.label)" || messageContext == "ai-test:\($0.label)" }
        let message = UserMessages.message(error, context: messageContext, model: provider.map { string("llm.model.\($0.id)", fallback: $0.defaultModel ?? "the selected model") } ?? "the selected model", installHint: provider?.cli?.installHint, signInHint: provider?.cli?.signInHint, connectorID: provider?.id)
        guard !message.isEmpty else { return "" }
        await logFailure(error, context: context)
        return await log.redact(message)
    }
    func logFailure(_ error: any Error, context: FailureContext) async {
        guard !FailureDiagnostic.isCancellation(error) else { return }
        await log.write(LogEntry(level: .error, category: context.rawValue, message: FailureDiagnostic.describe(error)))
    }
    func checkUpdates(manual: Bool) async {
        do {
            update = try await updates.check(currentVersion: Self.version)
            if let now = UTCTimestamp.string(from: Date()) { set("update.lastCheckAt", .string(now)) }
            if let update {
                set("update.latestVersion", .string(update.version)); set("update.htmlURL", .string(update.htmlURL.absoluteString))
                notice = "VoxClip \(update.version) is available."
            } else {
                set("update.latestVersion", .null); set("update.htmlURL", .null)
                if manual { notice = "VoxClip \(Self.version) is the latest version." }
            }
            await log.write(LogEntry(level: .info, category: "update", message: update == nil ? "check=current" : "check=available"))
        } catch {
            await logFailure(error, context: .update)
            if manual {
                let offline = (error as? VoxClipError) == .offline || (error as? URLError).map { [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains($0.code) } == true
                notice = offline ? "Couldn't check for updates. You're offline." : "Couldn't check for updates. Try again later."
            }
        }
    }
    func loadCatalogue() {
        guard let shared else { return }
        do {
            let data = try Data(contentsOf: shared.root.appendingPathComponent("catalog/llm-providers.json"))
            providers = try JSONDecoder().decode(ProviderCatalogue.self, from: data).connectors.filter { $0.platforms.contains("macos") && $0.enabled != false }
            styles = try CaptionStyleLibrary(shared: shared).styles
        } catch { reportStartupFailure(error) }
    }
    private func reportStartupFailure(_ error: any Error) {
        startupError = .sharedResourcesMissing
        Task { await logFailure(error, context: .startup) }
    }
    func connector(_ id: String) -> any LLMConnector {
        if let connectorOverride { return connectorOverride(id) }
        guard let selected = ConnectorID(rawValue: id), let shared, let catalog = try? LLMCatalog(shared: shared) else {
            return StubLLMConnector(id: ConnectorID(rawValue: id) ?? .ollama)
        }
        if selected == .appleFoundation { return FoundationModelsConnector(log: log) }
        let provider = providers.first { $0.id == id }
        let base = provider.map { connectorEndpoint($0).baseURL } ?? ""
        let path = string("llm.cliPath.\(id)")
        if selected == .codex {
            if let codexConnector, codexConnector.path == path { return codexConnector.cli }
            let cli = CLIConnector(id: selected, catalog: catalog, log: log,
                executable: path.isEmpty ? nil : URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: false),
                onModelFallback: { [weak self] missing, replacement in
                    await self?.recordCodexFallback(from: missing, to: replacement, path: path)
                })
            codexConnector = (path, cli)
            return cli
        }
        return StubLLMConnector(id: selected, keys: secrets, catalog: catalog, log: log,
            baseURL: base.isEmpty ? nil : URL(string: base), cliPath: path.isEmpty ? nil : path)
    }

    private func recordCodexFallback(from missing: String, to replacement: String, path: String) {
        guard path == string("llm.cliPath.codex") else { return }
        codexFallbacks[missing] = replacement
    }
    func revealLogs() { try? FileManager.default.createDirectory(at: locations.logs, withIntermediateDirectories: true); NSWorkspace.shared.open(locations.logs) }
    func diagnostics() async -> String {
        let file = locations.logs.appendingPathComponent("voxclip.log")
        let lines = (try? String(contentsOf: file, encoding: .utf8).split(separator: "\n").suffix(200).joined(separator: "\n")) ?? "No log entries."
        return await log.redact("VoxClip \(Self.version) (\(Self.build)) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · arm64\n\(lines)")
    }
}
