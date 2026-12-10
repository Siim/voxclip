import Foundation

public struct StyleKit: Codable, Equatable, Sendable, Identifiable {
    public static let migrationID = "my-style"
    private static let maxBytes = 262_144
    public var id: String
    public var name: String
    public var version: Int
    public var clipStyle: ClipStyle
    public var look: String?
    public var titleTemplateId: String?
    public var motionTemplateId: String?
    public var musicTaste: String?
    public var soundEffectIds: [String]?
    public var intro: String?
    public var outro: String?
    public var effectTemplates: [String: JSONValue]?

    public init(id: String, name: String, clipStyle: ClipStyle) {
        self.id = id
        self.name = name
        self.version = 1
        self.clipStyle = clipStyle
        self.clipStyle.captionPicks = [:]
    }

    public var summary: String {
        ([clipStyle.captions.raw, look, musicTaste].compactMap { $0 } + ["\(clipStyle.maxLengthSec) s"]).joined(separator: " · ")
    }

    public var mentionName: String {
        let slug = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return slug.isEmpty ? id : slug
    }

    public func validate() throws {
        func check(_ condition: Bool, _ field: String) throws {
            if !condition { throw StyleKitError(field: field) }
        }
        try check(Self.validID(id), "id")
        try check(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.unicodeScalars.count <= 80 &&
                  name.rangeOfCharacter(from: .controlCharacters) == nil, "name")
        try check((1...Int(Int32.max)).contains(version), "version")
        try clipStyle.validate()
        try check(clipStyle.captionPicks.isEmpty, "clipStyle.captionPicks")
        for (field, value) in [("look", look), ("titleTemplateId", titleTemplateId), ("motionTemplateId", motionTemplateId),
                               ("intro", intro), ("outro", outro)] {
            if let value { try check(Self.validID(value) || field == "look" && ClipColorGrade.isPresetID(value), field) }
        }
        if let musicTaste { try check(musicTaste.unicodeScalars.count <= 1000, "musicTaste") }
        if let soundEffectIds {
            try check(soundEffectIds.count <= 32 && Set(soundEffectIds).count == soundEffectIds.count &&
                      soundEffectIds.allSatisfy(Self.validID), "soundEffectIds")
        }
        if let effectTemplates {
            try check(Set(effectTemplates.keys).isSubset(of: ["title", "overlay-text", "look", "zoom", "sound"]), "effectTemplates")
            for (key, value) in effectTemplates {
                guard case .object = value else { throw StyleKitError(field: "effectTemplates.\(key)") }
            }
        }
    }

    static func validID(_ value: String) -> Bool { value.utf8.count <= 80 && ClipStyle.isSlug(value) }

    static func read(contentsOf url: URL) throws -> Self {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() <= UInt64(maxBytes) else { throw StyleKitError(field: "file size") }
        try file.seek(toOffset: 0)
        return try read(file.read(upToCount: maxBytes + 1) ?? Data())
    }

    public static func read(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw StyleKitError(field: "file size") }
        let fields: [String: JSONValue]
        do {
            guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: data) else { throw StyleKitError(field: "JSON") }
            fields = object
        } catch { throw StyleKitError(field: "JSON") }
        let required = Set(["id", "name", "version", "clipStyle"])
        try Self.checkFields(fields, required: required,
                             optional: ["look", "titleTemplateId", "motionTemplateId", "musicTaste", "soundEffectIds", "intro", "outro", "effectTemplates"])
        if case .object(let style) = fields["clipStyle"] {
            let optional: Set<String> = [ClipStyle.CodingKeys.tone.rawValue]
            let required = Set(ClipStyle.CodingKeys.allCases.map(\.rawValue)).subtracting(optional)
            try Self.checkFields(style, required: required, optional: optional, prefix: "clipStyle.")
        }
        let value: Self
        do { value = try JSONDecoder().decode(Self.self, from: data) }
        catch DecodingError.keyNotFound(let key, let context) {
            throw StyleKitError(field: (context.codingPath + [key]).map(\.stringValue).joined(separator: "."))
        } catch DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
                DecodingError.dataCorrupted(let context) {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            throw StyleKitError(field: path.isEmpty ? "JSON" : path)
        }
        try value.validate()
        return value
    }

    public func data() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.maxBytes else { throw StyleKitError(field: "file size") }
        return bytes
    }

    private static func checkFields(_ fields: [String: JSONValue], required: Set<String>, optional: Set<String>, prefix: String = "") throws {
        if let missing = required.subtracting(fields.keys).sorted().first { throw StyleKitError(field: prefix + missing) }
        if let invalid = fields.keys.sorted().first(where: { !required.contains($0) && !optional.contains($0) || fields[$0] == .null }) {
            throw StyleKitError(field: prefix + invalid)
        }
    }

    public func recording(in project: Project) throws -> Project {
        try validate()
        var next = project
        next.styleKit = self
        return next
    }

    public func applying(to project: Project, captionStyles: Set<String>, clipID: String? = nil, looks: ClipLookLibrary? = nil) throws -> Project {
        var next = try recording(in: project)
        var style = clipStyle
        style.captionPicks = project.clipStyle?.captionPicks ?? [:]
        let caption = style.fixedCaptionStyle.flatMap { $0 == "off" || captionStyles.contains($0) ? $0 : nil }
        if let target = clipID ?? project.edits.activeClipId, project.edits.clips.contains(where: { $0.id == target }) {
            style.captions = project.clipStyle?.captions ?? .auto
            if let caption, style.captionPicks[target]?.styleId != caption || style.captionPicks[target]?.by != .user {
                style = style.choosingCaptionStyle(caption, forClip: target, current: project.captionSettings(forClip: target))
            } else if clipStyle.captions == .auto, isNewer(than: project.styleKit),
                      let previousCaption = project.styleKit?.clipStyle.fixedCaptionStyle,
                      style.captionPicks[target]?.styleId == previousCaption, style.captionPicks[target]?.by == .user {
                style.captionPicks.removeValue(forKey: target)
            }
            next.clipStyle = style
            if let look, let looks, looks.look(look) != nil {
                let amount = effectTemplates?["look"]?[ai: "amount"].aiInt ?? 100
                next = try ClipControlsProject.settingLookPreset(id: look, amount: amount, clipId: target, in: next, looks: looks)
            } else if let look, let choice = ClipLook(rawValue: look) {
                next = try ClipControlsProject.settingLook(choice, clipId: target, in: next)
            }
        } else {
            next.clipStyle = style
            if let caption { next.captions.styleId = caption }
        }
        return next
    }

    public func isNewer(than snapshot: Self?) -> Bool {
        guard let snapshot else { return false }
        return id == snapshot.id && version > snapshot.version
    }

    public func updateNotice(from snapshot: Self, before: Project, after: Project) -> String {
        let clipID = before.edits.activeClipId
        let captionsChanged = before.captionSettings(forClip: clipID).styleId != after.captionSettings(forClip: clipID).styleId
        let settingsChanged = before.clipStyle?.settingsDefault != after.clipStyle?.settingsDefault
        let lookChanged = ClipControlsProject.controls(for: clipID, in: before) != ClipControlsProject.controls(for: clipID, in: after)
        let summary = switch (captionsChanged, settingsChanged, lookChanged) {
        case (true, true, true): "Updated captions, clip settings and look."
        case (true, true, false): "Updated captions and clip settings."
        case (true, false, true): "Updated captions and look."
        case (true, false, false): "Updated captions."
        case (false, true, true): "Updated clip settings and look."
        case (false, true, false): "Updated clip settings."
        case (false, false, true): "Updated look."
        case (false, false, false): "Updated to \(name)."
        }
        var sentences = [summary]
        if titleTemplateId != snapshot.titleTemplateId || ["title", "overlay-text"].contains(where: { effectTemplates?[$0] != snapshot.effectTemplates?[$0] }) {
            let hasTitle = titleTemplateId != nil || effectTemplates?["title"] != nil || effectTemplates?["overlay-text"] != nil
            sentences.append(hasTitle ? "New title template applies to the next title." : "Cleared the title template.")
        }
        if motionTemplateId != snapshot.motionTemplateId || effectTemplates?["zoom"] != snapshot.effectTemplates?["zoom"] {
            sentences.append(motionTemplateId != nil || effectTemplates?["zoom"] != nil
                             ? "New motion template applies to the next motion effect." : "Cleared the motion template.")
        }
        if musicTaste != snapshot.musicTaste {
            sentences.append(musicTaste != nil ? "New music note applies to the next music choice." : "Cleared the music note.")
        }
        return sentences.joined(separator: " ")
    }

    public static func effectPart(_ card: AgentEffectCard) -> String? {
        if card.catalogueLook != nil { return "look" }
        return switch card.effect?.kind {
        case .title: "title"
        case .lowerThird, .sticker: "overlay-text"
        case .colourLook: "look"
        case .motionTemplate: "zoom"
        case .sound: "sound"
        default: card.motion == nil ? nil : "zoom"
        }
    }

    public func saving(_ card: AgentEffectCard) throws -> Self {
        guard let part = Self.effectPart(card) else { throw StyleKitError(field: "effect") }
        var next = self
        var values: [String: JSONValue] = [:]
        if let look = card.catalogueLook {
            next.look = look.id
            values = ["look": .string(look.id), "amount": .number(Double(look.amount))]
        } else if let effect = card.effect {
            let json = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(effect))
            for key in ["kind", "text", "position", "animation", "scale", "template", "look", "gainDb"] {
                if let value = json.aiObject?[key] { values[key] = value }
            }
            if part == "title" || part == "overlay-text" { next.titleTemplateId = part }
            if part == "look" { next.look = effect.look?.rawValue }
            if part == "zoom" { next.motionTemplateId = "motion-template" }
            if let sound = effect.sound, sound.source == .bundled, let id = sound.id, Self.validID(id) {
                next.soundEffectIds = Array(Set((soundEffectIds ?? []) + [id])).sorted()
                values["id"] = .string(id)
            }
        } else if let motion = card.motion {
            next.motionTemplateId = "zoom"
            values["keyframes"] = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(motion.keyframes))
        }
        if next.effectTemplates == nil { next.effectTemplates = [:] }
        next.effectTemplates?[part] = .object(values)
        return next
    }
}

public struct StyleKitError: LocalizedError, Equatable, Sendable {
    public let field: String
    public var errorDescription: String? { "Couldn't read the style kit: \(field)." }
}
