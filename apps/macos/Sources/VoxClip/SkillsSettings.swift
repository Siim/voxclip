import SwiftUI
import VoxClipCore

@MainActor @Observable final class SkillsSettingsModel {
    private(set) var store: SkillEditorStore?
    private(set) var library = SkillLibrary(shipped: [:], creator: [:])
    private(set) var selected: String?
    private(set) var isEditing = false
    private(set) var versions: [SkillEditorStore.Version] = []
    private(set) var error: String?
    private(set) var revision = 0
    var markdown = ""
    var search = ""
    var matches: [SkillLibrary.Entry] { library.search(search) }
    var entry: SkillLibrary.Entry? { library.entries.first { $0.name == selected } }

    func load(_ store: SkillEditorStore) {
        self.store = store
        library = store.library()
    }

    func openDraft(_ text: String) {
        search = ""
        selected = nil
        isEditing = true
        markdown = text
        versions = []
        error = nil
    }

    func open(_ name: String) {
        guard let entry = library.entries.first(where: { $0.name == name }) else { return }
        selected = name
        markdown = entry.markdown
        isEditing = true
        versions = []
        error = entry.reason
        perform { versions = try store?.history(name) ?? [] }
    }

    func closeEditor() {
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
        guard let store, let selected else { return }
        perform {
            try store.restore(selected, version: version)
            refresh(store)
            open(selected)
        }
    }

    func reset() {
        guard let store, let selected else { return }
        perform {
            try store.reset(selected)
            refresh(store)
            open(selected)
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
                Section(model.selected ?? "New skill") { editor(model.entry) }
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
        let state = entry.preference.enabled ? version : "\(version) · off"
        return HStack(spacing: 10) {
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
            Text(model.dateLabel(model.store?.modified(entry))).font(.caption).foregroundStyle(.secondary)
            Button {
                model.setPreference(entry, enabled: entry.preference.enabled, starred: !entry.preference.starred)
            } label: {
                Image(systemName: entry.preference.starred ? "star.fill" : "star")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(entry.preference.starred ? "Unstar \(entry.name)" : "Star \(entry.name)")
            Toggle("Enable \(entry.name)", isOn: Binding(get: { entry.preference.enabled }, set: { enabled in
                model.setPreference(entry, enabled: enabled, starred: entry.preference.starred)
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
    }

    private func editor(_ entry: SkillLibrary.Entry?) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $model.markdown)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 160)
                .accessibilityLabel("Skill Markdown")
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
                    Button("Reset to shipped") { model.reset() }.disabled(entry?.isOverride != true)
                }
                Spacer()
                Button("Close editor") { model.closeEditor() }
                Button("Save") { model.save() }.buttonStyle(.borderedProminent)
            }
        }
    }
}
