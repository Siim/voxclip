import SwiftUI
import VoxClipCore

@MainActor @Observable final class SkillsSettingsModel {
    struct Draft: Identifiable {
        var id = UUID()
        let markdown: String
        var paid = false
        var title: String { SkillLibrary.draftName(markdown) ?? "New skill" }
    }

    private(set) var store: SkillEditorStore?
    private(set) var library = SkillLibrary(shipped: [:], creator: [:])
    private(set) var selected: String?
    private(set) var isEditing = false
    private(set) var versions: [SkillEditorStore.Version] = []
    private(set) var error: String?
    private(set) var revision = 0
    private(set) var drafts: [Draft] = []
    private var paidDraft: UUID?
    /// Paid drafts whose file couldn't be written: their text is only here, until it is stored, saved or discarded (R6).
    private var unstored: Set<UUID> = []
    private var edits: [String: String] = [:]
    var markdown = ""
    var search = ""
    var matches: [SkillLibrary.Entry] { library.search(search) }
    var entry: SkillLibrary.Entry? { library.entries.first { $0.name == selected } }
    var hasUnsaved: Bool { isEditing && (selected == nil || entry?.markdown != markdown) }
    func isUnsaved(_ name: String) -> Bool { selected == name ? hasUnsaved : edits[name] != nil }

    func load(_ store: SkillEditorStore) {
        self.store = store
        library = store.library()
        for draft in store.paidDrafts() where paidDraft != draft.id && !drafts.contains(where: { $0.id == draft.id }) {
            drafts.append(Draft(id: draft.id, markdown: draft.markdown, paid: true))
        }
    }

    func openDraft(_ text: String, paid: Bool = false) {
        parkDraft()
        search = ""
        selected = nil
        isEditing = true
        markdown = text
        versions = []
        error = nil
        if paid {
            let id = UUID()
            paidDraft = id
            unstored.insert(id)
            storePaidDraft(id)
        }
    }

    /// Writes a paid draft that isn't on disk yet, as it reads now.
    private func storePaidDraft(_ id: UUID) {
        guard let store, unstored.contains(id), let text = paidDraft == id ? markdown : drafts.first(where: { $0.id == id })?.markdown else { return }
        perform {
            try store.keepPaidDraft(id, markdown: text)
            unstored.remove(id)
            if paidDraft == id { error = nil }
        }
    }

    /// A paid draft that still can't be written after one more try. Each is given once, by its ID in `shown`.
    func unstoredPaidDraft(shown: inout Set<String>) -> UUID? {
        for id in unstored { storePaidDraft(id) }
        return unstored.first { shown.insert($0.uuidString).inserted }
    }

    /// Opens a paid draft in the editor with why it isn't stored.
    func show(_ id: UUID) {
        if paidDraft != id { reopenDraft(id) }
        storePaidDraft(id)
    }

    private func forgetPaidDraft(_ id: UUID) throws {
        if unstored.contains(id) { unstored.remove(id) } else { try store?.removePaidDraft(id) }
    }

    func open(_ name: String) {
        guard let entry = library.entries.first(where: { $0.name == name }) else { return }
        parkDraft()
        selected = name
        markdown = edits.removeValue(forKey: name) ?? entry.markdown
        isEditing = true
        versions = []
        error = entry.reason
        perform { versions = try store?.history(name) ?? [] }
    }

    func closeEditor() {
        parkDraft()
        clearEditor()
    }

    func reopenDraft(_ id: Draft.ID) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        let draft = drafts.remove(at: index)
        openDraft(draft.markdown)
        if draft.paid { paidDraft = id }
    }

    func discardDraft(_ id: Draft.ID) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        perform {
            if drafts[index].paid { try forgetPaidDraft(id) }
            drafts.remove(at: index)
        }
    }

    func discardEdit(_ name: String) {
        edits.removeValue(forKey: name)
        if selected == name { discardCurrentDraft() }
    }

    func discardCurrentDraft() {
        perform {
            let name = selected
            if let paidDraft { try forgetPaidDraft(paidDraft) }
            clearEditor()
            if let name { open(name) }
        }
    }

    private func parkDraft() {
        guard hasUnsaved else { return }
        if let selected { edits[selected] = markdown }
        else { drafts.append(Draft(id: paidDraft ?? UUID(), markdown: markdown, paid: paidDraft != nil)) }
        paidDraft = nil
    }

    private func clearEditor() {
        paidDraft = nil
        isEditing = false
        selected = nil
        markdown = ""
        versions = []
        error = nil
    }

    func save() {
        guard let store else { return }
        perform {
            let name = try store.save(markdown, editing: selected, creating: selected == nil)
            if let paidDraft { try forgetPaidDraft(paidDraft) }
            clearEditor()
            refresh(store)
            if !matches.contains(where: { $0.name == name }) { search = "" }
            open(name)
        }
    }

    func setPreference(_ entry: SkillLibrary.Entry, enabled: Bool, starred: Bool) {
        guard let store else { return }
        perform {
            try store.setPreference(entry.name, .init(enabled: enabled, starred: starred))
            refresh(store)
        }
    }

    func restore(_ version: Int) {
        guard !hasUnsaved, let store, let selected else { return }
        perform {
            try store.restore(selected, version: version)
            clearEditor()
            refresh(store)
            open(selected)
        }
    }

    func reset() {
        guard !hasUnsaved, let store, let selected else { return }
        perform {
            try store.reset(selected)
            clearEditor()
            refresh(store)
            open(selected)
        }
    }

    /// Frame 7: each approved learning's passage in the open recipe, as a note beside its line. VoiceOver hears `spoken`.
    struct LearnedNote: Identifiable, Equatable { let id: String; let text: String; let spoken: String }

    func learnedNotes(_ learnings: [Learning], now: Date = Date()) -> [LearnedNote] {
        guard isEditing, let selected else { return [] }
        return AgentLearning.learnedNotes(markdown, skill: selected, learnings: learnings).map { note in
            let day = AgentLearning.learnedDay(approvedAt: note.approvedAt, now: now)
            return LearnedNote(id: note.id, text: "Line \(note.line): \(note.passage)  \(AgentLearning.learnedLabel(approvedAt: note.approvedAt, now: now))",
                               spoken: "Line \(note.line): \(note.passage) Learned, approved \(day).")
        }
    }

    func dateLabel(_ date: Date?) -> String {
        guard let date else { return "" }
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: Date())).day ?? 0
        return days <= 0 ? "today" : "\(days)d"
    }

    private func refresh(_ store: SkillEditorStore) {
        library = store.library()
        revision += 1
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch let issue as SkillEditorStore.EditError { error = issue.message }
        catch { self.error = "VoxClip couldn't update the skill library." }
    }
}

@MainActor struct SkillsSettings: View {
    let app: AppModel
    private var model: SkillsSettingsModel { app.skillsSettings }

    var body: some View {
        @Bindable var model = model
        Form {
            HStack {
                TextField("Search skills", text: $model.search, prompt: Text("Search skills"))
                    .accessibilityIdentifier("voxclip.settings.skills.search")
                Button("New skill", systemImage: "plus") { model.openDraft(SkillEditorStore.template) }
                    .disabled(model.store == nil)
            }
            if model.store == nil { Text("The skill library is unavailable.").foregroundStyle(.secondary) }
            if model.isEditing && (model.selected == nil || !model.matches.contains { $0.name == model.selected }) {
                Section(model.selected ?? "New skill · Unsaved") { editor(model.entry) }
            }
            ForEach(model.drafts) { draft in
                HStack {
                    Button("\(draft.title) · Unsaved") { model.reopenDraft(draft.id) }
                    Spacer()
                    Button("Discard draft") { model.discardDraft(draft.id) }
                }
                .buttonStyle(.borderless)
            }
            if let error = model.error, !model.isEditing { Text(error).font(.caption).foregroundStyle(.secondary) }
            if model.matches.isEmpty && !model.search.isEmpty { Text("No matching skills").foregroundStyle(.secondary) }
            ForEach(SkillLibrary.Category.allCases, id: \.self) { category in
                let entries = model.matches.filter { $0.category == category }
                if !entries.isEmpty {
                    Section(category.rawValue) {
                        ForEach(entries) { entry in
                            row(entry)
                            if model.selected == entry.name && model.isEditing { editor(entry) }
                            else if model.isUnsaved(entry.name) {
                                Button("Discard draft") { model.discardEdit(entry.name) }
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if let shared = app.shared { model.load(SkillEditorStore(shared: shared.root, data: app.locations.root)) }
        }
    }

    private func row(_ entry: SkillLibrary.Entry) -> some View {
        let version = entry.isOverride ? "v\(((try? model.store?.history(entry.name))?.first?.number ?? 0) + 1) · yours" : "shipped"
        let availability = entry.preference.enabled ? version : "\(version) · off"
        let state = model.isUnsaved(entry.name) ? "\(availability) · Unsaved" : availability
        return HStack(spacing: 10) {
            Toggle("Enable \(entry.name)", isOn: Binding(get: { entry.preference.enabled }, set: { enabled in
                model.setPreference(entry, enabled: enabled, starred: entry.preference.starred)
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            Button {
                if model.selected == entry.name { model.closeEditor() } else { model.open(entry.name) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).fontWeight(.semibold) + Text("  \(state)").foregroundStyle(.secondary)
                    Text(entry.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(entry.name), \(state), \(entry.description)")
            .accessibilityIdentifier("voxclip.settings.skills.\(entry.name)")
            Button {
                model.setPreference(entry, enabled: entry.preference.enabled, starred: !entry.preference.starred)
            } label: {
                Image(systemName: entry.preference.starred ? "star.fill" : "star")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(entry.preference.starred ? "Unstar \(entry.name)" : "Star \(entry.name)")
            Text(model.dateLabel(model.store?.modified(entry))).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func editor(_ entry: SkillLibrary.Entry?) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $model.markdown)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 160)
                .accessibilityLabel("Skill Markdown")
            ForEach(model.learnedNotes(app.learnings.learnings)) { note in
                Text(note.text)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(note.spoken)
                    .accessibilityIdentifier("voxclip.skills.learned.\(note.id)")
            }
            if let entry, !entry.bases.isEmpty {
                Text("extends: \(entry.bases.joined(separator: ", "))").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if !model.versions.isEmpty || entry?.hasShipped == true {
                HStack {
                    Text("Versions:").foregroundStyle(.secondary)
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(model.versions) { version in
                                Button("v\(version.number) \(model.dateLabel(version.modified))") { model.restore(version.number) }
                                    .disabled(model.hasUnsaved)
                                    .accessibilityLabel("Restore version \(version.number)")
                            }
                            if entry?.hasShipped == true { Text("Shipped").foregroundStyle(.secondary) }
                        }
                    }
                }
                .font(.caption)
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently) }
            HStack {
                if entry?.hasShipped == true {
                    Button("Reset to shipped") { model.reset() }.disabled(entry?.isOverride != true || model.hasUnsaved)
                }
                Spacer()
                Button("Close editor") { model.closeEditor() }
                if model.hasUnsaved { Button("Discard draft") { model.discardCurrentDraft() } }
                Button("Save") { model.save() }.buttonStyle(.borderedProminent)
            }
        }
    }
}
