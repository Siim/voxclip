import Foundation

/// The files a harness read may open, and what it may show (ADR-R52; scene plan package 2, review cause 1). A source read and
/// a finished read check every recording and footage file by one rule and open only the addresses it gives back.
public enum HarnessMedia {
    /// The rule for one recording: its saved absolute path, or its path relative to the project, that is a regular file and
    /// not a link, an MP4, M4V or MOV, of the saved size and content key. Nil when neither is.
    public static func verified(_ reference: MediaReference, projectURL: URL?) -> URL? {
        var candidates = [URL(fileURLWithPath: reference.absolutePath, isDirectory: false)]
        if let relative = reference.relativePath, let projectURL {
            candidates.append(projectURL.deletingLastPathComponent().appendingPathComponent(relative).standardizedFileURL)
        }
        return candidates.first { candidate in
            guard ["mp4", "mov", "m4v"].contains(candidate.pathExtension.lowercased()),
                  let info = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size == reference.sizeBytes else { return false }
            return (try? JSONProjectStore.contentKey(for: candidate)) == reference.contentKey
        }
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
    /// `missing`'s sentence. Blocking: run it on an I/O queue, never on the main actor.
    public static func binding(_ request: RenderRequest, project: Project, projectURL: URL?) throws -> RenderRequest {
        let media = [project.media.source] + project.media.additionalSources
        var checked: [String: URL] = [:]
        func url(for reference: MediaReference) throws -> URL {
            if let url = checked[reference.contentKey] { return url }
            guard let url = verified(reference, projectURL: projectURL) else { throw HarnessError.invalid(missing(reference, in: project)) }
            checked[reference.contentKey] = url
            return url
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
        result.restrictsReferences = true
        return result
    }
}
