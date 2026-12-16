import SwiftUI
import VoxClipCore

@MainActor struct AgentChatComposer: View {
    @Bindable var chat: AgentChatViewModel
    @FocusState private var focused: Bool
    @State private var menu: Options?
    @State private var selection: TextSelection?

    private enum Options { case mode, agent }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if focused && chat.skillPickerOpen { skillList }
            else if let query = mention, !matches(query).isEmpty || !chat.styleKitMatches(query).isEmpty { mentionList(query) }
            if !chat.attachments.isEmpty { attachedContexts }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    messageBox
                    Text("⇧-click the timeline to drop a time into the message")
                        .font(.caption2).foregroundStyle(DesignValues.marginMeta)
                }
                if chat.composerStop != nil {
                    Button(chat.composerStopLabel) { chat.stopFromComposer() }.controlSize(.small)
                        .help(chat.composerStopHelp)
                        .accessibilityLabel(chat.composerStopLabel)
                }
                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title3)
                }
                .buttonStyle(.plain)
                .disabled(chat.draftReason != nil)
                .accessibilityLabel(chat.isRunning ? "Queue message" : "Send message")
            }
            if let reason = chat.disabledReason { unavailable(reason) }
            if let approval = chat.approvalBanner { keyApproval(approval) }
            if case .failed(let reason) = chat.status {
                Text(reason).font(.caption).foregroundStyle(DesignValues.marginDecision)
            } else if case .modelUnavailable(let reason) = chat.status {
                Text(reason).font(.caption).foregroundStyle(DesignValues.marginDecision)
            }
            optionRow
            if let menu { options(menu) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: chat.editor.app.skillsSettings.revision) { _, _ in chat.refreshSkills() }
        .onChange(of: chat.focusRevision, initial: true) { _, revision in
            if revision != 0 { focused = true }
        }
        .onChange(of: focused) { _, value in
            if value { chat.editor.focusedPane = .panel }
        }
        .onChange(of: chat.modeMenuRevision, initial: true) { _, _ in
            if chat.consumeModeMenuRequest() { toggle(.mode) }
        }
        .task(id: chat.endpoint) { await chat.refreshProviders() }
    }

    private var messageBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            let aim = chat.aimLabel(chat.currentAim)
            if aim != nil || chat.chosenSkill != nil || chat.chosenStyleKit != nil {
                HStack(spacing: 5) {
                    if let aim { aimTag(aim) }
                    if let skill = chat.chosenSkill { skillTag(skill) }
                    if let kit = chat.chosenStyleKit {
                        Button { chat.removeStyleKit() } label: {
                            Label("@\(kit.mentionName)", systemImage: "xmark").font(.caption.monospaced()).padding(5)
                        }
                        .buttonStyle(.plain).marginCard(in: Capsule())
                        .accessibilityLabel("Remove style kit \(kit.name)")
                    }
                }
                .lineLimit(1)
                .padding([.top, .horizontal], 6)
            }
            if let note = chat.markSendNote {
                Text(note).font(.caption2).foregroundStyle(.secondary)
                    .padding([.top, .horizontal], 6)
            }
            if chat.currentAim.kind == .mark {
                Button("Undo mark") { chat.undoMark() }.buttonStyle(.plain).font(.caption2)
                    .padding([.top, .horizontal], 6)
            }
            field
        }
        .marginCard(in: RoundedRectangle(cornerRadius: 6))
    }

    private var field: some View {
        TextField(chat.placeholder, text: $chat.draft, selection: $selection, axis: .vertical)
            .font(.callout)
            .lineLimit(1...6)
            .textFieldStyle(.plain)
            .padding(6)
            .focused($focused)
            .disabled(chat.disabledReason != nil)
            .accessibilityIdentifier("voxclip.chat.composer")
            .onChange(of: selection) { _, value in
                let draft = chat.draft
                if let value, case .selection(let range) = value.indices,
                   range.lowerBound >= draft.startIndex, range.upperBound <= draft.endIndex,
                   let lower = range.lowerBound.samePosition(in: draft.utf16), let upper = range.upperBound.samePosition(in: draft.utf16) {
                    chat.draftSelection = NSRange(location: draft.utf16.distance(from: draft.utf16.startIndex, to: lower),
                                                  length: draft.utf16.distance(from: lower, to: upper))
                }
            }
            .onChange(of: chat.timeInsertionRevision) {
                if let span = chat.draftSelection, let range = Range(span, in: chat.draft) {
                    selection = TextSelection(insertionPoint: range.lowerBound)
                }
            }
            .onKeyPress(.upArrow) {
                if chat.moveStyleKitHighlight(-1) { return .handled }
                guard chat.skillPickerOpen else { return .ignored }
                chat.moveSkillHighlight(-1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                if chat.moveStyleKitHighlight(1) { return .handled }
                guard chat.skillPickerOpen else { return .ignored }
                chat.moveSkillHighlight(1)
                return .handled
            }
            .onKeyPress(keys: [.return], phases: [.down]) { press in
                if press.modifiers.contains(.shift) { return .ignored }
                if chat.skillPickerOpen { chat.pickHighlightedSkill(); return .handled }
                if chat.pickHighlightedStyleKit() { return .handled }
                send(steer: press.modifiers.contains(.command))
                return .handled
            }
            .onKeyPress(.escape) {
                if chat.skillPickerOpen { chat.dismissSkills(); return .handled }
                if chat.dismissMentions() { return .handled }
                switch chat.composerShortcut(escape: true, draftEmpty: chat.draft.isEmpty) {
                case .stop, .stopAndHold:
                    chat.stopFromComposer()
                    return .handled
                case .none:
                    return .ignored
                }
            }
    }

    private func aimTag(_ label: String) -> some View {
        let icon = switch chat.currentAim.kind {
        case .moment: "clock"
        case .mark: "rectangle.dashed"
        case .range: "arrow.left.and.right"
        case .words: "quote.opening"
        case .change: "scope"
        case .clip: "film"
        }
        return Button {
            chat.clearAim()
            focused = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(label).lineLimit(1)
                Image(systemName: "xmark").font(.caption2.weight(.semibold))
            }
            .font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .foregroundStyle(DesignValues.marginAim)
            .background(DesignValues.marginAimSurface, in: Capsule())
            .overlay { Capsule().strokeBorder(DesignValues.marginEdge, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear aim: \(label)")
        .accessibilityAction(named: Text("Undo mark")) { chat.undoMark() }
        .accessibilityIdentifier("voxclip.chat.aim")
    }

    private var skillList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    if chat.skillMatches.isEmpty { Text("No matching skills").font(.caption).foregroundStyle(.secondary) }
                    let favorites = chat.skillMatches.filter(\.preference.starred)
                    if !favorites.isEmpty {
                        Text("Starred").font(.caption).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                        ForEach(favorites) { entry in skillRow(entry).id(entry.name) }
                    }
                    ForEach(SkillLibrary.Category.allCases, id: \.self) { category in
                        let entries = chat.skillMatches.filter { $0.category == category && !$0.preference.starred }
                        if !entries.isEmpty {
                            Text(category.rawValue).font(.caption).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                            ForEach(entries) { entry in skillRow(entry).id(entry.name) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            .onChange(of: chat.highlightedSkill?.name) { _, name in
                if let name { proxy.scrollTo(name) }
            }
        }
        .accessibilityIdentifier("voxclip.chat.skills")
    }

    private func skillRow(_ entry: SkillLibrary.Entry) -> some View {
        Button {
            chat.pickSkill(entry)
            focused = true
        } label: {
            let highlighted = chat.highlightedSkill?.name == entry.name
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.callout)
                    .foregroundStyle(highlighted ? DesignValues.marginAim : DesignValues.marginInk)
                Text(entry.reason ?? entry.description).font(.caption)
                    .foregroundStyle(highlighted ? DesignValues.marginAim : DesignValues.marginMeta)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? DesignValues.marginAimSurface : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(DesignValues.marginEdge, lineWidth: highlighted ? 1 : 0) }
        }
        .buttonStyle(.plain)
        .disabled(entry.resolved == nil)
        .accessibilityAddTraits(chat.highlightedSkill?.name == entry.name ? .isSelected : [])
    }

    private func skillTag(_ skill: ResolvedSkill) -> some View {
        Button { chat.removeSkill() } label: {
            Label(skill.name, systemImage: "xmark").font(.caption).padding(5)
        }
        .buttonStyle(.plain)
        .foregroundStyle(DesignValues.marginInk)
        .marginCard(in: Capsule())
        .accessibilityLabel("Remove skill \(skill.name)")
    }

    private func unavailable(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(reason).font(.caption).foregroundStyle(.secondary)
            if !chat.editor.capabilities.writable {
                Button("Save a Copy…") { chat.editor.document.saveAs(nil) }
            } else if chat.shownProvider == nil {
                HStack {
                    Button("Set Up Claude Code…") { chat.setUp(.claudeCode) }
                    Button("Set Up Codex…") { chat.setUp(.codex) }
                }
                .disabled(chat.agentChangeReason != nil)
                if let busy = chat.agentChangeReason { Text(busy).font(.caption).foregroundStyle(.secondary) }
            } else if chat.connectorDisabledReason != nil {
                Button("Switch to Claude Code") { chat.switchToClaudeCode() }
                    .disabled(chat.agentChangeReason != nil)
                if let busy = chat.agentChangeReason { Text(busy).font(.caption).foregroundStyle(.secondary) }
            }
        }.controlSize(.small)
    }

    private func keyApproval(_ approval: AgentChatApproval) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Use your API key for this thread?").font(.callout.weight(.semibold))
            if let estimate = approval.estimatedUSD {
                let model = chat.modelName(of: approval)
                Text("\(approval.billing) · about \(EditorModel.makeItDollars(estimate.lowerBound))–\(EditorModel.makeItDollars(estimate.upperBound).dropFirst()) a turn on \(model).")
                    .font(.caption)
            } else {
                Text("\(approval.billing). The cost per turn depends on the model and how much it reads and writes.")
                    .font(.caption)
            }
            HStack {
                Button("Allow for This Thread") { Task { await chat.respond(approval, allow: true) } }
                    .disabled(chat.allowReason != nil)
                Button("Not Now") { Task { await chat.respond(approval, allow: false) } }
            }.controlSize(.small)
            if let reason = chat.allowReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(8)
        .marginCard(in: RoundedRectangle(cornerRadius: 6))
    }

    private var optionRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { modeButton; agentButton; Spacer(minLength: 0); capLine }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { HStack { modeButton; agentButton }; capLine }
            }
            if let reason = chat.agentChangeReason ?? chat.optionReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
        .controlSize(.small)
    }

    private var modeButton: some View {
        Button { toggle(.mode) } label: { optionLabel(modeTitle(chat.mode)) }
            .disabled(chat.optionReason != nil)
            .accessibilityLabel("Mode: \(modeTitle(chat.mode))")
    }

    private var agentButton: some View {
        Button { toggle(.agent) } label: { optionLabel(chat.agentLabel) }
            .disabled(chat.agentChangeReason != nil)
            .accessibilityLabel("Agent: \(chat.shownProvider?.choiceName ?? "No agent chosen")")
    }

    private func optionLabel(_ text: String) -> some View {
        HStack(spacing: 4) { Text(text); Image(systemName: "chevron.down").font(.caption2) }
    }

    @ViewBuilder private var capLine: some View {
        if let cap = chat.spendCap, let left = chat.capLeft {
            Text("Cap \(EditorModel.makeItDollars(cap)) · \(EditorModel.makeItDollars(left)) left")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func options(_ menu: Options) -> some View {
        switch menu {
        case .mode:
            HStack { modeOption(.propose); modeOption(.claude) }
        case .agent:
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(chat.providers) { provider in
                        ChatAction(title: "\(provider.choiceName) · \(chat.billing(provider))", reason: chat.providerReason(provider)) {
                            chat.selectProvider(provider)
                            self.menu = nil
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 140).scrollBounceBehavior(.basedOnSize)
        }
    }

    private func modeOption(_ mode: AgentThread.Mode) -> some View {
        ChatAction(title: "\(chat.mode == mode ? "✓ " : "")\(modeTitle(mode))", reason: chat.optionReason) {
            chat.setMode(mode)
            menu = nil
        }
    }

    private func modeTitle(_ mode: AgentThread.Mode) -> String { mode == .claude ? "Claude does it all" : "Propose" }

    private func toggle(_ option: Options) {
        menu = menu == option ? nil : option
        if menu == .agent { Task { await chat.refreshProviders(all: true) } }
    }

    private func send(steer: Bool = false) { Task { await chat.submitDraft(steer: steer) } }

    private var attachedContexts: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(Array(chat.attachments.enumerated()), id: \.offset) { _, context in
                    Button("\(chat.attachmentLabel(context)) ✕") { chat.remove(context) }
                        .controlSize(.small).accessibilityLabel("Remove \(chat.attachmentLabel(context))")
                }
            }
        }.scrollBounceBehavior(.basedOnSize)
    }

    private var mention: String? {
        focused ? chat.mentionQuery : nil
    }

    private func matches(_ query: String) -> [AgentChatViewModel.Mention] {
        Array(chat.mentions.filter { query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }.prefix(8))
    }

    private func mentionList(_ query: String) -> some View {
        let kits = chat.styleKitMatches(query)
        let highlighted = chat.highlightedStyleKit
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if !kits.isEmpty { Text("STYLE KITS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
                    ForEach(kits) { kit in
                        Button { chat.pickStyleKit(kit); focused = true } label: {
                            let aimed = highlighted?.id == kit.id
                            HStack(spacing: 6) {
                                Circle().fill(kit.id == chat.currentStyleKitID ? DesignValues.marginAim : Color.clear).frame(width: 5, height: 5)
                                Text("@\(kit.mentionName)").font(.caption.monospaced())
                                    .foregroundStyle(aimed ? DesignValues.marginAim : DesignValues.marginInk)
                                Text(kit.summary).font(.caption)
                                    .foregroundStyle(aimed ? DesignValues.marginAim : DesignValues.marginMeta).lineLimit(1)
                            }
                            .padding(.horizontal, 4)
                            .background(aimed ? DesignValues.marginAimSurface : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(DesignValues.marginEdge, lineWidth: aimed ? 1 : 0) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(chat.styleKitAccessibilityName(kit))
                        .accessibilityIdentifier("voxclip.chat.styleKit.\(kit.id)")
                        .id(kit.id)
                    }
                    ForEach(Array(matches(query).enumerated()), id: \.offset) { _, item in
                        Button(item.label) {
                            chat.attach(item.context)
                            if let at = chat.draft.lastIndex(of: "@") { chat.draft.removeSubrange(at...) }
                            focused = true
                        }.buttonStyle(.link)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160).scrollBounceBehavior(.basedOnSize)
            .onAppear { chat.styleKitListAppeared() }
            .onDisappear { chat.styleKitListDisappeared() }
            .onChange(of: highlighted?.id) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}
