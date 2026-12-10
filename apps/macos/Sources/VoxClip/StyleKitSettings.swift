import AppKit
import SwiftUI
import VoxClipCore

extension AppModel {
    func openStyleKitLibrary() throws -> StyleKitLibrary {
        _ = styleKitRevision
        let library = StyleKitLibrary(data: locations.root)
        if library.defaultID == nil, let catalog = ClipStyleCatalogCache.catalog(shared) {
            let saved = settings.values["clipStyle.default"].flatMap { value in
                (try? JSONEncoder().encode(value)).flatMap { try? JSONDecoder().decode(ClipStyle.self, from: $0) }
            }
            try library.migrate(catalog.initial(saved: saved))
        }
        return library
    }
}

@MainActor struct StyleKitSettings: View {
    let app: AppModel
    @State private var entries: [StyleKit] = []
    @State private var selection: StyleKit?
    @State private var defaultID: String?
    @State private var search = ""
    @State private var kitName = ""
    @State private var musicTaste = ""
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search style kits", text: $search)
                Button("+ New kit", action: create)
                Button("Import…", action: importKit)
            }
            ForEach(entries.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.id.contains(search) }) { kit in
                Button { select(kit) } label: {
                    HStack {
                        Text(kit.name).fontWeight(selection?.id == kit.id ? .semibold : .regular)
                        if kit.id == defaultID { Text("Default").foregroundStyle(.secondary) }
                        Spacer()
                        Text(kit.summary).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.buttonStyle(.plain)
            }
            if let kit = selection { details(kit) }
            if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(20)
        .task { run { _ in } }
    }

    private func details(_ kit: StyleKit) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("@\(kit.id) · Version \(kit.version)").font(.caption.monospaced()).foregroundStyle(.secondary)
            TextField("Kit name", text: $kitName)
            TextField("Music taste", text: $musicTaste)
            LabeledContent("Captions", value: kit.clipStyle.captions.raw)
            LabeledContent("Shape and length", value: "\(kit.clipStyle.shapes.map(\.rawValue).joined(separator: ", ")) · \(kit.clipStyle.maxLengthSec) s")
            LabeledContent("Look", value: kit.look ?? "Not set")
            LabeledContent("Title and motion", value: [kit.titleTemplateId, kit.motionTemplateId].compactMap { $0 }.joined(separator: " · "))
            LabeledContent("Sound effects", value: kit.soundEffectIds?.joined(separator: ", ") ?? "Not set")
            LabeledContent("Intro and outro", value: [kit.intro, kit.outro].compactMap { $0 }.joined(separator: " · "))
            let effects = Self.savedEffects(kit)
            if !effects.isEmpty {
                Text("Saved effects").font(.headline)
                ForEach(effects, id: \.kind) { effect in
                    LabeledContent(effect.kind, value: effect.details)
                }
            }
            HStack {
                Button("Save changes") {
                    run { library in
                        let result = try Self.save(kit, name: kitName, music: musicTaste, in: library)
                        select(result.kit)
                        kitName = result.name
                        notice = result.notice
                    }
                }.disabled(kitName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Duplicate") {
                    run { library in
                        var copy = kit
                        copy.id = "kit-" + UUID().uuidString.lowercased()
                        copy.name = String(kit.name.prefix(75)) + " copy"
                        copy.version = 1
                        try library.save(copy)
                        select(copy)
                    }
                }
                Button("Set as default") { run { try $0.setDefault(id: kit.id) } }.disabled(kit.id == defaultID)
                Button("Export…") { export(kit) }
                Button("Delete", role: .destructive) { run { try $0.remove(id: kit.id); selection = nil } }
                    .disabled(entries.count < 2).help(entries.count < 2 ? "Keep at least one style kit." : "Delete this style kit.")
            }
        }
    }

    private func run(onError: (Error) -> String = { $0.localizedDescription }, _ action: (StyleKitLibrary) throws -> Void) {
        do {
            let library = try app.openStyleKitLibrary()
            notice = nil
            try action(library)
            entries = library.list()
            defaultID = library.defaultID
            app.styleKitRevision += 1
        } catch { notice = onError(error) }
    }

    static func save(_ loaded: StyleKit, name: String, music: String, in library: StyleKitLibrary) throws
        -> (kit: StyleKit, name: String, notice: String?) {
        var next = loaded
        next.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        next.musicTaste = music.isEmpty ? nil : music
        do {
            let saved = try library.update(next)
            return (saved, saved.name, nil)
        } catch let error as StyleKitError where error.field == "version" {
            guard let latest = try library.kit(id: loaded.id), latest.version != loaded.version else { throw error }
            return (latest, name, "This kit changed elsewhere. Reloaded it.")
        }
    }

    struct SavedEffect {
        let kind: String
        let details: String
    }

    static func savedEffects(_ kit: StyleKit) -> [SavedEffect] {
        func display(_ value: JSONValue?) -> String? {
            switch value {
            case .string(let text): return text.isEmpty ? nil : text
            case .number(let number): return number.formatted(.number.grouping(.never))
            default: return nil
            }
        }
        let fields = [("position", "Position", ""), ("animation", "Animation", ""), ("scale", "Scale", "×"),
                      ("template", "Template", ""), ("look", "Look", ""), ("amount", "Amount", "%"),
                      ("id", "Sound", ""), ("gainDb", "Gain", " dB")]
        return (kit.effectTemplates ?? [:]).sorted { $0.key < $1.key }.compactMap { key, template in
            guard case .object(let values) = template else { return nil }
            var details = [display(values["text"])].compactMap { $0 }
            details += fields.compactMap { key, label, unit in display(values[key]).map { "\(label): \($0)\(unit)" } }
            if case .array(let keyframes) = values["keyframes"] {
                let scales = keyframes.compactMap { frame -> String? in
                    guard case .object(let values) = frame else { return nil }
                    return display(values["scale"]).map { "\($0)×" }
                }
                if !scales.isEmpty { details.append("Scales: \(scales.joined(separator: " → "))") }
            }
            let kind = key.prefix(1).uppercased() + key.dropFirst().replacingOccurrences(of: "-", with: " ")
            return SavedEffect(kind: kind, details: details.isEmpty ? "No details saved" : details.joined(separator: " · "))
        }
    }

    private func select(_ kit: StyleKit) { selection = kit; kitName = kit.name; musicTaste = kit.musicTaste ?? "" }

    private func create() {
        run { library in
            guard let id = library.defaultID, let base = try library.kit(id: id) else { return }
            let kit = StyleKit(id: "kit-" + UUID().uuidString.lowercased(), name: "New kit", clipStyle: base.clipStyle)
            try library.save(kit)
            search = ""
            select(kit)
        }
    }

    private func importKit() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in run(onError: Self.importErrorMessage) { select(try $0.importing(contentsOf: url)) } }
        }
    }

    static func importErrorMessage(_ error: Error) -> String {
        var field = (error as? StyleKitError)?.field
        if case .projectUnreadable(let path)? = error as? VoxClipError { field = path }
        let detail = switch field {
        case "clipStyle.maxLengthSec": "clip length must be 5–600 s."
        case "name": "kit name must be 1–80 characters with no control characters."
        case "musicTaste": "music taste must be text of at most 1,000 characters."
        case "file size": "the file must be 256 KiB or smaller."
        case "JSON": "the file does not contain valid kit JSON."
        case let path?: "check the \(path.prefix(80)) field."
        case nil: "the file could not be read."
        }
        return "Couldn't import this kit: \(detail)"
    }

    private func export(_ kit: StyleKit) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = kit.id + ".voxclipkit"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in run { _ in try kit.data().write(to: url, options: .atomic) } }
        }
    }
}
