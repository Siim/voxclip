import Foundation
import Testing
@testable import VoxClipCore

/// One rule for every file a harness read opens (review cause 1): the source reader's, shared by the finished picture.
@Suite struct HarnessMediaTests {
    static func file(_ name: String, bytes: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: url)
        return url
    }

    static func reference(_ url: URL, relative: String? = nil) throws -> MediaReference {
        MediaReference(absolutePath: url.path, relativePath: relative,
                       sizeBytes: Int64(try Data(contentsOf: url).count), durationSeconds: 2,
                       contentKey: try JSONProjectStore.contentKey(for: url))
    }

    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("harness-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func project(_ source: MediaReference, companions: [MediaReference] = []) -> Project {
        var media = ProjectMedia(source: source)
        media.additionalSources = companions
        return Project(id: "00000000-0000-4000-8000-000000000001", createdAt: Date(timeIntervalSince1970: 0),
                       modifiedAt: Date(timeIntervalSince1970: 0), savedBy: ProjectWriter(version: "9.8.7"), media: media,
                       transcript: nil, edits: ProjectEdits(clips: []))
    }

    @Test func theRuleRefusesALinkAnotherKindOfFileAndADifferentFileAndFindsTheRelativeCopy() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try Self.file("take.mov", bytes: "the take", in: directory)
        let saved = try Self.reference(movie)
        #expect(HarnessMedia.verified(saved, projectURL: nil) == movie)
        // A link to the same bytes is refused.
        let link = directory.appendingPathComponent("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: movie)
        var linked = saved
        linked.absolutePath = link.path
        #expect(HarnessMedia.verified(linked, projectURL: nil) == nil)
        // The same bytes with another extension are refused.
        let text = try Self.file("take.txt", bytes: "the take", in: directory)
        var other = saved
        other.absolutePath = text.path
        #expect(HarnessMedia.verified(other, projectURL: nil) == nil)
        // Another file at the saved path is refused.
        try Data("a different take".utf8).write(to: movie)
        #expect(HarnessMedia.verified(saved, projectURL: nil) == nil)
        // The saved path gone, the copy beside the project is used.
        let folder = directory.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = try Self.file("take.mov", bytes: "the take", in: folder)
        var moved = saved
        moved.absolutePath = directory.appendingPathComponent("gone.mov").path
        moved.relativePath = "take.mov"
        #expect(HarnessMedia.verified(moved, projectURL: folder.appendingPathComponent("Talk.voxclip")) == copy.standardizedFileURL)
    }

    @Test func aMissingRecordingIsNamedByItsPlaceNeverByItsName() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.reference(try Self.file("Interview with Ada.mov", bytes: "one", in: directory))
        let second = try Self.reference(try Self.file("Ada private screen.mov", bytes: "two", in: directory))
        let project = Self.project(source, companions: [second])
        #expect(HarnessMedia.missing(second, in: project) == "The second recording is missing. Relink it in VoxClip.")
        #expect(HarnessMedia.missing(source, in: project) == "The project's source video is missing. Relink it in VoxClip.")
        let words = HarnessFinishedPicture.reason(VoxClipError.recordingMissing("Ada private screen"))
        #expect(!words.contains("Ada") && words.hasSuffix("Relink it in VoxClip."))
    }

    @Test func aRenderOpensOnlyTheAddressesTheRuleGivesAndForbidsOutsideReferences() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try Self.file("take.mov", bytes: "the take", in: directory)
        let screen = try Self.file("screen.mov", bytes: "a screen recording", in: directory)
        let project = Self.project(try Self.reference(movie), companions: [try Self.reference(screen)])
        let entry = ClipFootage(id: "cut", clipID: "a", kind: .bRoll, start: 0, end: 1,
                                footage: .init(sourceKey: project.media.additionalSources[0].footageKey, start: 0))
        var request = RenderRequest(sourceURL: directory.appendingPathComponent("elsewhere.mov"),
                                    plan: EditPlan(sampleRate: 48_000, totalSamples: 96_000, kept: [MediaInterval(startSample: 0, endSample: 96_000)]),
                                    output: OutputSpec(size: PixelSize(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000))
        request.footage = [ClipFootageRenderInput(entry: entry, url: directory.appendingPathComponent("unchecked.mov"), expectedKey: "x")]
        let bound = try HarnessMedia.binding(request, project: project, projectURL: nil)
        #expect(bound.sourceURL == movie && bound.footage.map(\.url) == [screen])
        #expect(bound.footage.first?.expectedKey == nil)
        #expect(bound.restrictsReferences)
        // The companion swapped for another file: refused by its place, before anything opens it.
        try Data("someone else's screen".utf8).write(to: screen)
        #expect(throws: HarnessError.self) { try HarnessMedia.binding(request, project: project, projectURL: nil) }
        do { _ = try HarnessMedia.binding(request, project: project, projectURL: nil) } catch {
            #expect(error.localizedDescription == "The second recording is missing. Relink it in VoxClip.")
        }
    }

    @Test func onlyRecordingsOnTheProjectClockAreReadable() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.reference(try Self.file("take.mov", bytes: "the take", in: directory))
        let screen = try Self.reference(try Self.file("screen.mov", bytes: "a screen recording", in: directory))
        let readable = HarnessMedia.readableFootageKeys(in: Self.project(source, companions: [screen]))
        #expect(readable.contains(source.footageKey))
        #expect(!readable.contains(screen.footageKey))
    }
}
