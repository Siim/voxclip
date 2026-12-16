import Foundation

/// A project the Projects panel lists, joined by its project ID; `path` is the last known `.voxclip` file.
public struct ShelfReference: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String?
    public init(id: String, path: String?) { self.id = id; self.path = path }
}

/// What the panel knows about a project's files (design.md §3.4).
public enum ShelfFileState: String, Sendable, CaseIterable {
    /// The project file and its video can be read.
    case available
    /// No file at the project's last known path: "Project missing".
    case projectMissing
    /// The project file is there but can't be read or decoded: "Can't read project".
    case projectUnreadable
    /// The project reads but its video is gone: "Video not found".
    case videoMissing
    /// The project reads but its video can't be decoded: "Can't read video".
    case videoUnreadable
    /// A reference with no file yet: "Unsaved project".
    case unsaved

    /// The words for the state, or nil when the files can be read.
    public var warning: String? {
        switch self {
        case .available: nil
        case .projectMissing: "Project missing"
        case .projectUnreadable: "Can't read project"
        case .videoMissing: "Video not found"
        case .videoUnreadable: "Can't read video"
        case .unsaved: "Unsaved project"
        }
    }
}

/// A running job of the open project, with its fraction when the job is determinate.
public enum ShelfJob: Sendable, Equatable {
    case transcribing(fraction: Double?)
    case exporting(fraction: Double?)

    /// "Transcribing 42%" or "Exporting 62%" when determinate, else "Transcribing" or "Exporting".
    public var text: String {
        let (word, fraction) = switch self {
        case .transcribing(let fraction): ("Transcribing", fraction)
        case .exporting(let fraction): ("Exporting", fraction)
        }
        guard let fraction, fraction.isFinite else { return word }
        // The small bias keeps 0.29 at 29: its binary value times 100 is 28.999….
        return "\(word) \(Int((min(max(fraction, 0), 1) * 100 + 1e-9).rounded(.down)))%"
    }
}

/// A project row's second line.
public struct ShelfLine: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// A missing or unreadable file, in status.warning.
        case warning
        /// The open project has changes or questions waiting.
        case review
        /// A running job.
        case job
        /// Duration, day and clip count.
        case meta
    }
    public let kind: Kind
    public let text: String
    public init(kind: Kind, text: String) { self.kind = kind; self.text = text }
}

/// A manual group or an automatic import section, with its members in order and whether it is expanded.
public struct ShelfGroupInput: Sendable, Equatable {
    public let id: String
    public let name: String
    public let members: [ShelfReference]
    public let expanded: Bool
    public init(id: String, name: String, members: [ShelfReference], expanded: Bool) {
        self.id = id; self.name = name; self.members = members; self.expanded = expanded
    }
}

/// Everything one panel view lists: the open take (claimed first), Recent, manual groups and the automatic import sections
/// under Import history.
public struct ShelfInput: Sendable, Equatable {
    public var open: ShelfReference?
    public var recent: [ShelfReference]
    public var recentLimit: Int?
    public var groups: [ShelfGroupInput]
    public var history: [ShelfGroupInput]
    public var historyExpanded: Bool
    public init(open: ShelfReference?, recent: [ShelfReference], recentLimit: Int?, groups: [ShelfGroupInput], history: [ShelfGroupInput], historyExpanded: Bool) {
        self.open = open; self.recent = recent; self.recentLimit = recentLimit; self.groups = groups; self.history = history; self.historyExpanded = historyExpanded
    }
}

/// A group or import section as the panel shows it: its true member count, the rows it shows and how many of its members
/// an earlier section already shows.
public struct ShelfSection: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let count: Int
    public let expanded: Bool
    public let rows: [ShelfReference]
    public let shownElsewhere: Int
}

/// One view's rows, each project at most once.
public struct ShelfProjection: Sendable, Equatable {
    public let recent: [ShelfReference]
    public let groups: [ShelfSection]
    public let history: [ShelfSection]
    public let historyCount: Int
    public let historyExpanded: Bool
}

/// The Projects panel's Library view (design.md §3.4), the same rules as the Windows Core's, pinned by
/// shared/fixtures/project-groups/shelf-cases.json.
public enum ProjectShelf {
    public static let needsReview = "Needs review"

    /// The second line: a file warning, then Needs review, then the running job, then the meta.
    public static func status(file: ShelfFileState, needsReview: Bool, job: ShelfJob?, meta: String) -> ShelfLine {
        if let warning = file.warning { return ShelfLine(kind: .warning, text: warning) }
        if needsReview { return ShelfLine(kind: .review, text: Self.needsReview) }
        return job.map { ShelfLine(kind: .job, text: $0.text) } ?? ShelfLine(kind: .meta, text: meta)
    }

    /// "2:36 · Today · 3 clips", leaving out what is unknown and a count of zero.
    public static func meta(duration: String?, day: String?, clips: Int?) -> String {
        var parts = [duration, day].compactMap { $0?.isEmpty == false ? $0 : nil }
        if let clips, clips > 0 { parts.append("\(clips) \(clips == 1 ? "clip" : "clips")") }
        return parts.joined(separator: " · ")
    }

    /// The saved title, else the file name without its extension, else "Untitled project".
    public static func title(saved: String?, path: String?) -> String {
        if let saved = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty { return saved }
        guard let name = path?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last, !name.isEmpty else { return "Untitled project" }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return String(name) }
        return String(name[..<dot])
    }

    /// The text cut in the middle to `limit` characters, keeping its prefix and suffix. The Mac rows truncate natively in
    /// the middle; Windows, which has no middle trimming, applies this rule.
    public static func middleTruncated(_ text: String, limit: Int) -> String {
        let characters = Array(text)
        guard limit > 0, characters.count > limit else { return text }
        return String(characters.prefix(limit / 2)) + "…" + String(characters.suffix((limit - 1) / 2))
    }

    /// Lists each project once per view: the open take first, expanded groups in list order, Recent, then the expanded
    /// import sections. Collapsed groups and sections only count. Empty import sections are left out.
    public static func project(_ input: ShelfInput) -> ShelfProjection {
        var claims = Claims()
        if let open = input.open { _ = claims.claim(open) }
        let groups = input.groups.map { section($0, shows: $0.expanded, claims: &claims) }
        var recent: [ShelfReference] = []
        for item in input.recent {
            if let limit = input.recentLimit, recent.count >= limit { break }
            if claims.claim(item) { recent.append(item) }
        }
        let history = input.history.filter { !$0.members.isEmpty }.map { section($0, shows: input.historyExpanded && $0.expanded, claims: &claims) }
        return ShelfProjection(recent: recent, groups: groups, history: history, historyCount: history.count, historyExpanded: input.historyExpanded)
    }

    private static func section(_ group: ShelfGroupInput, shows: Bool, claims: inout Claims) -> ShelfSection {
        var unique = Claims()
        let members = group.members.filter { unique.claim($0) }
        guard shows else { return ShelfSection(id: group.id, name: group.name, count: members.count, expanded: group.expanded, rows: [], shownElsewhere: 0) }
        let rows = members.filter { claims.claim($0) }
        return ShelfSection(id: group.id, name: group.name, count: members.count, expanded: group.expanded, rows: rows, shownElsewhere: members.count - rows.count)
    }

    /// The projects a view already shows, by ID or by last known path.
    private struct Claims {
        private var ids: Set<String> = []
        private var paths: Set<String> = []

        /// Claims the project and returns true, or returns false when the view already shows it.
        mutating func claim(_ project: ShelfReference) -> Bool {
            guard !ids.contains(project.id), !(project.path.map(paths.contains) ?? false) else { return false }
            ids.insert(project.id)
            if let path = project.path { paths.insert(path) }
            return true
        }
    }
}
