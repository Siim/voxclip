import Foundation

public struct RecordingNote: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var recordingKey: String
    public var seconds: Double
    public var endSeconds: Double?
    public var text: String
    public var spoken: Bool
    public var createdAt: Date

    public init(id: String, recordingKey: String, seconds: Double, endSeconds: Double? = nil, text: String, spoken: Bool, createdAt: Date) {
        self.id = id
        self.recordingKey = recordingKey
        self.seconds = seconds
        self.endSeconds = endSeconds
        self.text = text
        self.spoken = spoken
        self.createdAt = createdAt
    }
}

public enum RecordingNotes {
    public static func recordingName(_ media: ProjectMedia, key: String) -> String {
        guard let source = ([media.source] + media.additionalSources).first(where: { $0.contentKey == key || $0.footageKey == key }),
              let name = source.absolutePath.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: false).last,
              !name.isEmpty else { return "Recording unavailable" }
        return String(name)
    }

    public static func time(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? Int(max(0, min(seconds, Double(Int32.max)))) : 0
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    public static func requestBlock(_ project: Project) -> String {
        guard !project.notes.isEmpty else { return "" }
        let rows = project.notes.map { note in
            let range = time(note.seconds) + (note.endSeconds.map { "–" + time($0) } ?? "")
            return "- \(recordingName(project.media, key: note.recordingKey)) · \(range): \(note.text)"
        }
        return "\n\nThe creator's notes on the recordings:\n" + rows.joined(separator: "\n")
    }
}
