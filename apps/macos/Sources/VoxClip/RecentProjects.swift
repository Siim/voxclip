import CoreGraphics
import Darwin
import Foundation
import Observation
import VoxClipCore

/// One descriptor watching one path.
private final class ShelfFileWatch: @unchecked Sendable {
    private let source: DispatchSourceFileSystemObject

    init?(_ path: URL, changed: @escaping @Sendable (Bool) -> Void) {
        let descriptor = open(path.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .global(qos: .utility))
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            changed(self.source.data.contains(.write))
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }
    deinit { source.cancel() }
}

/// The listed projects' file watches. macOS gives an app 256 descriptors by default and a library has no limit, so watches keep to
/// `limit`: projects that need the same path (copies with one video, missing files in one folder) share its watch, and the open
/// project and Recent always have room. A project left without a watch is read again when Home or the Projects panel appears or
/// the app becomes active.
@MainActor final class ShelfWatches {
    static let limit = 96
    /// The open project and 20 Recent files, with two paths each, and the four projects being read, whose old watches stay until
    /// the new ones are open.
    private static let reserved = 42 + 8
    private var watches: [URL: (id: UUID, watch: ShelfFileWatch, projects: Set<URL>)] = [:]
    private var opening = 0
    var changed: (URL, Bool) -> Void = { _, _ in }
    /// The projects that always have room; one that stops being one gives its watches up until its next read.
    var priority: Set<URL> = [] {
        didSet { for project in oldValue.subtracting(priority) { release(project) } }
    }

    func release(_ project: URL) {
        for (path, entry) in watches where entry.projects.contains(project) {
            let others = entry.projects.subtracting([project])
            watches[path] = others.isEmpty ? nil : (entry.id, entry.watch, others)
        }
    }

    func releaseAll() { watches.removeAll() }

    /// Watches a project's files, or the folder a missing one was in.
    func watch(_ project: URL, files: [URL], isCurrent: () -> Bool) async {
        let paths = await Task.detached(priority: .utility) {
            Set(files.map { FileManager.default.fileExists(atPath: $0.path) ? $0 : $0.deletingLastPathComponent() }.filter { $0.path != "/" })
        }.value
        guard isCurrent() else { return }
        // A path that any other project needs counts, so none is added when a priority project gives a shared one up.
        let others = Set(watches.filter { !$0.value.projects.isSubset(of: priority) }.keys)
        guard priority.contains(project) || others.union(paths).count + opening <= Self.limit - Self.reserved else {
            release(project)
            return
        }
        opening += paths.count
        let opened = await Task.detached(priority: .utility) { [weak self] in
            paths.compactMap { path -> (URL, UUID, ShelfFileWatch)? in
                let watchID = UUID()
                return ShelfFileWatch(path) { wrote in
                    Task { @MainActor in self?.fired(path, id: watchID, wrote: wrote) }
                }.map { (path, watchID, $0) }
            }
        }.value
        opening -= paths.count
        guard isCurrent() else { return }
        release(project)
        // A fresh descriptor replaces a shared one too: the file at the path may be a new one.
        for (path, watchID, watch) in opened { watches[path] = (watchID, watch, (watches[path]?.projects ?? []).union([project])) }
    }

    private func fired(_ path: URL, id: UUID, wrote: Bool) {
        guard let entry = watches[path], entry.id == id else { return }
        for project in entry.projects { changed(project, wrote && path == project) }
    }
}

/// File identity and modification metadata used to skip re-decoding unchanged projects and media.
private struct FileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int
    let mode: mode_t

    var modificationDate: Date {
        Date(timeIntervalSince1970: TimeInterval(mtimeSec) + TimeInterval(mtimeNsec) / 1_000_000_000)
    }

    nonisolated static func read(_ url: URL) -> FileStamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileStamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                         mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec, mode: info.st_mode)
    }
}

private struct MediaStampSnapshot: Equatable, Sendable {
    let urls: [URL]
    let stamps: [FileStamp?]
}

/// One read of a project file, in the words of the shared rules (`ShelfRecovery`): its outcome, and the project ID it found.
typealias ProjectRead = (read: String, id: String?)

/// What Home shows for one recent project (design §7 and §5.4).
struct RecentProject: Equatable, Sendable {
    let url: URL
    let title: String
    let duration: Double
    let keptClips: Int
    let modified: Date
    let contentKey: String
    /// The resolved media file; nil when the video was moved or deleted.
    let media: URL?
    /// False for an audio-only project (`media.source.video` is null).
    let hasVideo: Bool
    /// The first kept word's source time, where the poster frame comes from (§5.4.7).
    let frameTime: Double
    /// The edited take's caption cards from VoxClipCore, with transcript words and with
    /// the project title for when placeholder words are off (§5.4.2), and the style they
    /// were made in. `projectStyleId` is the project's own choice, which may be "off".
    let words: CaptionCardText
    let titleWords: CaptionCardText
    let styleId: String
    let projectStyleId: String
    let overrides: [String: JSONValue]
    let language: String?
    var importedProject: ProjectGroups.Imported? = nil
    /// Edited Full Take duration computed from the project's EditPlan; nil when untranscribed.
    var editedDuration: Double? = nil
}

/// Recent-project metadata and stand-ins for Home. Each project file is decoded and
/// its media checked off the main actor, and the result is kept until the file's
/// modification date or the cards' resolved style changes (design §5.4.5). Each tile
/// gets its caption card first and its poster frame when that is decoded; VoxClipCore's
/// `MediaStandIn.resolve` picks between them (design §5.4.1).
@MainActor @Observable final class RecentProjects {
    private(set) var items: [URL: RecentProject] = [:]
    private(set) var frames: [URL: CGImage] = [:]
    private(set) var cards: [URL: CGImage] = [:]
    /// The same cards at sidebar size, without plates (design §5.4.3).
    private(set) var rowCards: [URL: CGImage] = [:]
    /// The card text the drawn cards show.
    private(set) var drawn: [URL: CaptionCardText] = [:]
    private(set) var unreadable: Set<URL> = []
    /// Projects whose file is gone or can't be read or decoded (design.md §3.4).
    private(set) var failed: [URL: ShelfFileState] = [:]
    /// The import-history rows the Projects panel shows, loaded with Recent and the group members.
    @ObservationIgnored var shelfExtras: [URL] = []
    private var requested: [URL] = []
    private var listed = Set<URL>()
    private(set) var parents: [URL: String] = [:]
    @ObservationIgnored var resolveParent: @Sendable (URL) -> String? = RecentProjects.parent
    private(set) var diagnoses: [URL: ShelfDiagnosis] = [:]
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var generations: [URL: UUID] = [:]
    @ObservationIgnored private var active = 0
    @ObservationIgnored private(set) var decodeCount = 0

    var libraryState: String {
        let members = app.projectGroups.entries.flatMap(\.projects) + app.projectImports.map(\.reference)
        let recent = Set((app.recent + requested + shelfExtras).map(\.standardizedFileURL))
        var states = recent.map { diagnoses[$0] ?? ShelfDiagnosis(read: "pending") }
        for member in members {
            guard let path = member.path else { states.append(.init(read: nil)); continue }
            let url = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
            if let loaded = items[url]?.importedProject?.reference.id, loaded != member.id {
                states.append(.init(read: "notFound"))
            } else { states.append(diagnoses[url] ?? .init(read: "pending")) }
        }
        return ShelfDiagnosis.library(states)
    }

    nonisolated static func parent(_ url: URL) -> String? {
        let components = url.pathComponents
        let root = components.count > 2 && components[1] == "Volumes" ? "/Volumes/" + components[2] : "/"
        return ShelfRecovery.parent(url.path, root: root) { path in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
        }.path
    }
    @ObservationIgnored private var knownIDs: [URL: String] = [:]
    @ObservationIgnored private let watches = ShelfWatches()
    @ObservationIgnored private var invalidations: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var cardKeys: [URL: CardKey] = [:]
    @ObservationIgnored private var fileStamps: [URL: FileStamp] = [:]
    @ObservationIgnored private var mediaStamps: [URL: MediaStampSnapshot] = [:]
    @ObservationIgnored private var forced = Set<URL>()
    @ObservationIgnored private var tasks: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private unowned let app: AppModel

    private struct CardKey: Equatable { let text: CaptionCardText; let styleId: String; let overrides: [String: JSONValue] }

    init(app: AppModel) {
        self.app = app
        watches.changed = { [weak self] url, force in self?.invalidate(url, force: force) }
    }

    /// A click's own read of a project file (design.md §3.4). It has a dispatch thread to itself, so neither the thumbnail workers
    /// nor a share that stopped answering holds it up.
    @ObservationIgnored var readProject: @Sendable (URL) async -> ProjectRead = { url in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: ("read", try JSONProjectStore.decode(Data(contentsOf: url)).id)) }
                catch { continuation.resume(returning: (RecentProjects.outcome(of: error, parent: RecentProjects.parent(url)), nil)) }
            }
        }
    }

    nonisolated private static func outcome(of error: any Error, parent: String?) -> String {
        switch (error as? CocoaError)?.code {
        case .fileReadNoSuchFile?, .fileNoSuchFile?: ShelfRecovery.notFound(parent: parent)
        case .fileReadNoPermission?: "permissionDenied"
        default: error is DecodingError ? "read" : "readError"
        }
    }

    /// Says on the project's row why its file can't be opened, until it is read again.
    func fail(_ url: URL, read: String) {
        diagnoses[url] = ShelfDiagnosis(read: read)
        forget(url)
        failed[url] = read == "notFound" ? .projectMissing : .projectUnreadable
    }

    /// A Home tile's stand-in sources, or a Recent row's at sidebar size.
    func sources(_ url: URL, row: Bool = false) -> StandInSources {
        let url = url.standardizedFileURL
        return StandInSources(frame: frames[url], card: drawn[url] ?? .none, styleId: items[url]?.styleId ?? "", cardImage: row ? rowCards[url] : cards[url])
    }

    func status(_ url: URL) -> MediaStatus {
        let url = url.standardizedFileURL
        guard let item = items[url] else { return .loading }
        if item.media == nil { return .missing }
        if unreadable.contains(url) { return .unreadable }
        return item.hasVideo ? .none : .audioOnly
    }

    /// The panel's file state, or nil while the project loads.
    func fileState(_ url: URL) -> ShelfFileState? {
        let url = url.standardizedFileURL
        if let failure = failed[url] { return failure }
        guard let item = items[url] else { return nil }
        if item.media == nil { return .videoMissing }
        return unreadable.contains(url) ? .videoUnreadable : .available
    }

    /// Loads any project that is new or changed on disk, redraws cards whose words or
    /// style changed, and forgets projects no longer listed.
    func refresh(_ urls: [URL]) {
        requested = urls.map(\.standardizedFileURL)
        let members = (app.projectGroups.entries.flatMap(\.projects) + app.projectImports.map(\.reference)).compactMap { $0.path.map { URL(fileURLWithPath: $0, isDirectory: false) } }
        let urls = requested + (members + shelfExtras).map(\.standardizedFileURL)
        let previous = listed
        listed = Set(urls)
        watches.priority = Set(requested.prefix(20) + [app.shell.document?.fileURL?.standardizedFileURL].compactMap { $0 })
        queue.removeAll { !listed.contains($0) }
        for url in previous.subtracting(listed) {
            tasks.removeValue(forKey: url)?.cancel()
            generations[url] = nil
            watches.release(url)
            invalidations.removeValue(forKey: url)?.cancel()
            diagnoses[url] = nil
            parents[url] = nil
            forget(url)
            failed[url] = nil
            knownIDs[url] = nil
            forced.remove(url)
        }
        var scheduled = Set(queue).union(tasks.keys)
        for url in urls where scheduled.insert(url).inserted { queue.append(url) }
        drain()
    }

    private func drain() {
        while active < 4, !queue.isEmpty {
            let url = queue.removeFirst()
            let token = UUID()
            generations[url] = token
            active += 1
            let wordsVisible = app.bool("general.showPlaceholderWords", fallback: true)
            let wasForced = forced.remove(url) != nil
            let existing = failed[url] == nil ? items[url] : nil
            let cachedProjectStamp = existing != nil ? fileStamps[url] : nil
            let cachedMedia = existing != nil ? mediaStamps[url] : nil
            let defaultStyle = app.string("captions.defaultStyleId", fallback: "vox-highlight")
            let styles = app.styles
            let styleMatches = existing.map {
                (AppModel.cardStyle($0.projectStyleId, default: defaultStyle, in: styles)?.id ?? "") == $0.styleId
            } ?? false
            tasks[url] = Task { [weak self, app] in
                guard let self else { return }
                defer {
                    withExtendedLifetime(app) {}
                    active -= 1
                    if generations[url] == token { tasks[url] = nil }
                    drain()
                }
                let resolve = resolveParent
                let check = await Task.detached(priority: .utility) { () -> (stamp: FileStamp?, unchanged: Bool, parent: String?) in
                    let projectStamp = FileStamp.read(url)
                    let unchanged: Bool
                    if !wasForced, styleMatches, let cachedProjectStamp, projectStamp == cachedProjectStamp, let cachedMedia {
                        unchanged = cachedMedia.urls.map(FileStamp.read) == cachedMedia.stamps
                    } else {
                        unchanged = false
                    }
                    let parent = unchanged ? nil : resolve(url)
                    return (projectStamp, unchanged, parent)
                }.value
                guard !Task.isCancelled, generations[url] == token else { return }
                if check.unchanged, let current = items[url], failed[url] == nil {
                    let key = cardKey(current, wordsVisible: wordsVisible)
                    if cards[url] == nil || rowCards[url] == nil || cardKeys[url] != key {
                        await drawCard(current, wordsVisible: wordsVisible)
                    }
                    guard !Task.isCancelled, generations[url] == token else { return }
                    if frames[url] == nil, current.media != nil, current.hasVideo, !unreadable.contains(url) {
                        await loadFrame(current)
                    }
                    return
                }
                parents[url] = check.parent
                await load(url, wordsVisible: wordsVisible)
            }
        }
    }

    /// Drops everything cached for a project; the failure state is the caller's to set or clear.
    private func forget(_ url: URL) {
        items[url] = nil; frames[url] = nil; cards[url] = nil; rowCards[url] = nil; drawn[url] = nil; unreadable.remove(url)
        cardKeys[url] = nil; fileStamps[url] = nil; mediaStamps[url] = nil
    }

    /// Reads failed rows again (the app became active or the panel appeared), so a restored file clears its warning.
    func recheckFailed() {
        refresh(requested)
    }

    /// The project ID a listed file last loaded with; a failed row keeps it, so membership actions keep the project.
    func knownProjectID(_ url: URL) -> String? { knownIDs[url.standardizedFileURL] }

    func cancel() {
        watches.releaseAll()
        invalidations.values.forEach { $0.cancel() }
        invalidations.removeAll()
        queue.removeAll()
        generations.removeAll()
        forced.removeAll()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    private func watch(_ url: URL, media: URL? = nil) async {
        guard let generation = generations[url] else { return }
        await watches.watch(url, files: [url, media].compactMap { $0 }) { generations[url] == generation && !Task.isCancelled }
    }

    private func invalidate(_ url: URL, force: Bool) {
        guard let generation = generations[url] else { return }
        if force { forced.insert(url) }
        invalidations[url]?.cancel()
        invalidations[url] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, generations[url] == generation, listed.contains(url) else { return }
            tasks.removeValue(forKey: url)?.cancel()
            invalidations[url] = nil
            if !queue.contains(url) { queue.append(url) }
            drain()
        }
    }

    nonisolated private static func mediaCandidates(for source: MediaReference, projectURL: URL, resolved: URL?) -> [URL] {
        var urls = [URL(fileURLWithPath: source.absolutePath, isDirectory: false).standardizedFileURL]
        if let relative = source.relativePath {
            let relativeURL = projectURL.deletingLastPathComponent().appendingPathComponent(relative, isDirectory: false).standardizedFileURL
            if !urls.contains(relativeURL) { urls.append(relativeURL) }
        }
        if let resolved {
            let standard = resolved.standardizedFileURL
            if !urls.contains(standard) { urls.append(standard) }
        }
        return urls
    }

    private func load(_ url: URL, wordsVisible: Bool) async {
        let styles = app.styles, defaultStyle = app.string("captions.defaultStyleId", fallback: "vox-highlight"), resources = app.captionResources
        let result = await Task.detached(priority: .utility) { () throws -> (stamp: FileStamp?, project: Project, title: String, words: CaptionCardText, titleWords: CaptionCardText, styleId: String, frameTime: Double, editedDuration: Double?) in
            let stamp = FileStamp.read(url)
            let data = try Data(contentsOf: url)
            let project = try JSONProjectStore.decode(data)
            let title = WorkspaceShell.projectTitle(project, fileURL: url)
            let style = AppModel.cardStyle(project.captions.styleId, default: defaultStyle, in: styles)
            func card(_ wordsVisible: Bool) -> CaptionCardText {
                guard let style, let resources else { return .none }
                return CaptionCardText.make(project: project, scope: .fullTake, style: style, wordsVisible: wordsVisible, resources: resources)
            }
            let cut = Set(project.edits.cutWordIds)
            let first = project.transcript?.words.first { $0.kind == .word && !cut.contains($0.id) }
            let editedDuration: Double? = {
                guard project.transcript != nil, let state = try? EditState(project: project) else { return nil }
                let rate = Double(project.media.source.audio?.sampleRate ?? 48_000)
                guard rate.isFinite, rate > 0,
                      let plan = try? EditPlan.build(transcript: state.transcript, editState: state, activeClip: nil,
                                                     duration: project.media.source.durationSeconds, sampleRate: rate) else { return nil }
                return Double(plan.outputSamples) / plan.sampleRate
            }()
            return (stamp, project, title, card(true), card(false), style?.id ?? "", first?.start ?? 0, editedDuration)
        }.result
        guard !Task.isCancelled else { return }
        guard case .success(let decoded) = result else {
            await watch(url)
            guard !Task.isCancelled else { return }
            guard case .failure(let error) = result else { return }
            fail(url, read: Self.outcome(of: error, parent: parents[url]))
            return
        }
        decodeCount += 1
        failed[url] = nil
        let project = decoded.project
        let media = try? await app.projectStore.resolveSource(for: project, projectURL: url)
        let candidateURLs = Self.mediaCandidates(for: project.media.source, projectURL: url, resolved: media)
        let newMediaStamps = await Task.detached(priority: .utility) {
            MediaStampSnapshot(urls: candidateURLs, stamps: candidateURLs.map(FileStamp.read))
        }.value
        await watch(url, media: media ?? URL(fileURLWithPath: project.media.source.absolutePath, isDirectory: false))
        guard !Task.isCancelled else { return }
        let previousItem = items[url]
        let previousMediaStamps = mediaStamps[url]
        let wasUnreadable = unreadable.contains(url)
        let item = RecentProject(url: url, title: decoded.title, duration: project.media.source.durationSeconds,
            keptClips: project.edits.clips.filter { $0.origin == .manual || $0.selected }.count, modified: decoded.stamp?.modificationDate ?? project.modifiedAt,
            contentKey: project.media.source.contentKey, media: media, hasVideo: project.media.source.video != nil,
            frameTime: decoded.frameTime, words: decoded.words, titleWords: decoded.titleWords, styleId: decoded.styleId,
            projectStyleId: project.captions.styleId, overrides: project.captions.overrides, language: project.transcript?.language,
            importedProject: .init(project: project, url: url), editedDuration: decoded.editedDuration)
        items[url] = item
        if let stamp = decoded.stamp { fileStamps[url] = stamp } else { fileStamps[url] = nil }
        mediaStamps[url] = newMediaStamps
        diagnoses[url] = ShelfDiagnosis(read: "read", decode: "valid", media: media == nil ? "notFound" : "ready")
        knownIDs[url] = project.id
        let key = cardKey(item, wordsVisible: wordsVisible)
        if cards[url] == nil || rowCards[url] == nil || cardKeys[url] != key {
            await drawCard(item, wordsVisible: wordsVisible)
        }
        guard !Task.isCancelled else { return }
        guard item.media != nil, item.hasVideo else {
            frames[url] = nil
            unreadable.remove(url)
            return
        }
        let frameUnchanged = previousItem != nil
            && previousItem?.media == item.media
            && previousItem?.contentKey == item.contentKey
            && previousItem?.frameTime == item.frameTime
            && previousItem?.duration == item.duration
            && previousMediaStamps == newMediaStamps
            && !wasUnreadable
            && frames[url] != nil
        if frameUnchanged { return }
        unreadable.remove(url)
        await loadFrame(item)
    }

    private func cardKey(_ item: RecentProject, wordsVisible: Bool) -> CardKey {
        CardKey(text: wordsVisible ? item.words : item.titleWords, styleId: item.styleId, overrides: item.overrides)
    }

    /// Draws the tile and row cards for the switch's text. A card with no words is still
    /// drawn, as the style's backdrop, for the transcribing state (§5.4.1).
    private func drawCard(_ item: RecentProject, wordsVisible: Bool) async {
        let key = cardKey(item, wordsVisible: wordsVisible)
        guard let style = app.styles.first(where: { $0.id == item.styleId }) else {
            cards[item.url] = nil; rowCards[item.url] = nil; drawn[item.url] = key.text
            cardKeys[item.url] = key
            return
        }
        func input(_ fit: CardFit) -> CaptionCardInput {
            CaptionCardInput(text: key.text, style: style, previewBackground: app.previewBackgrounds[style.id], overrides: item.overrides, language: item.language, fit: fit)
        }
        let image = await app.captions.card(input(.home()))
        let row = await app.captions.card(input(.row()))
        guard !Task.isCancelled else { return }
        cards[item.url] = image
        rowCards[item.url] = row
        drawn[item.url] = key.text
        cardKeys[item.url] = key
    }

    private func loadFrame(_ item: RecentProject) async {
        guard let media = item.media, item.hasVideo else { return }
        let result = await ThumbnailCache.shared.frame(of: media, contentKey: item.contentKey, at: item.frameTime, scope: 0...max(0, item.duration),
                                                       filling: CGSize(width: 280, height: 158), cache: app.locations.cache)
        guard !Task.isCancelled else { return }
        switch result {
        case .frame(let image)?: frames[item.url] = image
        case .unreadable?:
            frames[item.url] = nil
            unreadable.insert(item.url)
            diagnoses[item.url] = ShelfDiagnosis(read: "read", decode: "valid", media: "unreadable")
        case .black?:
            frames[item.url] = nil
        case nil: break
        }
    }

    /// "Today", "Yesterday", a weekday within the week, then "Oct 21" (design §7).
    static func relativeDay(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days > 0 && days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) { return date.formatted(.dateTime.month(.abbreviated).day()) }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}
