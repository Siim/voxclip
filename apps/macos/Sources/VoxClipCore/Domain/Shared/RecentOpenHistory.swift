import Foundation

/// Persisted local open timestamps for recent projects (`ui.recentOpenedAt`) and shared Home copy formatting
/// (design.md §7, issue #151). Stored locally in `settings.json`, never in the project file.
public struct RecentOpenHistory: Equatable, Sendable {
    public static let settingsKey = "ui.recentOpenedAt"
    public static let maxEntries = 50

    public private(set) var entries: [String: Date]

    public init(_ entries: [String: Date] = [:]) {
        self.entries = entries
    }

    public init(_ value: JSONValue?) {
        guard case .object(let fields) = value else {
            entries = [:]
            return
        }
        var decoded: [String: Date] = [:]
        for (rawPath, rawDate) in fields {
            guard case .string(let text) = rawDate, let date = Self.parseDate(text) else { continue }
            let path = Self.normalize(rawPath)
            guard !path.isEmpty else { continue }
            if let existing = decoded[path], existing >= date { continue }
            decoded[path] = date
        }
        entries = Self.capped(decoded)
    }

    public func encoded() -> JSONValue {
        let kept = Self.capped(entries)
        var fields: [String: JSONValue] = [:]
        for (path, date) in kept {
            fields[path] = .string(Self.formatDate(date))
        }
        return .object(fields)
    }

    public func openedAt(for path: String) -> Date? {
        entries[Self.normalize(path)]
    }

    public mutating func record(path: String, at date: Date = Date()) {
        let key = Self.normalize(path)
        guard !key.isEmpty else { return }
        entries[key] = date
        entries = Self.capped(entries)
    }

    public mutating func move(from oldPath: String, to newPath: String, at date: Date? = nil) {
        let oldKey = Self.normalize(oldPath)
        let newKey = Self.normalize(newPath)
        let previous = entries.removeValue(forKey: oldKey)
        guard !newKey.isEmpty else { return }
        if let effective = date ?? previous {
            entries[newKey] = effective
            entries = Self.capped(entries)
        }
    }

    public mutating func remove(path: String) {
        entries.removeValue(forKey: Self.normalize(path))
    }

    /// Keeps dates with their files across one Recent edit: a located file takes its date along (the later one when both have a
    /// date), and a removed file's date goes.
    public mutating func follow(from before: [String], to after: [String]) {
        for (index, path) in before.enumerated() where !after.contains(path) {
            guard before.count == after.count else { remove(path: path); continue }
            move(from: path, to: after[index], at: [openedAt(for: path), openedAt(for: after[index])].compactMap { $0 }.max())
        }
    }

    /// Puts back the dates `earlier` had for these files, for Undo.
    public mutating func restore(_ earlier: RecentOpenHistory, paths: some Sequence<String>) {
        for path in paths {
            if let date = earlier.openedAt(for: path) { record(path: path, at: date) } else { remove(path: path) }
        }
    }

    /// The Continue editing timestamp line: "Open now" when open, "Last opened <day>" when a local
    /// `lastOpenedAt` exists, or "Edited <day>" as an honest fallback when it hasn't been recorded yet.
    public static func continueOpenedLine(
        lastOpenedAt: Date?,
        modifiedAt: Date,
        isOpen: Bool,
        now: Date = Date(),
        relativeDay: (Date, Date) -> String
    ) -> String {
        if isOpen { return "Open now" }
        let (prefix, date) = lastOpenedAt.map { ("Last opened", $0) } ?? ("Edited", modifiedAt)
        let day = relativeDay(date, now)
        let formatted = (day == "Today" || day == "Yesterday") ? day.lowercased() : day
        return "\(prefix) \(formatted)"
    }

    /// Full Take overlay tag on Continue editing: "FULL TAKE / 02:36" (or "FULL TAKE" while loading).
    public static func fullTakeTag(durationSeconds: Double?) -> String {
        guard let durationSeconds, let total = clampedSeconds(durationSeconds) else { return "FULL TAKE" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        let clock = hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
        return "FULL TAKE / \(clock)"
    }

    /// Continue editing summary line: "3 clips · 2:36 edited" when edited duration is known,
    /// falling back to source duration without claiming "edited" when untranscribed.
    public static func continueSummary(keptClips: Int, editedDuration: Double?, sourceDuration: Double?) -> String {
        let clips = clipPhrase(keptClips)
        if let editedDuration, editedDuration.isFinite, editedDuration >= 0 {
            return "\(clips) · \(shortDuration(editedDuration)) edited"
        }
        if let sourceDuration, sourceDuration.isFinite, sourceDuration >= 0 {
            return "\(clips) · \(shortDuration(sourceDuration))"
        }
        return clips
    }

    /// Recent project card metadata line: "5 clips · Today" or "3 clips · Open now".
    public static func cardMeta(keptClips: Int, day: String, isOpen: Bool) -> String {
        "\(clipPhrase(keptClips)) · \(isOpen ? "Open now" : day)"
    }

    public static func clipPhrase(_ count: Int) -> String {
        switch count {
        case ...0: "No clips yet"
        case 1: "1 clip"
        default: "\(count) clips"
        }
    }

    public static func shortDuration(_ seconds: Double) -> String {
        let total = clampedSeconds(seconds) ?? 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    private static let maxFormattedSeconds = Double(Int32.max)

    private static func clampedSeconds(_ seconds: Double) -> Int? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        if seconds >= maxFormattedSeconds { return Int(Int32.max) }
        return Int(seconds.rounded(.down))
    }

    private static func normalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Home asks for dates while it draws: naming the path a file keeps the disk, and a share that stopped answering, out of it.
        return URL(fileURLWithPath: trimmed, isDirectory: false).standardizedFileURL.path
    }

    private static func capped(_ entries: [String: Date]) -> [String: Date] {
        guard entries.count > maxEntries else { return entries }
        let ordered = entries.sorted { first, second in
            if first.value != second.value { return first.value > second.value }
            return first.key < second.key
        }
        return Dictionary(uniqueKeysWithValues: ordered.prefix(maxEntries).map { ($0.key, $0.value) })
    }

    private static func parseDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: text)
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
