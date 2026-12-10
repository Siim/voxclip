import Foundation
import VoxClipCore

/// The editor's clip style card and caption pick state (design.md §6.6).
@MainActor @Observable final class ClipStyleState {
    var kitNotice: String?
    /// The card was reopened from the status bar after a choice.
    var reopened = false
    var picking = false
    var error: String?
    /// The inline send confirmation of Pick styles, in the Captions panel.
    let confirmation = ConnectorConfirmation()
    @ObservationIgnored var task: Task<Void, Never>?
}

/// shared/data/clip-styles.json, read once per shared root.
@MainActor enum ClipStyleCatalogCache {
    private static var cached: (root: URL, catalog: ClipStyleCatalog)?
    static func catalog(_ shared: SharedResources?) -> ClipStyleCatalog? {
        guard let shared else { return nil }
        if let cached, cached.root == shared.root { return cached.catalog }
        guard let catalog = try? ClipStyleCatalog.load(shared: shared) else { return nil }
        cached = (shared.root, catalog)
        return catalog
    }
}

extension CaptionStyle {
    /// "Roboto Black": the family and the weight's name, as the clip style card's Captions row shows the font.
    var fontName: String {
        let weights = [100: "Thin", 200: "ExtraLight", 300: "Light", 400: "Regular", 500: "Medium", 600: "SemiBold", 700: "Bold", 800: "ExtraBold", 900: "Black"]
        let weight = weights[font.weight] ?? "\(font.weight)"
        return weight == "Regular" ? font.family : "\(font.family) \(weight)"
    }
}

extension EditorModel {
    var clipStyles: ClipStyleCatalog? { ClipStyleCatalogCache.catalog(app.shared) }

    /// Settings' default clip style (`clipStyle.default`), if the user ever chose one.
    var savedClipStyle: ClipStyle? {
        guard let value = app.settings.values["clipStyle.default"], let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(ClipStyle.self, from: data)
    }

    /// What the card shows: the project's clip style, else the one a new project starts with (nothing is stored until
    /// the user chooses).
    var cardClipStyle: ClipStyle? {
        project.clipStyle ?? defaultStyleKit?.clipStyle ?? clipStyles?.initial(saved: savedClipStyle)
    }

    var defaultStyleKit: StyleKit? {
        guard let library = try? app.openStyleKitLibrary(), let id = library.defaultID else { return nil }
        return try? library.kit(id: id)
    }

    var latestStyleKit: StyleKit? {
        guard let snapshot = project.styleKit, let library = try? app.openStyleKitLibrary(),
              let kit = try? library.kit(id: snapshot.id), kit.isNewer(than: snapshot) else { return nil }
        return kit
    }

    func styleKitUpdateBlockReason(_ kit: StyleKit?) -> String? {
        kit?.look != nil && activeClip == nil ? "Select a clip to update it" : nil
    }

    func updateToLatestStyleKit() {
        guard capabilities.edit, let snapshot = project.styleKit, let kit = latestStyleKit,
              styleKitUpdateBlockReason(kit) == nil else { return }
        do {
            let updated = try applyStyleKit(kit)
            let notice = kit.updateNotice(from: snapshot, before: project, after: updated)
            replace(updated, name: "Update to latest kit")
            clipStyleState.kitNotice = notice
        } catch { clipStyleState.kitNotice = error.localizedDescription }
    }

    private func applyStyleKit(_ kit: StyleKit) throws -> Project {
        let looks = kit.look == nil ? nil : try app.shared.map { try ClipLookLibrary.load(shared: $0) }
        return try kit.applying(to: project, captionStyles: Set(app.styles.map(\.id)), looks: looks)
    }

    /// The card shows once above the clip list, the first time the project has clips, until the user chooses; the
    /// status bar item reopens it. A read-only project never shows it: every control on it changes the project.
    /// Until the creator chooses who makes the clips, card A asks that instead; in Claude mode the card shows only when
    /// reopened, since Claude decides the rest.
    var showsClipStyleCard: Bool {
        guard capabilities.edit, clipStyles != nil, !showsClipsModeCard else { return false }
        return clipStyleState.reopened || (!claudeModeOn && project.clipStyle == nil && !project.edits.clips.isEmpty)
    }

    func chooseClipPreset(_ id: ClipStylePresetID, collapse: Bool = true) {
        guard let clipStyles else { return }
        // Presets have no tone: a chip keeps the card's Tone (design.md §6.6).
        var style = clipStyles.style(for: id, mine: savedClipStyle)
        if id != .mine, let tone = cardClipStyle?.tone { style.tone = tone }
        commitClipStyle(style, name: "Choose clip style", collapse: collapse)
    }

    /// A row on the card changed: the style becomes the user's own ("My style").
    func updateClipStyle(_ change: (inout ClipStyle) -> Void) {
        guard var style = cardClipStyle else { return }
        change(&style)
        style.preset = .mine
        commitClipStyle(style, name: "Change clip style", collapse: false)
    }

    func setClipCaptions(_ choice: ClipCaptionChoice) {
        guard let style = cardClipStyle else { return }
        var next = style.fixingCaptions(choice)
        next.preset = .mine
        commitClipStyle(next, name: "Change clip style", collapse: false, pinsOpenClip: true)
    }

    /// Done: keeps what the card shows, storing it if the user had not chosen yet.
    func collapseClipStyleCard() {
        if capabilities.edit, project.clipStyle == nil {
            if let kit = defaultStyleKit {
                do {
                    replace(try applyStyleKit(kit), name: "Choose clip style")
                } catch { clipStyleState.kitNotice = error.localizedDescription; return }
            } else if let style = cardClipStyle {
                commitClipStyle(style, name: "Choose clip style", collapse: true)
            }
        }
        clipStyleState.reopened = false
    }

    func reopenClipStyleCard() {
        guard capabilities.edit else { return }
        clipStyleState.reopened = true
        onNeedsSidebar?()
    }

    private func commitClipStyle(_ style: ClipStyle, name: String, collapse: Bool, pinsOpenClip: Bool = false) {
        guard capabilities.edit, (try? style.validate()) != nil else { return }
        var next = project
        next.clipStyle = style
        if let fixed = style.fixedCaptionStyle, fixed == "off" || app.styles.contains(where: { $0.id == fixed }) {
            if fixed != "off", next.captions.styleId != "off" { lastStyleId = fixed }
            next.captions.styleId = fixed
            // The card's Captions row while a clip is open: the style is also that clip's own (design.md §6.6).
            if pinsOpenClip, let clip = activeClip {
                next.clipStyle = style.choosingCaptionStyle(fixed, forClip: clip.id, current: project.captionSettings(forClip: clip.id))
            }
        }
        if next != project { replace(next, name: name) }
        // Settings keeps the style without its picks (settings schema `clipStyle.default`).
        if let data = try? JSONEncoder().encode(style), case .object(var value)? = try? JSONDecoder().decode(JSONValue.self, from: data) {
            value["captionPicks"] = nil
            app.set("clipStyle.default", .object(value))
        }
        do {
            let library = try app.openStyleKitLibrary()
            if library.defaultID == StyleKit.migrationID, var kit = try library.kit(id: StyleKit.migrationID), kit.clipStyle != style.settingsDefault {
                kit.clipStyle = style.settingsDefault
                _ = try library.update(kit)
                app.styleKitRevision += 1
            }
        } catch { clipStyleState.kitNotice = error.localizedDescription }
        if collapse { clipStyleState.reopened = false }
    }

    // MARK: Each clip's caption look

    /// Where the open clip's captions come from, for the Captions panel's line (design.md §6.6).
    enum CaptionSource: Equatable {
        /// The clip's own pick: "This clip: Bold Pop · Claude's pick" or "· your pick".
        case clip(styleId: String, byClaude: Bool, reason: String)
        /// The project's captions, which every clip without a pick follows.
        case projectDefault
    }

    /// Nil on the full take, which always renders with the project's captions.
    var activeCaptionSource: CaptionSource? {
        guard let id = activeClip?.id else { return nil }
        guard let pick = project.clipStyle?.captionPick(forClip: id) else { return .projectDefault }
        return .clip(styleId: pick.styleId, byClaude: pick.by == .ai, reason: pick.reason)
    }

    /// "This clip: Bold Pop · Claude's pick", "This clip: Off · your pick" or "Project default".
    var activeCaptionSourceText: String? {
        switch activeCaptionSource {
        case nil: return nil
        case .projectDefault: return "Project default"
        case .clip(let styleId, let byClaude, _):
            let name = styleId == "off" ? "Off" : app.styles.first { $0.id == styleId }?.name ?? styleId
            return "This clip: \(name) · " + (byClaude ? "Claude's pick" : "your pick")
        }
    }

    /// Follow the project default again: drops the open clip's own pick, as one undo step.
    func useProjectCaptions() {
        guard capabilities.edit, let id = activeClip?.id, var style = project.clipStyle, style.captionPicks[id] != nil else { return }
        style.captionPicks[id] = nil
        var next = project
        next.clipStyle = style
        replace(next, name: "Use project captions")
    }

    // MARK: Claude picks the caption style

    /// Every clip, kept and suggested, with its edited words, for the pick request.
    var captionPickClips: [CaptionPickClip] {
        let cut = Set(project.edits.cutWordIds)
        return (keptClips + suggestedClips).compactMap { clip in
            guard let lower = index(clip.startWordId), let upper = index(clip.endWordId), lower <= upper else { return nil }
            let text = words[lower...upper].filter { $0.kind == .word && !cut.contains($0.id) }.map(text).joined(separator: " ")
            return CaptionPickClip(id: clip.id, title: clip.title, seconds: editedDuration(clip), text: text)
        }
    }

    /// Pick styles is offered only when it can run: captions are Auto, there are clips, an AI is chosen and nothing
    /// else holds the project's AI lease.
    var canPickCaptionStyles: Bool {
        guard capabilities.ai, findConnector != nil, let style = project.clipStyle, case .auto = style.captions else { return false }
        return !project.edits.clips.isEmpty && !clipStyleState.picking
    }

    /// Clips without a pick yet; Pick styles reads "Pick styles for 3 clips".
    var unpickedClipCount: Int {
        let picks = project.clipStyle?.captionPicks ?? [:]
        return project.edits.clips.filter { picks[$0.id] == nil }.count
    }

    func pickCaptionStyles() {
        guard canPickCaptionStyles, let shared = app.shared, let clipStyles, let style = project.clipStyle,
              let provider = findConnector, let lease = llmRuns.acquire() else { return }
        let runs = llmRuns, state = clipStyleState, snapshot = project
        let clips = captionPickClips, library = app.styles
        let model = app.string("llm.model.\(provider.id)", fallback: provider.defaultModel ?? "")
        let connector = app.connector(provider.id)
        let wordCount = clips.reduce(0) { $0 + EditingPrimitives.splitWords($1.text).count }
        state.error = nil
        state.task?.cancel()
        state.task = Task { [self] in
            defer { state.picking = false; runs.release(lease) }
            do {
                guard try await app.authorizeConnectorRequest(provider, connector: connector, action: .pickCaptions, wordCount: wordCount,
                                                               confirmation: state.confirmation, verb: "Pick styles",
                                                               isCurrent: { [self] in !isLeaving && project == snapshot }) else { return }
                state.picking = true
                announce("Picking caption styles")
                let catalog = try LLMCatalog(shared: shared)
                let picker = CaptionPicker(runner: LLMRunner(keys: app.secrets, catalog: catalog, log: app.log), prompt: try CaptionPickPrompt.load(shared: shared), catalog: catalog)
                let result = try await picker.pick(style, clips: clips, library: library, styles: clipStyles, connector: connector, model: model, language: project.transcript?.language)
                try Task.checkCancellation()
                // A choice made while the request ran wins: only a still-Auto clip style takes the picks.
                guard capabilities.edit, let current = project.clipStyle, case .auto = current.captions else { return }
                var next = project
                next.clipStyle = current.pruned(clipIDs: Set(project.edits.clips.map(\.id))).recording(result.style.captionPicks)
                guard next != project else { return }
                replace(next, name: "Claude picked caption styles")
                let count = result.style.captionPicks.count
                announce(count == 1 ? "Picked a caption style for 1 clip" : "Picked caption styles for \(count) clips")
            } catch is CancellationError {} catch LLMError.cancelled {} catch {
                let message = await app.safeError(error, context: .clipStyle, messageContext: "ai:\(provider.label)")
                if !message.isEmpty { state.error = message }
            }
        }
    }

    // MARK: Status bar

    /// "Style: Auto · ≤60 s · 16:9+9:16" once the project has a clip style.
    /// In Claude mode, or until the creator chooses, the item names the mode instead (ClaudeMode.swift).
    var statusClipStyle: StatusItem? {
        if let mode = statusClaudeMode { return mode }
        guard let style = project.clipStyle, let clipStyles else { return nil }
        let text = style.summary(presetLabel: clipStyles.preset(style.preset).label)
        return StatusItem(kind: .clipStyle, parts: [StatusText(string: text)], dim: true,
                          spoken: text.replacingOccurrences(of: " · ", with: ", ").replacingOccurrences(of: "≤", with: "up to "),
                          help: capabilities.edit ? "Change how clips are made." : nil)
    }
}
