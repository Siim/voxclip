import SwiftUI
import VoxClipCore

@MainActor public struct SettingsView: View {
    @Environment(AppModel.self) private var app
    public init() {}
    public var body: some View {
        TabView(selection: Binding(get: { app.settingsPane }, set: { app.settingsPane = $0 })) {
            GeneralSettings(app: app).tabItem { Label("General", systemImage: "gear") }.tag("general")
            TranscriptionSettings(app: app).tabItem { Label("Transcription", systemImage: "waveform") }.tag("transcription")
            ProviderSettings(app: app).tabItem { Label("AI", systemImage: "key") }.tag("ai")
            ExportSettings(app: app).tabItem { Label("Export", systemImage: "square.and.arrow.up") }.tag("export")
            VoxConvoAccountsSettings(connection: app.voxConvo).tabItem { Label("Accounts", systemImage: "person.crop.circle") }.tag("accounts")
            ClipsSettings(app: app).tabItem { Label("Clips", systemImage: "film.stack") }.tag("clips")
            StyleKitSettings(app: app).tabItem { Label("Style kits", systemImage: "paintpalette") }.tag("styleKits")
            if app.voiceLabSettingsVisible {
                VoiceLabSettings(app: app, session: app.voiceLabSession).tabItem { Label("Voice Lab", systemImage: "waveform.badge.mic") }.tag("voiceLab")
            }
            SkillsSettings(app: app).tabItem { Label("Skills", systemImage: "book") }.tag("skills")
            LearningsSettings(app: app).tabItem { Label(app.learnings.tabTitle, systemImage: "lightbulb") }.tag("learnings")
            AboutSettings(app: app).tabItem { Label("About", systemImage: "info.circle") }.tag("about")
        }
        .frame(minWidth: 600, minHeight: 480)
        .preferredColorScheme(app.appearance)
    }
}

extension AppModel {
    func stringBinding(_ key: String, fallback: String = "") -> Binding<String> { Binding(get: { self.string(key, fallback: fallback) }, set: { self.set(key, .string($0)) }) }
    func boolBinding(_ key: String, fallback: Bool = false) -> Binding<Bool> { Binding(get: { self.bool(key, fallback: fallback) }, set: { self.set(key, .bool($0)) }) }
    func numberBinding(_ key: String, fallback: Double) -> Binding<Double> { Binding(get: { self.number(key, fallback: fallback) }, set: { self.set(key, .number($0)) }) }
}

@MainActor struct GeneralSettings: View {
    @Bindable var app: AppModel
    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: app.stringBinding("general.appearance", fallback: "system")) { Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }
                LabeledContent("Transcript text size") { Slider(value: app.numberBinding("general.transcriptTextSize", fallback: DesignValues.transcriptTextSize), in: DesignValues.transcriptZoom, step: 1); Text("\(Int(app.number("general.transcriptTextSize", fallback: DesignValues.transcriptTextSize)))").monospacedDigit() }
                Picker("Pause breath", selection: app.stringBinding("editing.pauseBreath", fallback: "natural")) { Text("Tight · 0.05 s").tag("tight"); Text("Natural · 0.15 s").tag("natural"); Text("Relaxed · 0.30 s").tag("relaxed") }
                Toggle("Show low-confidence words", isOn: app.boolBinding("general.showLowConfidence"))
                Toggle(isOn: app.boolBinding("general.showPlaceholderWords", fallback: true)) {
                    Text("Show transcript words on placeholders")
                    Text("When off, placeholders show the project title instead of its first words.")
                }
                Picker("Default caption style", selection: app.stringBinding("captions.defaultStyleId", fallback: "vox-highlight")) { Text("Off").tag("off"); ForEach(app.styles, id: \.id) { Text($0.name).tag($0.id) } }
            }
            Section {
                Toggle("Check for updates automatically", isOn: app.boolBinding("update.autoCheck", fallback: true))
                Picker("Cache size limit", selection: app.numberBinding("cache.limitGB", fallback: 5)) { ForEach([2.0, 5, 10, 20], id: \.self) { Text("\(Int($0)) GB").tag($0) } }
                // Open projects and anything else in use hold leases, and a background pass finishes first. A failure is
                // only logged: a missing entry is recomputed (design Settings → General, architecture §8.2).
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button("Clear cache") {
                            Task {
                                await app.cacheEviction.clearCache()
                                app.notice = "Unused cache cleared. Your video, models and edits are still here."
                            }
                        }
                        Button("Clear everything") {
                            Task {
                                await app.cacheEviction.clearEverything()
                                app.notice = "Unused cache cleared, with waveforms and saved transcription results. Your video, models and edits are still here."
                            }
                        }
                    }
                    Text("Clear cache keeps each video's waveform and its saved transcription results. Clear everything removes those too.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } footer: { Text("No telemetry. No account required. Settings never contain keys.") }
            if let notice = app.notice { Section { Text(notice).font(.caption).foregroundStyle(.secondary) } }
        }.formStyle(.grouped)
    }
}

@MainActor struct TranscriptionSettings: View {
    @Bindable var app: AppModel
    var body: some View {
        Form {
            Section {
                EnginePicker(app: app)
                LanguagePicker(app: app)
                ProviderKeyRow(provider: "elevenlabs", label: "ElevenLabs Scribe", app: app)
            } footer: { Text("Sends the audio track to ElevenLabs, which keeps it under its terms. You confirm before the first upload.") }
            Section {
                Picker("Region", selection: app.stringBinding("transcription.elevenlabs.region", fallback: "default")) { Text("Default").tag("default"); Text("EU residency").tag("eu"); Text("US").tag("us"); Text("India").tag("in"); Text("Singapore").tag("sg") }
            } header: { Text("Advanced") } footer: { Text("Residency regions are for ElevenLabs Enterprise workspaces with data residency, which have their own keys. Most accounts use Default.") }
            LocalModelRows(app: app)
            AppleSpeechAssetRows(app: app)
            Section {
                Text("Models download on first use and never ship inside the app. Each runs entirely on this Mac.")
                Text(app.locations.models.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")).font(.caption).textSelection(.enabled)
                Button("Reveal in Finder") { NSWorkspace.shared.open(app.locations.models) }
            }
        }.formStyle(.grouped)
    }
}

@MainActor struct EnginePicker: View {
    @Bindable var app: AppModel
    var body: some View {
        Picker("Engine", selection: app.stringBinding("transcription.engineMode", fallback: "local")) {
            Text("Apple Speech · on this Mac").tag("apple"); Text("On this Mac · Apple Speech for English, otherwise Whisper").tag("local"); Text("ElevenLabs Scribe").tag("elevenlabs"); Text("Ask each time").tag("ask")
        }
    }
}

@MainActor struct LanguagePicker: View {
    @Bindable var app: AppModel
    var body: some View {
        Picker("Language", selection: app.stringBinding("transcription.language", fallback: "auto")) {
            Text("Auto").tag("auto")
            ForEach(Locale.LanguageCode.isoLanguageCodes.map(\.identifier).sorted { (Locale.current.localizedString(forLanguageCode: $0) ?? $0) < (Locale.current.localizedString(forLanguageCode: $1) ?? $1) }, id: \.self) { code in
                Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
            }
        }
    }
}

@MainActor struct ConnectorPicker: View {
    @Bindable var app: AppModel
    var body: some View {
        Picker("AI", selection: app.stringBinding("llm.connector")) {
            Text("Choose a connector").tag("")
            ForEach(["apiKey", "local", "cli"], id: \.self) { group in
                Section(group == "apiKey" ? "Your API key" : group == "local" ? "On this computer" : "Installed CLI (your own sign-in)") {
                    ForEach(app.providers.filter { $0.group == group }) { Text($0.label).tag($0.id) }
                }
            }
        }
    }
}

@MainActor struct ProviderSettings: View {
    @Bindable var app: AppModel
    @State private var refreshed: [LLMModel] = []
    @State private var refreshing = false
    @State private var result: String?
    @State private var falKey: (revision: Int, fingerprint: String)?

    private var falKeyLookupRevision: Int? {
        app.falLipsyncCleanupNotice.hasDeniedKeys ? app.connectorReadinessRevision : nil
    }

    private var showsFalCleanupNotice: Bool {
        guard let falKey, falKey.revision == app.connectorReadinessRevision else { return false }
        return app.falLipsyncCleanupNotice.applies(toFingerprint: falKey.fingerprint)
    }

    var body: some View {
        let falKeyRevision = falKeyLookupRevision
        Form {
            Section("Agent chat") { AgentReviewLevelPicker(app: app) }
            Section("Providers & Keys") {
                ConnectorConfirmationView(confirmation: app.settingsSendConfirmation, compact: false)
                ConnectorPicker(app: app)
                // The clip bar's AI menu writes the same setting (design.md §9, impl-plan V3b).
                Text("The AI menu above the transcript changes this too.").font(.caption).foregroundStyle(.secondary)
                if let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }) {
                    ProviderModelPicker(provider: provider, refreshed: refreshed, app: app).id(provider.id)
                    if let draft = app.codexDraftModel, provider.id == "codex", !draft.isEmpty {
                        Text("Test Connection to save this model.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let note = provider.decisionEffortNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                    Button(refreshing ? "Refreshing…" : "Refresh models") {
                        refreshing = true
                        Task {
                            defer { refreshing = false }
                            if provider.id == "codex" { await app.refreshCodexModels(force: true) }
                            else {
                                do { refreshed = try await app.connector(provider.id).models(refresh: true) }
                                catch { result = await app.safeError(error, context: .settings) }
                            }
                        }
                    }.disabled(refreshing || (provider.id == "codex" && app.codexModelsRefreshing))
                    if provider.id == "codex", let warning = app.codexModelListWarning {
                        Text(warning).font(.caption).foregroundStyle(.secondary)
                    }
                    if provider.group == "local" {
                        if provider.id != "apple-foundation" { SettingTextField("Server URL", key: "llm.baseUrl.\(provider.id)", fallback: provider.baseUrl ?? "", app: app) }
                        Text(app.providerStatus[provider.id] ?? "Status unavailable in this build").font(.caption).foregroundStyle(.secondary)
                        Button("Test") { Task { result = await testProvider(provider, app: app) } }
                        Text(localPrivacy(provider)).font(.caption).foregroundStyle(.secondary)
                    } else if provider.group == "cli" { CLIConnectorRow(provider: provider, app: app).id(provider.id) }
                    else { ProviderKeyRow(provider: provider.id, label: provider.label, app: app) }
                    if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("Your API keys") {
                ForEach(app.providers.filter { $0.group == "apiKey" }) { provider in ProviderKeyRow(provider: provider.id, label: provider.label, app: app) }
                if showsFalCleanupNotice {
                    Text("This fal.ai key can't delete finished results. Your video stays on fal.ai until it expires. Use a key with the FULL preset to delete it.")
                        .font(.caption).foregroundStyle(DesignValues.color("status.warning"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Installed CLI (your own sign-in)") {
                ForEach(app.providers.filter { $0.group == "cli" && !($0.id == "codex" && app.string("llm.connector") == "codex") }) {
                    CLIConnectorRow(provider: $0, app: app)
                }
            }
        }.formStyle(.grouped).onDisappear { app.settingsSendConfirmation.cancel() }
            .task(id: falKeyRevision) { await refreshFalKey(revision: falKeyRevision) }
    }
    private func refreshFalKey(revision: Int?) async {
        guard let revision else { return }
        let key = try? await app.secrets.key(for: "fal")
        guard !Task.isCancelled, revision == app.connectorReadinessRevision else { return }
        falKey = key.map { (revision, VoiceLabFingerprint.bytes(Data($0.utf8))) }
    }
    private func localPrivacy(_ provider: ProviderChoice) -> String {
        if let host = app.localServerHost(provider) { return "Transcripts are sent to \(host)." }
        return "Runs on this Mac. Nothing leaves it."
    }
}

@MainActor struct ProviderModelPicker: View {
    let provider: ProviderChoice
    let refreshed: [LLMModel]
    let app: AppModel
    @State private var custom = false
    private var models: [ProviderChoice.Model] { app.modelChoices(for: provider, refreshed: refreshed) }
    private var modelID: String {
        provider.id == "codex" ? app.codexDraftModel ?? app.effectiveModel(for: provider) : app.savedModel(for: provider)
    }
    private var isCustom: Bool { custom || (!modelID.isEmpty && !models.contains { $0.id == modelID }) }
    var body: some View {
        Picker("Model", selection: Binding(get: { isCustom ? "__custom" : modelID }, set: { choice in
            custom = choice == "__custom"
            if !custom { app.chooseModel(choice, for: provider) }
            else if provider.id == "codex" { app.chooseModel("", for: provider) }
        })) {
            ForEach(models) { model in
                let unavailable = app.modelUnavailable(model.id, for: provider)
                Text(unavailable ? "\(model.name) (unavailable)" : model.name + (model.tier.map { " (\($0))" } ?? ""))
                    .tag(model.id).disabled(unavailable)
            }
            Text("Custom…").tag("__custom")
        }
        .onChange(of: app.codexDraftModel) { _, draft in
            if provider.id == "codex", draft == nil { custom = false }
        }
        if isCustom {
            if provider.id == "codex" {
                TextField("Custom model ID", text: Binding(get: { modelID }, set: { app.codexDraftModel = $0 }))
            } else {
                SettingTextField("Custom model ID", key: "llm.model.\(provider.id)", fallback: provider.defaultModel ?? "", app: app)
            }
        }
    }
}

@MainActor struct ProviderKeyRow: View {
    let provider: String
    let label: String
    let app: AppModel
    @State private var value = ""
    @State private var saved = false
    @State private var testing = false
    @State private var result: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).fontWeight(.medium)
            HStack {
                SecureField(saved ? "Saved in the Keychain; paste to replace" : "API key", text: $value).textContentType(.password).accessibilityLabel("\(label) API key")
                Button("Save key") {
                    Task { do { try await app.saveProviderKey(value, for: provider); value = ""; saved = true; result = "Saved in the Keychain." } catch { result = await app.safeError(error, context: .settings) } }
                }.disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(testing ? "Testing…" : "Test") {
                    testing = true
                    Task {
                        defer { testing = false }
                        if !value.isEmpty {
                            do { try await app.saveProviderKey(value, for: provider); value = ""; saved = true } catch { result = await app.safeError(error, context: .settings); return }
                        }
                        if provider == "elevenlabs" { result = await testSpeechKey(app: app) }
                        else if let choice = app.providers.first(where: { $0.id == provider }) { result = await testProvider(choice, app: app) }
                    }
                }.disabled(testing || !saved && value.isEmpty).accessibilityIdentifier("provider.\(provider).test").auditButtonAction("provider.\(provider).test")
                if saved { Button("Forget key") { Task { do { try await app.saveProviderKey("", for: provider); saved = false; result = nil } catch { result = await app.safeError(error, context: .settings) } } } }
            }
            Text(provider == "elevenlabs" ? "The key stays in the macOS Keychain and is shared with Voice Lab when you turn it on." : "The key stays in the macOS Keychain and is used only for AI features.").font(.caption).foregroundStyle(.secondary)
            Text(provider == "elevenlabs" ? "Sends the audio track to ElevenLabs." : "Sends transcript text only. No audio or video.").font(.caption).foregroundStyle(.secondary)
            if let result { Text(result).font(.caption).foregroundStyle(result.hasPrefix("Works") ? DesignValues.color("status.success") : DesignValues.color("status.warning")) }
        }
        .task(id: "\(provider):\(app.connectorReadinessRevision)") { saved = await app.providerKeyStore.hasKey(for: provider) }
    }
}

@MainActor struct CLIConnectorRow: View {
    let provider: ProviderChoice
    let app: AppModel
    @State private var status = "Detection not run"
    @State private var result: String?
    @State private var detection: CLIConnector.Detection?
    private var cliPath: String { app.string("llm.cliPath.\(provider.id)") }
    private var testDisabled: Bool {
        if app.testingProviders.contains(provider.id) { return true }
        guard provider.id == "codex" else { return false }
        let model = app.codexDraftModel ?? app.effectiveModel(for: provider)
        return model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || app.modelUnavailable(model, for: provider)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(provider.label).fontWeight(.medium)
            Text(status).font(.caption).foregroundStyle(.secondary)
            if provider.id == "codex", let detection, let newer = detection.newerInstallation {
                HStack(spacing: 4) {
                    Text("Codex CLI \(shortVersion(detection.version)) is older than \(shortVersion(newer.version)) on this Mac.")
                        .foregroundStyle(.secondary)
                    Button("Use \(shortVersion(newer.version))") { app.set("llm.cliPath.codex", .string(newer.executable.path)) }
                        .buttonStyle(.link)
                }.font(.caption)
            }
            HStack {
                Button("Detect") { Task { await detect() } }
                Button("Choose…") {
                    let panel = NSOpenPanel(); panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url { app.set("llm.cliPath.\(provider.id)", .string(url.path)) }
                }
                Button(provider.id == "codex" ? "Test Connection" : "Test") {
                    Task { result = await testProvider(provider, app: app) }
                }.disabled(testDisabled)
                Button("Sign-in help") { result = provider.cli?.signInHint }
            }
            Text("VoxClip runs your installed \(provider.id == "claude-code" ? "Claude Code" : "Codex") with your own sign-in. Sends transcript text only. No audio or video.").font(.caption).foregroundStyle(.secondary)
            if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
        }.task(id: cliPath) { await detect() }
    }

    private func shortVersion(_ version: String) -> String {
        version.hasSuffix(".0") ? String(version.dropLast(2)) : version
    }

    private func detect() async {
        guard !(AppModel.isTestSession || TestProcess.isRunning) || app.connectorOverride != nil else { return }
        if provider.id == "codex", let cli = app.connector(provider.id) as? CLIConnector {
            let path = cliPath
            detection = nil
            do {
                let found = try await cli.installation()
                let readiness = await app.connectorStatus(provider, using: cli)
                guard !Task.isCancelled, path == cliPath else { return }
                detection = found
                let executable = found.executable.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
                let signIn = switch readiness {
                case .ready: "Ready"
                case .cliSignedOut: "Not signed in"
                default: "Sign-in status unavailable"
                }
                status = "Found codex \(found.version) at \(executable) · \(signIn)"
            } catch {
                guard !Task.isCancelled, path == cliPath else { return }
                status = await app.safeError(error, context: .settings, messageContext: "ai-test:\(provider.label)")
            }
            await app.refreshCodexModels(force: true)
            return
        }
        guard let shared = app.shared, let cli = provider.cli else { return }
        do {
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: shared.root.appendingPathComponent("catalog/llm-providers.json"))) as? [String: Any]
            let connectors = root?["connectors"] as? [[String: Any]]
            let record = connectors?.first { $0["id"] as? String == provider.id }
            let paths = ((record?["cli"] as? [String: Any])?["searchPaths"] as? [String: [String]])?["macos"] ?? []
            let chosen = app.string("llm.cliPath.\(provider.id)")
            let candidates = chosen.isEmpty ? paths : [chosen]
            guard let path = candidates.map({ NSString(string: $0).expandingTildeInPath }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { status = "Not found"; return }
            status = "Found \(cli.executable) at \(path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")) · Sign-in status unavailable"
            let connectorStatus = await app.connectorStatus(provider)
            if connectorStatus == .ready { status += " · Ready" }
        } catch { status = await app.safeError(error, context: .settings) }
    }
}

@MainActor func testProvider(_ provider: ProviderChoice, app: AppModel) async -> String {
    guard let shared = app.shared else { return "Failed: VoxClip is missing some of its files. Reinstall VoxClip." }
    guard app.testingProviders.insert(provider.id).inserted else { return "" }
    defer { app.testingProviders.remove(provider.id) }
    let codex = provider.id == "codex"
    let draft = codex ? app.codexDraftModel : nil
    let saved = app.savedModel(for: provider)
    let model = (draft ?? app.effectiveModel(for: provider)).trimmingCharacters(in: .whitespacesAndNewlines)
    let path = app.string("llm.cliPath.\(provider.id)")
    func isCurrent() -> Bool {
        !Task.isCancelled && (!codex || (draft == app.codexDraftModel && saved == app.savedModel(for: provider)
            && path == app.string("llm.cliPath.\(provider.id)")))
    }
    if codex, model.isEmpty || app.modelUnavailable(model, for: provider) { return "Choose an available Codex model." }
    do {
        let connector = app.connector(provider.id)
        guard try await app.authorizeConnectorRequest(provider, connector: connector, action: .test,
            testingModel: model, isCurrent: isCurrent), isCurrent() else { return "" }
        let catalog = try LLMCatalog(shared: shared)
        let answer = try await LLMRunner(keys: app.secrets, catalog: catalog, log: app.log).test(on: connector, model: model)
        guard isCurrent() else { return "" }
        guard answer.passed else { return "The model answered, but not as expected. It may not follow instructions well." }
        if answer.usedFallback {
            return draft == nil ? "Works · answered by \(answer.model)" : "\(answer.model) answered instead. Your model wasn't saved."
        }
        if draft != nil {
            guard app.set("llm.model.\(provider.id)", .string(model)) else { return "The model works, but its ID couldn't be saved." }
            app.codexDraftModel = nil
        }
        return "Works · \(answer.model) · \(String(format: "%.1f", answer.seconds)) s"
    } catch is CancellationError { return "" }
    catch {
        guard isCurrent() else { return "" }
        if draft != nil, let failure = error as? LLMError, case .modelNotFound = failure { app.codexDraftModel = nil }
        let message = await app.safeError(error, context: .settings, messageContext: "ai-test:\(provider.label)")
        return message.isEmpty ? "" : "Failed: " + message
    }
}

@MainActor func testSpeechKey(app: AppModel) async -> String {
    do {
        guard let key = try await app.secrets.key(for: "elevenlabs") else { return "Add your ElevenLabs key in Settings to use it." }
        let region = ElevenLabsRegion(rawValue: app.string("transcription.elevenlabs.region", fallback: "default")) ?? .default
        var request = URLRequest(url: region.baseURL.appendingPathComponent("v1/user/subscription"), timeoutInterval: 30)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, response) = try await KeyedNetwork.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 { return "Works." }
        if [401, 403].contains(status), String(decoding: data.prefix(10_000), as: UTF8.self).contains("user_read") { return "The key works. It can't read account details (user_read), and that is fine for transcription." }
        // Like Windows TestKeyAsync (transcription §8.5): name the status, never echo the provider's body.
        let hint = [400, 401].contains(status) ? region.residencyHint : ""
        let error: VoxClipError = switch status {
        case _ where !hint.isEmpty: .providerError("The request could not be completed. \(hint)", provider: "ElevenLabs", status: status)
        case 401: .keyRejected("ElevenLabs", status: 401)
        case 429: .rateLimited("elevenlabs")
        default: .providerError("The request could not be completed.", provider: "ElevenLabs", status: status)
        }
        return await app.safeError(error, context: .settings)
    } catch let error as URLError where error.code != .cancelled {
        await app.logFailure(error, context: .settings)
        return UserMessages.message(VoxClipError.offline)
    } catch {
        let message = await app.safeError(error, context: .settings)
        return message.isEmpty ? "" : "Failed: " + message
    }
}

@MainActor struct ExportSettings: View {
    @Bindable var app: AppModel
    var body: some View {
        Form {
            Section("Defaults for new projects") {
                Picker("Aspect", selection: app.stringBinding("export.defaultAspect", fallback: "source")) { ForEach(AspectRatio.allCases, id: \.self) { Text($0 == .source ? "Source" : $0.rawValue).tag($0.rawValue) } }.pickerStyle(.segmented)
                Picker("Quality", selection: app.stringBinding("export.quality", fallback: "standard")) { Text("Standard").tag("standard"); Text("High").tag("high") }.pickerStyle(.segmented)
                Toggle("Also save .srt", isOn: app.boolBinding("export.srt"))
                SettingTextField("File name pattern", key: "export.fileNamePattern", fallback: "{project}-{clip}-{aspect}", app: app)
                SettingTextField("Default folder", key: "export.folder", fallback: app.locations.defaultExport.path, app: app)
                Button("Choose folder…") { let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; if panel.runModal() == .OK, let url = panel.url { app.set("export.folder", .string(url.path)) } }
                Toggle("Open folder after export", isOn: app.boolBinding("export.openFolderAfter", fallback: false))
            }
        }.formStyle(.grouped)
    }
}

@MainActor struct AboutSettings: View {
    @Bindable var app: AppModel
    @State private var showLicences = false
    @State private var showPrivacy = false
    var body: some View {
        Form {
            Section {
                Text("VoxClip").font(.title.bold())
                Text("\(AppModel.version) (\(AppModel.build)) · MIT License")
                Text("A fast way to cut, because we already know where every word sits.").foregroundStyle(.secondary)
                Button("Check for updates") { Task { await app.checkUpdates(manual: true) } }
                if let notice = app.notice { Text(notice).font(.caption) }
                Link(destination: URL(string: "https://github.com/Siim/voxclip")!) { Text("GitHub").underline() }.buttonStyle(.plain).foregroundStyle(DesignValues.accentText)
                Button("Licences…") { showLicences = true }
                Button("What leaves this device") { showPrivacy = true }
                Button("Reset onboarding") { app.showTour = true; app.set("onboarding.completed", .bool(false)) }
                Button("Reveal logs") { app.revealLogs() }
            }
            Section { Text("VoxClip can run Claude Code or Codex if you have installed them and signed in. Their use is governed by your own agreements with Anthropic and OpenAI.").font(.caption).foregroundStyle(.secondary) }
        }.formStyle(.grouped)
            .sheet(isPresented: $showLicences) { LicencesView(app: app) }
            .sheet(isPresented: $showPrivacy) { TextSheet(title: "What leaves this device", text: privacyCopy) }
    }
}

@MainActor struct LicencesView: View {
    let app: AppModel
    @State private var text = "Licences could not be loaded. Reinstall VoxClip."
    var body: some View {
        TextSheet(title: "Licences", text: text).task {
            let candidates = [Bundle.main.resourceURL?.appendingPathComponent("THIRD_PARTY_NOTICES.md"), app.shared?.root.deletingLastPathComponent().appendingPathComponent("THIRD_PARTY_NOTICES.md")]
            for case let url? in candidates { if let content = try? String(contentsOf: url, encoding: .utf8) { text = content; break } }
            await app.modelLibrary.load()
            struct Catalogue: Decodable {
                struct Model: Decodable {
                    let id: String
                    let displayName: String
                    let license: String
                    let attribution: String
                    let citation: String?
                }
                let models: [Model]
            }
            if let shared = app.shared,
               let data = try? Data(contentsOf: shared.root.appendingPathComponent("catalog/transcription-models.json")),
               let catalogue = try? JSONDecoder().decode(Catalogue.self, from: data),
               let installed = app.modelLibrary.installed {
                let entries = catalogue.models.filter { installed.contains($0.id) }.map { model in
                    "\(model.displayName) · \(model.license)\n\(model.attribution)" + (model.citation.map { "\n\($0)" } ?? "")
                }
                if !entries.isEmpty { text += "\n\nInstalled transcription models\n\n" + entries.joined(separator: "\n\n") }
            }
        }
    }
}

@MainActor struct TextSheet: View {
    let title: String
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading) { Text(title).font(.title2); ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }; HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) } }.padding(24).frame(width: 640, height: 480)
    }
}
