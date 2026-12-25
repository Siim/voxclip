#if DEBUG
import Darwin
import Foundation
import Observation
import Testing
@testable import VoxClip
@testable import VoxClipCore
@testable import VoxClipMedia

private actor SweepSettingsStore: SettingsStore {
    let values: [String: JSONValue]
    let fails: Bool
    private let onLoad: (@Sendable () async -> Void)?
    init(exports: URL, fails: Bool = false, onLoad: (@Sendable () async -> Void)? = nil) {
        values = ["update.autoCheck": .bool(false), "export.folder": .string(exports.path)]
        self.fails = fails
        self.onLoad = onLoad
    }
    func load() async throws -> SettingsDocument {
        await onLoad?()
        if fails { throw VoxClipError.projectUnreadable("settings") }
        return SettingsDocument(values: values)
    }
    func save(_ settings: SettingsDocument) async throws {}
    func flush() async throws {}
}

/// Launch sweeps the Voice Lab scratch a quit, crash or relaunch left behind: take mixes and asset copies whose owner
/// process is gone. It used to sweep only Scratch, the cache, tmp and exports, so these stayed forever.
@Suite(.serialized, .timeLimit(.minutes(1)), .offlineFixtures)
@MainActor struct VoiceLabStartupSweepTests {
    @Test func launchRemovesScratchLeftByAProcessThatIsGone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-startup-sweep-\(UUID().uuidString)", isDirectory: true)
        let scratch = root.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch.appendingPathComponent("calibration-timing"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .running(let me) = VoiceLabAssetRecovery.ownerStatus(getpid()) else { Issue.record("no owner for this process"); return }
        let parent = Darwin.open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(parent >= 0)
        defer { Darwin.close(parent) }
        // Another VoxClip's scratch from before its relaunch: the same pid number, an earlier start.
        let left = try VoiceLabAssetRecovery.Operation(parent: parent, owner: .init(pid: me.pid, seconds: me.seconds - 3_600, microseconds: me.microseconds))
        let live = try VoiceLabAssetRecovery.Operation(parent: parent)
        for operation in [left, live] {
            try Data([0, 1]).write(to: scratch.appendingPathComponent(operation.name).appendingPathComponent("mixed.wav"))
        }
        let app = AppModel(settingsStore: SweepSettingsStore(exports: root.appendingPathComponent("Exports")),
                           locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.voiceRecoveryForTests = {}
        await app.start()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: scratch.path))
        #expect(!names.contains(left.name) && !names.contains(VoiceLabAssetRecovery.intentName(left.name)), "\(names)")
        #expect(names.contains(live.name) && names.contains("calibration-timing"), "\(names)")
        withExtendedLifetime((left, live)) {}
    }

    /// Launch sweeps the temporary files of saved Rewrite proposals beside the scratch: one left by a crash an hour ago or
    /// more goes, one a write may still be making stays. Records stay whatever their age or state (review 3b): one 60 days
    /// unused or broken is ignored when read, and no launch can take a record another copy of the app writes meanwhile.
    @Test func launchSweepsOnlyTemporaryFilesOfSavedRewrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-startup-rewrite-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paidRoot = root.appendingPathComponent("VoiceLab", isDirectory: true)
        func record(_ project: String, savedAt: Date, under store: URL) throws -> URL {
            let url = try #require(RewriteSavedProposalStore.url(paidRoot: store, projectId: project, scope: "full"))
            let saved = RewriteSavedProposal(projectId: project, scope: "full", inputs: "x", instruction: "", changes: [], kept: [], pricedAnyway: [],
                                             voiceRecordID: nil, patchTakes: 1, patchUSD: 0.04, patchRequests: [], wholeClip: nil, savedAt: savedAt)
            try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(saved), to: url)
            return url
        }
        let expired = Date().addingTimeInterval(-61 * 86_400)
        let old = try record("p-old", savedAt: expired, under: paidRoot)
        let fresh = try record("p-fresh", savedAt: Date().addingTimeInterval(-59 * 86_400), under: paidRoot)
        let external = root.appendingPathComponent("Elsewhere")
        let outside = try record("p-outside", savedAt: expired, under: external)
        try FileManager.default.createSymbolicLink(at: paidRoot.appendingPathComponent("p-link"),
                                                  withDestinationURL: external.appendingPathComponent("p-outside"))
        let corrupt = try #require(RewriteSavedProposalStore.url(paidRoot: paidRoot, projectId: "p-fresh", scope: "clip:never-opened"))
        try Data("corrupt".utf8).write(to: corrupt)
        let folder = fresh.deletingLastPathComponent()
        let crashed = folder.appendingPathComponent(".x.json.crashed.partial"), writing = folder.appendingPathComponent(".x.json.writing.partial")
        try Data([1]).write(to: crashed); try Data([1]).write(to: writing)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3_600)], ofItemAtPath: crashed.path)
        let app = AppModel(settingsStore: SweepSettingsStore(exports: root.appendingPathComponent("Exports")),
                           locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.voiceRecoveryForTests = {}
        await app.start()
        #expect(FileManager.default.fileExists(atPath: old.path), "a record 60 days unused stays, ignored")
        #expect(FileManager.default.fileExists(atPath: fresh.path), "one still in its 60 days stays")
        #expect(FileManager.default.fileExists(atPath: corrupt.path), "a broken record stays, ignored")
        #expect(FileManager.default.fileExists(atPath: outside.path), "launch never sweeps a project outside its paid store")
        #expect(!FileManager.default.fileExists(atPath: crashed.path) && FileManager.default.fileExists(atPath: writing.path))
    }

    /// Startup populates `recent` and loads settings before running the four Voice Lab disk sweeps,
    /// so Home does not stall behind housekeeping while every launch still completes all sweeps.
    @Test func launchSetsRecentAndLoadsSettingsBeforeVoiceLabSweeps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-startup-order-\(UUID().uuidString)", isDirectory: true)
        let paidRoot = root.appendingPathComponent("VoiceLab", isDirectory: true)
        let scratch = root.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .running(let me) = VoiceLabAssetRecovery.ownerStatus(getpid()) else { Issue.record("no owner for this process"); return }
        let parent = Darwin.open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(parent >= 0)
        defer { Darwin.close(parent) }
        let left = try VoiceLabAssetRecovery.Operation(parent: parent, owner: .init(pid: me.pid, seconds: me.seconds - 3_600, microseconds: me.microseconds))
        let leftFolder = scratch.appendingPathComponent(left.name)
        try Data([0, 1]).write(to: leftFolder.appendingPathComponent("mixed.wav"))
        // A saved Rewrite's temporary file a crash left two hours ago: the launch sweep removes it.
        let records = try #require(RewriteSavedProposalStore.url(paidRoot: paidRoot, projectId: "p-old", scope: "full")).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let oldURL = records.appendingPathComponent(".x.json.crashed.partial")
        try Data([1]).write(to: oldURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3_600)], ofItemAtPath: oldURL.path)

        let sentinel = root.appendingPathComponent("sentinel.voxclip")
        final class Observation: @unchecked Sendable {
            var sweptBeforeSettingsLoad = 0
            var recentReplacedBeforeSettingsLoad = false
            weak var app: AppModel?
        }
        let observation = Observation()
        let store = SweepSettingsStore(exports: root.appendingPathComponent("Exports")) {
            if !FileManager.default.fileExists(atPath: oldURL.path) { observation.sweptBeforeSettingsLoad += 1 }
            if !FileManager.default.fileExists(atPath: leftFolder.path) { observation.sweptBeforeSettingsLoad += 1 }
            observation.recentReplacedBeforeSettingsLoad = await MainActor.run { observation.app?.recent != [sentinel] }
        }
        let app = AppModel(settingsStore: store, locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        observation.app = app
        app.recent = [sentinel]
        app.voiceRecoveryForTests = {}
        await app.start()

        #expect(observation.recentReplacedBeforeSettingsLoad, "recent must be populated before settings load")
        #expect(observation.sweptBeforeSettingsLoad == 0, "Voice Lab sweeps ran before settings loaded (\(observation.sweptBeforeSettingsLoad) files already gone)")
        #expect(app.settingsLoaded)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path), "saved Rewrites' old temporary files must still be swept at launch")
        #expect(!FileManager.default.fileExists(atPath: leftFolder.path), "stale scratch must still be swept at launch")
        withExtendedLifetime(left) {}
    }

    /// Opening a project the moment Home lists it keeps its saved failed export, in memory and on disk: the saved summaries
    /// are merged before `recent` is published. Opened before they were in, it recorded no failure over the saved one.
    @Test func launchMergesSavedSummariesBeforeHomeListsProjects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-startup-summaries-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        let file = root.appendingPathComponent("failed-export.voxclip")
        try ProjectJSON.encoder().encode(project).write(to: file)
        let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        let failed = ProjectSummary(projectID: project.id, title: "Failed export", editedDurationSeconds: 30, sourceDurationSeconds: 30,
                                    clipCount: 0, pendingDecisionCount: 0, lastOpenedAt: earlier, lastModifiedAt: project.modifiedAt,
                                    lastExportState: .failed, lastTranscriptionState: .succeeded, hasAIVoice: false)
        try await ProjectSummaryFile(dataDirectory: root).update { $0.recordSave(failed); $0.recordOpen(failed, at: earlier) }

        final class Observation: @unchecked Sendable {
            var listed = false
            var listedWith: ProjectJobState?
            var opening: Task<Void, Never>?
            weak var app: AppModel?
        }
        let observation = Observation()
        // Settings load right after Home lists its projects; they wait here until the project is open.
        let store = SweepSettingsStore(exports: root.appendingPathComponent("Exports")) {
            _ = await TestDeadline.until(timeout: .seconds(50)) { await MainActor.run { observation.app?.shell.editor != nil } }
        }
        let app = AppModel(settingsStore: store, locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        observation.app = app
        app.voiceRecoveryForTests = {}
        app.recent = [root.appendingPathComponent("sentinel.voxclip")]
        withObservationTracking { _ = app.recent } onChange: {
            MainActor.assumeIsolated {
                observation.listed = true
                observation.listedWith = app.projectSummaries.projects[project.id]?.lastExportState
                // Opened as soon as Home could open it.
                observation.opening = Task { @MainActor in
                    let document = VoxClipDocument(project: project, demo: false)
                    document.fileURL = file
                    await app.shell.attachForTesting(document, selection: .fullTake, preview: nil)
                }
            }
        }
        await app.start()
        try await TestDeadline.value(observation.opening, "open the listed project", timeout: .seconds(50))
        defer { app.shell.editor?.close() }

        #expect(observation.listed)
        #expect(observation.listedWith == .failed, "the saved summaries are in before Home lists a project")
        #expect(app.projectSummaries.projects[project.id]?.lastExportState == .failed)
        #expect((app.projectSummaries.projects[project.id]?.lastOpenedAt ?? .distantPast) > earlier, "the open is recorded")
        await app.summaryWrite?.value
        let persisted = try await ProjectSummaryFile(dataDirectory: root).load()
        #expect(persisted.projects[project.id]?.lastExportState == .failed, "the failed export survives on disk")
    }

    /// Even when settings fail to load, the launch Voice Lab sweeps still run.
    @Test func launchStillSweepsVoiceLabWhenSettingsFail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-startup-fail-\(UUID().uuidString)", isDirectory: true)
        let paidRoot = root.appendingPathComponent("VoiceLab", isDirectory: true)
        let scratch = root.appendingPathComponent("VoiceLabScratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .running(let me) = VoiceLabAssetRecovery.ownerStatus(getpid()) else { Issue.record("no owner for this process"); return }
        let parent = Darwin.open(scratch.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(parent >= 0)
        defer { Darwin.close(parent) }
        let left = try VoiceLabAssetRecovery.Operation(parent: parent, owner: .init(pid: me.pid, seconds: me.seconds - 3_600, microseconds: me.microseconds))
        let leftFolder = scratch.appendingPathComponent(left.name)
        try Data([0, 1]).write(to: leftFolder.appendingPathComponent("mixed.wav"))
        // A saved Rewrite's temporary file a crash left two hours ago: the launch sweep removes it.
        let records = try #require(RewriteSavedProposalStore.url(paidRoot: paidRoot, projectId: "p-old", scope: "full")).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let oldURL = records.appendingPathComponent(".x.json.crashed.partial")
        try Data([1]).write(to: oldURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3_600)], ofItemAtPath: oldURL.path)

        let app = AppModel(settingsStore: SweepSettingsStore(exports: root.appendingPathComponent("Exports"), fails: true),
                           locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.voiceRecoveryForTests = {}
        await app.start()

        #expect(!app.settingsLoaded)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(!FileManager.default.fileExists(atPath: leftFolder.path))
        withExtendedLifetime(left) {}
    }
}
#endif
