import Foundation

/// The files a harness read may open, and what it may show (ADR-R52; scene plan package 2, review cause 1). A source read and
/// a finished read check every recording and footage file by one rule and open only the addresses it gives back.
public enum HarnessMedia {
    /// What a file is as it is opened (review 2 of the finished picture, findings A and B): its device, inode, size and
    /// change time, read from the opened file. A look keeps one for every file it checked and looks again after drawing,
    /// before anything is encoded, so a file swapped, rewritten or replaced in between refuses the look.
    public struct FileIdentity: Sendable, Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let changed: Int64
    }

    /// `url`'s identity when it is a regular file and not a link, opened without following a link and without waiting, so a
    /// pipe or a device can't hold the check; nil otherwise.
    public static func identity(of url: URL) -> FileIdentity? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
                            changed: Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec))
    }

    /// Refuses when any of `files` is no longer the file that was checked.
    public static func requireUnchanged(_ files: [URL: FileIdentity]) throws {
        for (url, identity) in files where Self.identity(of: url) != identity {
            throw HarnessError.invalid("A file of the clip changed while the picture was drawn. Look again.")
        }
    }

    /// The rule for one recording: its saved absolute path, or its path relative to the project, that is a regular file and
    /// not a link, an MP4, M4V or MOV, of the saved size and content key. Nil when neither is.
    public static func verified(_ reference: MediaReference, projectURL: URL?) -> URL? { checked(reference, projectURL: projectURL)?.url }

    /// `verified`'s file with its identity, the same before and after its content key was read.
    static func checked(_ reference: MediaReference, projectURL: URL?) -> (url: URL, identity: FileIdentity)? {
        var candidates = [URL(fileURLWithPath: reference.absolutePath, isDirectory: false)]
        if let relative = reference.relativePath, let projectURL {
            candidates.append(projectURL.deletingLastPathComponent().appendingPathComponent(relative).standardizedFileURL)
        }
        for candidate in candidates {
            guard ["mp4", "mov", "m4v"].contains(candidate.pathExtension.lowercased()),
                  let identity = identity(of: candidate), identity.size == reference.sizeBytes,
                  (try? JSONProjectStore.contentKey(for: candidate)) == reference.contentKey,
                  Self.identity(of: candidate) == identity else { continue }
            return (candidate, identity)
        }
        return nil
    }

    /// The footage keys of recordings a source read can show: those on the project clock. Footage from any other companion
    /// (an untranscribed screen recording, a screenshot or a stack made from one) is private to the creator.
    public static func readableFootageKeys(in project: Project) -> Set<String> {
        let clock = Set(ProjectClock.build(project).regions.map(\.key))
        return Set(([project.media.source] + project.media.additionalSources).filter { clock.contains($0.contentKey) }.map(\.footageKey))
    }

    /// The sentence for a recording that fails the rule, by its place in the project's media and never by its name or path.
    public static func missing(_ reference: MediaReference, in project: Project) -> String {
        let media = [project.media.source] + project.media.additionalSources
        guard let index = media.firstIndex(where: { $0.contentKey == reference.contentKey }), index > 0 else {
            return "The project's source video is missing. Relink it in VoxClip."
        }
        let ordinals = ["second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
        let place = index - 1 < ordinals.count ? "The \(ordinals[index - 1]) recording" : "Recording \(index + 1)"
        return "\(place) is missing. Relink it in VoxClip."
    }

    /// `request` with every recording and footage file it opens replaced by the address `verified` gives for it, each file
    /// checked once, and with references outside a file forbidden when it is opened. A file that fails is refused with
    /// `missing`'s sentence. An illustration has no saved key that checks its pixels: it must be a regular file and not a
    /// link. Every file's identity goes with the request (`checkedFiles`), for the look after drawing. Blocking: run it on
    /// an I/O queue, never on the main actor.
    public static func binding(_ request: RenderRequest, project: Project, projectURL: URL?) throws -> RenderRequest {
        let media = [project.media.source] + project.media.additionalSources
        var checked: [String: URL] = [:]
        var files: [URL: FileIdentity] = [:]
        func url(for reference: MediaReference) throws -> URL {
            if let url = checked[reference.contentKey] { return url }
            guard let file = Self.checked(reference, projectURL: projectURL) else { throw HarnessError.invalid(missing(reference, in: project)) }
            checked[reference.contentKey] = file.url
            files[file.url] = file.identity
            return file.url
        }
        var result = request
        let primary = media.first { $0.contentKey == (request.sourceContentKey ?? project.media.source.contentKey) } ?? project.media.source
        result.sourceURL = try url(for: primary)
        result.recordings = try request.recordings.map { recording in
            guard let reference = media.first(where: { $0.contentKey == recording.key }) else {
                throw HarnessError.invalid("The project's source video is missing. Relink it in VoxClip.")
            }
            return RenderRecording(region: recording.region, url: try url(for: reference))
        }
        result.footage = try request.footage.map { input in
            guard let reference = media.first(where: { $0.footageKey == input.entry.footage.sourceKey }) else {
                throw HarnessError.invalid("A companion recording is missing. Relink it in VoxClip.")
            }
            // Checked just now: the composition doesn't hash it again.
            return ClipFootageRenderInput(entry: input.entry, url: try url(for: reference))
        }
        for image in (request.effects?.imageURLs ?? [:]).values {
            guard let identity = identity(of: image) else {
                throw HarnessError.invalid("An illustration on the clip is missing. Make it again in VoxClip.")
            }
            files[image] = identity
        }
        result.restrictsReferences = true
        result.checkedFiles = files
        return result
    }
}
