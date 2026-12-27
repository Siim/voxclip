import ArgumentParser
import Foundation
import Synchronization
import VoxClipCore

/// The project file a `scene` or `sound` command edits: read once, and saved only while the file still holds the bytes
/// it was read from, so a project saved elsewhere meanwhile (the app, another command) is never overwritten and a file
/// removed meanwhile is not written again (review of 6c, finding 1).
enum CLIProjectFile {
    static let changedMeanwhile = "The project file changed meanwhile. Nothing was saved; run the command again."

    #if DEBUG
    /// Called after a command has read the file and before it saves it (tests: two commands at once, a file removed).
    static let afterLoading = Mutex<(@Sendable () async -> Void)?>(nil)
    #endif

    /// The project at `url` and the bytes it was read from: one read, so the two always agree.
    static func load(_ url: URL) async throws -> (project: Project, loaded: Data) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw VoxClipError.projectUnreadable("/: the project file could not be opened") }
        let project = try await JSONProjectStore().loadReportingWarnings(data).0
        #if DEBUG
        if let hook = afterLoading.withLock({ $0 }) { await hook() }
        #endif
        return (project, data)
    }

    /// Saves `project` over `url` only while the file still holds `loaded`. The store compares directly before it
    /// replaces the file; two commands within those same few milliseconds are not told apart (no lock between
    /// processes), and that is left.
    static func save(_ project: Project, to url: URL, loaded: Data) async throws {
        do { _ = try await JSONProjectStore().saveSnapshot(project, to: url, overwrite: true, replacing: loaded) }
        catch is JSONProjectStore.ChangedMeanwhile { throw ValidationError(changedMeanwhile) }
    }
}
