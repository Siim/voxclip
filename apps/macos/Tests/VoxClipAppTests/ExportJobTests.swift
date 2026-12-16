#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip
import VoxClipTestSupport

@Suite("Export job", .serialized, .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR"), .offlineFixtures)
@MainActor struct ExportJobTests {
    /// #114 I5: Keep All and Export keeps the pending turns, a chat decision, so the chat's request notice from before it goes.
    @Test func keepAllAndExportRetiresTheChatsRequestNotice() async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.agentChat.pictureUnavailable(.clip(nil))
        #expect(editor.agentChat.notice == AgentChatViewModel.pictureUnavailableNotice)
        editor.presentExport(clipIDs: [], folder: folder)
        editor.activateExportEntry()
        await editor.exportTask?.value
        #expect(editor.pendingExportLine == nil)
        #expect(editor.agentChat.notice == nil)
    }

    /// #114 L1: keeping the pending turns is the chat's decision, so File › Keep All and Export waits while a turn can
    /// publish. During the next request's check and while it runs, it keeps nothing, renders nothing and says why; once the
    /// turn ends it works.
    @Test func keepAllAndExportWaitsForTheChatTurn() async throws {
        let (checking, checkStarted) = AsyncStream<Void>.makeStream()
        let (checked, finishCheck) = AsyncStream<Void>.makeStream()
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let checks = Count()
        let done: JSONValue = .object(["say": .string("Read it."), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(script: [{ _, model in
            runStarted.yield(())
            for await _ in ran { break }
            return RawCompletion(object: done, model: model, stop: .complete)
        }], availability: {
            guard checks.next() == 1 else { return .ready }
            checkStarted.yield(())
            for await _ in checked { break }
            return .ready
        })
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1, connector: connector)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func waits() async {
            #expect(editor.exportEntryBlockers.first?.reason == "Stop the running turn to export.")
            editor.presentExport(clipIDs: [], folder: folder)
            editor.activateExportEntry()
            await editor.exportTask?.value
            #expect(editor.pendingExportLine != nil)
            #expect(await exporter.jobs.isEmpty)
        }
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in checking { break }
        await waits()
        finishCheck.yield(())
        finishCheck.finish()
        for await _ in running { break }
        await waits()
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        #expect(editor.exportEntryBlockers.isEmpty)
        editor.activateExportEntry()
        await editor.exportTask?.value
        #expect(editor.pendingExportLine == nil)
        #expect(await !exporter.jobs.isEmpty)
    }

    /// #138: an Export dialog opened before a turn starts disables Keep All and Export (and Try again) with the running-turn
    /// reason while the turn runs, refuses final commit during the run, and works again once the turn ends.
    @Test func openExportDialogBlocksKeepAllAndExportWhileATurnRuns() async throws {
        let (connector, running, finishRun) = heldTurn()
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1, connector: connector)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Open the ordinary Export dialog BEFORE the turn starts.
        editor.presentExport(clipIDs: [], folder: folder)
        #expect(editor.exportJob.isOpen)
        let targets = editor.exportEntryTargets
        let aspects = editor.exportEntryAspects
        #expect(editor.exportBlockers(targets, aspects: aspects).isEmpty)

        // Start a chat turn while the Export dialog is already open.
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in running { break }

        #expect(editor.agentChat.turnCanPublish)
        #expect(editor.exportBlockers(targets, aspects: aspects).first?.reason == "Stop the running turn to export.")
        editor.beginExport(targets: targets, folder: folder, aspects: aspects)
        await editor.exportTask?.value
        #expect(editor.pendingExportLine != nil)
        #expect(await exporter.jobs.isEmpty)

        // The Export panel's Try again button must also check blockers and show the reason.
        let exportSource = try source("ExportJob.swift")
        #expect(exportSource.contains("Button(\"Try again\") { model.beginExport(targets: targets, folder: folder, aspects: aspects) }"))

        finishRun.yield(())
        finishRun.finish()
        await sending.value

        #expect(!editor.agentChat.turnCanPublish)
        #expect(editor.exportBlockers(targets, aspects: aspects).isEmpty)
        editor.beginExport(targets: targets, folder: folder, aspects: aspects)
        await editor.exportTask?.value
        #expect(editor.pendingExportLine == nil)
        #expect(await !exporter.jobs.isEmpty)
    }

    /// #114 RM1: Make it postable's Export would keep the pending turn, so while a chat turn runs it is disabled with the
    /// reason, and a click copies nothing and renders nothing. Once the turn ends it exports, then copies the post text.
    @Test func makeItPostableExportWaitsForTheChatTurn() async throws {
        let (connector, running, finishRun) = heldTurn()
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1, connector: connector)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var fixture = editor.project
        fixture.export.folder = folder.path
        editor.replace(fixture, name: "Fixture export settings")
        let run = MakeItRun(clipID: "five-1", cap: 2)
        run.phase = .ready
        run.postText = "Post for clip one"
        editor.makeIt.insert(run)
        editor.makeIt.style = MakeItStyle(shapes: [.portrait])
        var copied: [String] = []
        editor.pasteboardOverride = { copied.append($0) }
        #expect(editor.canMakeItExport(run))
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in running { break }
        #expect(!editor.canMakeItExport(run))
        #expect(editor.makeItExportUnavailable(run) == "Stop the running turn to export.")
        editor.makeItExport(run)
        await editor.exportTask?.value
        #expect(copied.isEmpty, "nothing is copied for an export that didn't start")
        #expect(editor.pendingExportLine != nil)
        #expect(await exporter.jobs.isEmpty)
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        #expect(editor.canMakeItExport(run) && editor.makeItExportUnavailable(run) == nil)
        editor.makeItExport(run)
        #expect(copied.count == 1)
        await editor.exportTask?.value
        #expect(editor.pendingExportLine == nil)
        #expect(await !exporter.jobs.isEmpty)
    }

    /// #114 RM4: the export review's Centre captions and re-export would keep the pending turn, so while a chat turn runs
    /// it isn't offered, and one shown before does nothing: the captions never move without their export. Captions in the
    /// band are what it fixes, so that blocker alone doesn't hold it back.
    @Test func centreCaptionsWaitsForTheChatTurn() async throws {
        let (connector, running, finishRun) = heldTurn()
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1, connector: connector)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        let low = CaptionPosition(x: 0.5, y: 0.98)
        var fixture = editor.project
        fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": low])
        editor.replace(fixture, name: "Fixture captions")
        let review = ClipExportReview(url: folder.appendingPathComponent("five-1.mp4"), aspect: .portrait, report: nil, captionPosition: low)
        #expect(editor.exportBlockers([.clip("five-1")], aspects: [.portrait]).map(\.rule) == ["caption_band"])
        let shownBefore = try #require(editor.exportCaptionFix(review, clipID: "five-1"))
        let sending = Task { await editor.agentChat.send("Read the clips") }
        for await _ in running { break }
        #expect(editor.exportCaptionFix(review, clipID: "five-1") == nil)
        shownBefore()
        #expect(editor.project.captions.positionByAspect["9:16"] == low, "the captions stay without their export")
        #expect(!editor.exporting)
        #expect(await exporter.jobs.isEmpty)
        finishRun.yield(())
        finishRun.finish()
        await sending.value
        let fix = try #require(editor.exportCaptionFix(review, clipID: "five-1"))
        fix()
        #expect(editor.project.captions.positionByAspect["9:16"] == CaptionPosition(x: 0.5, y: 0.5))
        await editor.exportTask?.value
        #expect(editor.pendingExportLine == nil)
        #expect(await !exporter.jobs.isEmpty)
    }

    /// #146: Centre captions and re-export refuses before moving captions while a VoxConvo post runs,
    /// including a closure captured before the post started.
    @Test func centreCaptionsDoesNotMoveWhileVoxConvoPostRuns() async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        let low = CaptionPosition(x: 0.5, y: 0.98)
        var fixture = editor.project
        fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": low])
        editor.replace(fixture, name: "Fixture captions")
        let review = ClipExportReview(url: folder.appendingPathComponent("five-1.mp4"), aspect: .portrait, report: nil, captionPosition: low)
        let shownBefore = try #require(editor.exportCaptionFix(review, clipID: "five-1"))
        editor.exportJob.voxConvo.running = true
        #expect(editor.exportCaptionFix(review, clipID: "five-1") == nil)
        shownBefore()
        #expect(editor.project.captions.positionByAspect["9:16"] == low, "captions stay put while a VoxConvo post runs")
        #expect(!editor.exporting)
        #expect(await exporter.jobs.isEmpty)
        editor.exportJob.voxConvo.running = false
        let fix = try #require(editor.exportCaptionFix(review, clipID: "five-1"))
        fix()
        #expect(editor.project.captions.positionByAspect["9:16"] == CaptionPosition(x: 0.5, y: 0.5))
        await editor.exportTask?.value
        #expect(await !exporter.jobs.isEmpty)
    }

    /// #146: Make it postable's Export, Claude mode's Export all, and chat proposal Export all wait
    /// with the same disabled reason while a VoxConvo post runs, copying and rendering nothing.
    @Test func exportControlsWaitWhileVoxConvoPostRuns() async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var fixture = editor.project
        let clip = try #require(fixture.edits.clips.first { $0.id == "five-1" })
        fixture.edits.clips = [clip]
        fixture.export.folder = folder.path
        let turn = AgentTurn(id: "export", createdAt: Date(), request: .init(text: "Export both shapes"),
                             connector: "fixture", model: "fixture", state: .pending)
        editor.replace(try AgentTurns.record(turn, in: fixture, threadId: "thread"), name: "Fixture export proposal")
        let run = MakeItRun(clipID: "five-1", cap: 2)
        run.phase = .ready
        run.postText = "Post for clip one"
        editor.makeIt.insert(run)
        editor.claudeMode.clipIDs = [run.clipID]
        editor.claudeMode.phase = .done
        editor.makeIt.style = MakeItStyle(shapes: [.portrait])
        var copied: [String] = []
        editor.pasteboardOverride = { copied.append($0) }
        #expect(editor.canMakeItExport(run) && editor.makeItExportUnavailable(run) == nil)
        #expect(editor.canClaudeExportAll && editor.claudeExportAllUnavailable == nil)
        #expect(editor.agentChat.proposalExportReason == nil)

        editor.exportJob.voxConvo.running = true
        let expected = "Wait for the VoxConvo post to finish."
        #expect(editor.exportStartReason(targets: [.clip("five-1")], aspects: [.portrait]) == expected)
        #expect(!editor.canMakeItExport(run))
        #expect(editor.makeItExportUnavailable(run) == expected)
        #expect(!editor.canClaudeExportAll)
        #expect(editor.claudeExportAllUnavailable == expected)
        #expect(editor.agentChat.proposalExportReason == expected)
        editor.makeItExport(run)
        editor.claudeExportAll()
        editor.agentChat.exportProposal()
        await editor.exportTask?.value
        #expect(copied.isEmpty)
        #expect(!editor.exporting)
        #expect(await exporter.jobs.isEmpty)

        editor.exportJob.voxConvo.running = false
        #expect(editor.exportStartReason(targets: [.clip("five-1")], aspects: [.portrait]) == nil)
        #expect(editor.canMakeItExport(run) && editor.makeItExportUnavailable(run) == nil)
        #expect(editor.canClaudeExportAll && editor.claudeExportAllUnavailable == nil)
        #expect(editor.agentChat.proposalExportReason == nil)
    }

    @Test(arguments: [0, 2])
    func toolbarExportsBothShapesOnlyForPendingTurns(count: Int) async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: count)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var fixture = editor.project
        fixture.export.aspect = .square
        editor.replace(fixture, name: "Fixture export aspect")
        editor.presentExport(clipIDs: [], folder: folder)
        #expect(editor.exportTitle == (count == 0 ? "Export Video…" : "Keep All and Export · 16:9 + 9:16"))
        editor.activateExportEntry()
        if count == 0 {
            #expect(!editor.exporting)
            editor.beginExport(targets: editor.exportEntryTargets, folder: folder)
        }
        await editor.exportTask?.value
        #expect(await exporter.jobs.map(\.aspect) == (count == 0 ? [.square] : [.landscape, .portrait]))
        #expect(editor.pendingExportLine == nil)
    }

    @Test(arguments: [0, 1, 2])
    func keepsPendingTurnsBeforeExport(count: Int) async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: count)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let targets: [ExportTarget] = [.clip("five-1")]
        #expect(editor.exportPrimaryTitle(targets) == (count == 0 ? "Export Clip 1" : "Keep All and Export · 16:9"))
        let approval = VoxConvoExportState.Approval(handle: "creator", text: "My draft", addDisclosure: false)
        #expect(editor.exportPrimaryTitle(targets, publish: approval) == (count == 0 ? "Export & post" : "Keep All, Export & post · 16:9"))
        #expect(editor.pendingExportLine == [nil, "Keeps the pending turn, then exports what you hear.", "Keeps the 2 pending turns, then exports what you hear."][count])
        if count > 0 {
            #expect(editor.exportPrimaryTitle(targets, aspects: [.landscape, .portrait]) == "Keep All and Export · 16:9 + 9:16")
        }
        editor.beginExport(targets: targets, folder: folder)
        #expect(editor.project.agentThread?.turns.map(\.state) == (count == 0 ? nil : Array(repeating: .kept, count: count)))
        await editor.exportTask?.value
        #expect(await exporter.jobs.count == 1)
    }

    @Test func fullTakeCannotKeepAConflictingTurnWithoutClips() async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var fixture = editor.project
        fixture.edits.clips.removeAll()
        fixture.captions.styleId = "off"
        var proposed = fixture
        proposed.captions.styleId = "vox-highlight"
        let change = try #require(try AgentTurns.change(from: fixture, to: proposed, id: "style", label: "Style", undoName: "Style"))
        proposed = try AgentTurns.record(.init(id: "turn", createdAt: Date(), request: .init(text: "Edit"),
                                              connector: "fixture", model: "fixture", state: .pending, changes: [change]), in: proposed, threadId: "thread")
        proposed.captions.styleId = "fixture-later-style"
        editor.replace(proposed, name: "Fixture conflict")
        let blockers = editor.exportBlockers([.fullEdit])
        #expect(blockers.map(\.rule) == ["pending_conflict"])
        let blocker = try #require(blockers.first)
        #expect(blocker.fix == nil)
        #expect(blocker.reason == "A pending change conflicts with a later edit. Undo the later edit, then export again.")
        editor.beginExport(targets: [.fullEdit], folder: folder)
        await editor.exportTask?.value
        #expect(editor.project.agentThread?.turns.first?.isPending == true)
        #expect(await exporter.jobs.isEmpty)
    }

    @Test(arguments: [AspectRatio.portrait, .source])
    func pendingExportShowsAndAppliesCaptionFixBeforeKeeping(aspect: AspectRatio) async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        var fixture = editor.project
        fixture.export.aspect = aspect
        fixture.media.source.video = MediaVideo(width: 1080, height: 1920, frameRate: 30, rotationDegrees: 0)
        fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": .init(x: 0.5, y: 0.98)])
        editor.replace(fixture, name: "Fixture captions")
        let targets: [ExportTarget] = [.clip("five-1")]
        let blocker = try #require(editor.exportBlockers(targets).first { $0.rule == "caption_band" })
        #expect(blocker.reason == "Captions reach into the \(aspect.rawValue) bottom band.")
        #expect(blocker.fix == "Centre captions")
        editor.beginExport(targets: targets, folder: FileManager.default.temporaryDirectory)
        #expect(!editor.exporting && editor.project.agentThread?.turns.first?.isPending == true)
        #expect(await exporter.jobs.isEmpty)
        editor.fixExportBlocker(blocker)
        #expect(editor.exportBlockers(targets).isEmpty)
    }

    @Test func toolbarChecksPortraitWithSquareSaved() async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        var fixture = editor.project
        fixture.export.aspect = .square
        fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": .init(x: 0.5, y: 0.98)])
        editor.replace(fixture, name: "Fixture captions")
        shell.choose(.clip("five-1"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.presentExport(clipIDs: ["five-1"], folder: folder)
        #expect(editor.exportBlockers(editor.exportEntryTargets).isEmpty)
        #expect(editor.exportEntryBlockers.first?.reason == "Captions reach into the 9:16 bottom band.")
        editor.activateExportEntry()
        #expect(!editor.exporting && editor.project.agentThread?.turns.first?.isPending == true)
        #expect(await exporter.jobs.isEmpty)
    }

    @Test func chatExportUsesLiveCheckAfterCaptionFix() async throws {
        let shell = try await shell(exporter: RegressionExporter())
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        var fixture = editor.project
        let clip = try #require(fixture.edits.clips.first)
        fixture.edits.clips = [clip]
        fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": .init(x: 0.5, y: 0.98)])
        let savedCheck = AgentTurn.Check(ok: false, lines: ["Captions reach into the 9:16 bottom band."])
        let turn = AgentTurn(id: "export", createdAt: Date(), request: .init(text: "Export both shapes"),
                             connector: "fixture", model: "fixture", state: .pending, check: savedCheck)
        editor.replace(try AgentTurns.record(turn, in: fixture, threadId: "thread"), name: "Fixture export proposal")
        let targets: [ExportTarget] = [.clip(clip.id)]
        let aspects = AgentChatViewModel.proposalExportAspects
        let blocker = try #require(editor.exportBlockers(targets, aspects: aspects).first)
        #expect(editor.agentChat.proposalExportReason == blocker.reason)

        editor.fixExportBlocker(blocker)

        #expect(editor.exportBlockers(targets, aspects: aspects).isEmpty)
        #expect(editor.agentChat.exportTurn?.check == savedCheck)
        #expect(editor.agentChat.proposalExportReason == nil)
    }

    @Test func pendingExportOffersToLocateItsMissingRecording() async throws {
        let shell = try await shell(exporter: RegressionExporter(), pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.markRecordingMediaReady()
        editor.mediaResolved = false
        let name = try #require(ProjectClock.build(editor.project).regions.first?.label)
        let blocker = try #require(editor.exportBlockers([.clip("five-1")]).first)
        #expect(blocker.reason == "\(name) is missing. Locate it to export part 1. Your edits are all here.")
        #expect(blocker.fix == "Locate \(name)…")
    }

    @Test(arguments: [false, true], [false, true])
    func pendingExportAndRenderAgreeOnFootageIdentity(wrongContent: Bool, trimmedOut: Bool) async throws {
        let shell = try await shell(exporter: RegressionExporter(), pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let root = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: FileManager.default.temporaryDirectory, create: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("companion.mp4")
        let original = Data("original".utf8)
        try original.write(to: file)
        var fixture = editor.project
        var companion = fixture.media.source
        companion.absolutePath = (wrongContent ? file : root.appendingPathComponent("old/companion.mp4")).path
        companion.relativePath = file.lastPathComponent
        companion.sizeBytes = Int64(original.count)
        companion.contentKey = try JSONProjectStore.contentKey(for: file)
        if wrongContent && trimmedOut { try FileManager.default.removeItem(at: file) }
        else if wrongContent { try Data("replaced".utf8).write(to: file) }
        let clipID = "five-1"
        let span = try #require(ClipControlsProject.sourceSpan(of: clipID, in: fixture))
        let start = trimmedOut ? span.upperBound + 0.1 : span.lowerBound
        fixture.media.additionalSources.append(companion)
        fixture.media.footage.append(.init(id: "footage", clipID: clipID, kind: .bRoll, start: start,
                                           end: start + 0.1, footage: .init(sourceKey: companion.footageKey, start: 0)))
        editor.document.fileURL = root.appendingPathComponent("fixture.voxclip")
        editor.replace(fixture, name: "Fixture footage")
        let blockers = editor.exportBlockers([.clip(clipID)])
        if wrongContent && !trimmedOut {
            #expect(blockers.contains { $0.rule == "locate" && $0.media == companion })
        } else {
            #expect(blockers.isEmpty)
            let request = try await editor.renderRequest(target: .clip(clipID))
            #expect(request.footage.map(\.url) == (trimmedOut ? [] : [file]))
        }
    }

    @Test(arguments: [false, true])
    func fullTakeOnlyLocatesMissingRecordingsItUses(cut: Bool) async throws {
        let shared = try SharedResources.locate()
        var fixture = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")))
        let companion = fixture.media.additionalSources[0]
        var spoken = try #require(fixture.media.spokenSources?.first)
        var word = try #require(spoken.transcript.words.first)
        word.start = 0
        word.end = companion.durationSeconds
        spoken.transcript.words = [word]
        fixture.media.spokenSources = [spoken]
        fixture.edits.clips = []
        fixture.edits.cutWordIds = cut ? ["r2.\(word.id)"] : []
        fixture.edits.cutPauseIds = []
        fixture = try AgentTurns.record(.init(id: "turn", createdAt: Date(), request: .init(text: "Edit"),
                                              connector: "fixture", model: "fixture", state: .pending), in: fixture, threadId: "thread")
        let app = AppModel(settingsStore: RegressionSettingsStore())
        let editor = EditorModel(document: VoxClipDocument(project: fixture), app: app, preview: DemoPreviewEngine(), exporter: RegressionExporter())
        defer { editor.close() }
        let primaryKey = fixture.media.source.contentKey
        await editor.refreshRecordingMedia { url, reference in reference.contentKey == primaryKey ? .found(url) : .missing }
        #expect(editor.recordingIsConfirmedMissing(companion.contentKey))
        let plan = try RenderCallerInputs.editPlan(project: fixture)
        let region = try #require(ProjectClock.build(fixture).regions.last)
        #expect(plan.kept.contains { Int($0.startSample) >= region.offsetSamples } == !cut)
        #expect(editor.exportBlockers([.fullEdit]).contains { $0.media == companion } == !cut)
    }

    @Test(arguments: [false, true])
    func claudeExportAllDisclosesKeepAndDoesNotCopyWhenBlocked(blocked: Bool) async throws {
        let exporter = RegressionExporter()
        let shell = try await shell(exporter: exporter, pending: 1)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.app.styles = try CaptionStyleLibrary(shared: SharedResources.locate()).styles
        var fixture = editor.project
        fixture.export.folder = folder.path
        if blocked { fixture.captions = .init(styleId: "vox-highlight", positionByAspect: ["9:16": .init(x: 0.5, y: 0.98)]) }
        editor.replace(fixture, name: "Fixture export settings")
        let run = MakeItRun(clipID: "five-1", cap: 2)
        run.phase = .ready
        run.postText = "Post for clip one"
        editor.makeIt.insert(run)
        editor.claudeMode.clipIDs = [run.clipID]
        editor.claudeMode.phase = .done
        editor.makeIt.style = MakeItStyle(shapes: [.portrait])
        var copied: [String] = []
        editor.pasteboardOverride = { copied.append($0) }
        #expect(editor.claudeExportAllTitle == "Keep All and Export · 9:16")
        #expect(editor.canClaudeExportAll == !blocked)
        #expect(editor.claudeExportAllUnavailable == (blocked ? "Captions reach into the 9:16 bottom band." : nil))
        editor.claudeExportAll()
        let missing = folder.appendingPathComponent("Other.voxclip")
        let busy = "Wait for the export to finish saving, or cancel it before leaving this project."
        if !blocked {
            try #require(editor.claudeModeExportRunning)
            #expect(await shell.openProject(at: missing) == false)
            #expect(shell.notice == busy)
        }
        await editor.exportTask?.value
        if !blocked {
            #expect(await shell.openProject(at: missing) == false)
            #expect(shell.notice != busy)
        }
        #expect(copied == (blocked ? [] : [run.postText]))
        #expect(editor.project.agentThread?.turns.first?.isPending == blocked)
        #expect(await exporter.jobs.count == (blocked ? 0 : 1))
    }

    private func project() throws -> Project {
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.id = UUID().uuidString.lowercased()
        return project
    }
    private func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/VoxClip/" + name), encoding: .utf8)
    }
    @Test(arguments: [false, true])
    func exportEntryRetargetsAnOpenIdleJobWithoutDone(finished: Bool) async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        shell.choose(.clip("five-1")); editor.presentExport()
        if finished { editor.beginExport(targets: [.clip("five-1")], folder: folder); await editor.exportTask?.value; #expect(editor.exports.count == 1) }
        shell.choose(.clip("five-2")); editor.presentExport()
        #expect(editor.exportJob.requestedIDs == ["five-2"] && editor.exportClipIDs == ["five-2"])
        #expect(editor.exportJobContext == "Clip 2" && editor.exports.isEmpty)
        shell.choose(.fullTake); editor.presentExport()
        #expect(editor.exportJob.requestedIDs.isEmpty && editor.exportJobContext == "Full Edit")
    }
    @Test func aNewRewriteAndANewTurnBringTheirJobForwardWhileExportStaysAvailable() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        editor.app.set("voiceLab.enabled", .bool(true)); editor.app.set("voiceLab.betaNoticeAccepted", .bool(true))
        editor.presentExport()
        let session = RewriteSession(editor: editor, scope: .selection(0...2), envelope: nil, connector: nil)
        editor.rewrite = session
        #expect(shell.panelJob(for: editor) == .rewrite && PanelJob.available(in: editor).contains(.export))
        shell.choosePanelJob(.export, for: editor)
        session.task.show(.running, headline: PanelHeadline(text: "Rewriting"))
        #expect(editor.panelTask == nil && shell.panelJob(for: editor) == .export)
        session.sendApproved = true
        #expect(shell.panelJob(for: editor) == .rewrite)
        shell.choosePanelJob(.export, for: editor)
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .rewrite)
    }
    @Test func confirmingDifferentMediaRelinksTheCurrentScopeAndKeepsEdits() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("different media".utf8).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        await editor.prepareMediaRelink(url: url, probe: MediaProbeResult(durationSeconds: editor.project.media.source.durationSeconds, isPlayable: true))
        #expect(editor.mediaRelinkCandidate != nil)
        #expect(editor.announcements.contains("This file looks different. Use it anyway? \(url.lastPathComponent)"))
        shell.choose(.clip("five-2"))
        // The editor only reads while the banner waits (v5 f24): an export setting is refused, a caption move is not.
        var current = editor.project; current.export.quality = .high; editor.replace(current, name: "Change export quality")
        #expect(editor.project.export.quality != .high)
        var moved = editor.project; moved.captions.position = CaptionPosition(x: 0.5, y: 0.2); editor.replace(moved, name: "Move captions")
        await editor.confirmMediaRelink()
        #expect(editor.project.media.source.absolutePath == url.path && editor.mediaRelinkCandidate == nil)
        #expect(editor.project.captions.position == CaptionPosition(x: 0.5, y: 0.2) && editor.activeClip?.id == "five-2")
    }
    /// While the video is missing (f24c) and while a different-looking file waits for Use It (f24), the editor only reads
    /// (lead decision 7): the clip bar shows Rewrite, Tighten, Hook and the Ask field dimmed, a Rewrite open on the tab
    /// closes and none can start, Export and its entries are refused, and the status bar says why in the task's place.
    /// Use It gives the editor back.
    @Test func theEditorOnlyReadsUntilTheVideoIsConfirmed() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        shell.choose(.clip("five-1"))
        let bar = ClipBarView(model: editor, shell: shell)
        defer { bar.tearDown() }
        bar.frame = NSRect(x: 0, y: 0, width: 652, height: ShellMetrics.clipBar)
        func lay() { bar.render(); bar.layoutSubtreeIfNeeded() }
        func dimmed() -> Bool {
            let verbs: [NSControl] = [bar.rewrite, bar.tighten, bar.hook, bar.ask]
            return bar.variant == .readOnly("five-1") && verbs.allSatisfy { !$0.isHidden && !$0.isEnabled } && !bar.picker.isHidden
                && bar.isAccessibilityElement() && bar.accessibilityLabel() == "Clip 1 tools"
        }
        func refused() -> Bool {
            !editor.capabilities.edit && !editor.capabilities.ai && !editor.capabilities.export && !editor.mediaExportable
                && editor.mutationEnabled(38) == false && editor.mutationEnabled(45) == false && editor.mutationEnabled(1) == false
        }
        lay()
        #expect(bar.variant == .scope("five-1") && bar.rewrite.isEnabled && editor.statusReadOnly == nil)
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(0...2), envelope: nil, connector: nil)
        // f24c: the video is missing.
        editor.mediaResolved = false; lay()
        #expect(dimmed() && refused() && editor.rewrite == nil)
        #expect(editor.statusReadOnly?.text == "Read-only until you locate the video" && editor.statusReadOnly?.lead == .symbol("exclamationmark.triangle"))
        #expect(StatusBarContent.make(app: editor.app, editor: editor, now: Date())[.task]?.text == "Read-only until you locate the video")
        #expect(bar.rewrite.toolTip == "Read-only until you locate the video" && editor.exportUnavailable == "Locate the video to export.")
        // f24: a different-looking file waits for Use It.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("different media".utf8).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        editor.mediaResolved = true
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(0...2), envelope: nil, connector: nil)
        await editor.prepareMediaRelink(url: url, probe: MediaProbeResult(durationSeconds: editor.project.media.source.durationSeconds, isPlayable: true))
        lay()
        #expect(editor.mediaRelinkCandidate != nil && dimmed() && refused() && editor.rewrite == nil)
        #expect(editor.statusReadOnly?.text == "Read-only until you confirm the video" && editor.exportUnavailable == "Confirm the video to export.")
        editor.runRewrite(); editor.presentExport()
        #expect(editor.rewrite == nil && !editor.exportJob.isOpen && shell.panelJob(for: editor) == .transcript)
        // Use It: the editor edits again.
        await editor.confirmMediaRelink(); lay()
        #expect(editor.mediaRelinkCandidate == nil && editor.capabilities.edit && editor.mediaExportable && editor.statusReadOnly == nil)
        #expect(bar.variant == .scope("five-1") && bar.rewrite.isEnabled && bar.tighten.isEnabled && bar.ask.isEnabled)
    }
    /// A video that is not checked yet is not a missing one: as a project opens, and again as it reverts, Locate… and the
    /// read-only note wait until the video's check answers (on a slow or external volume that takes a while), and the
    /// clip bar and status bar stay as they were before the check.
    @Test func theReadOnlyNoteWaitsForTheVideosCheck() async throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        let editor = EditorModel(document: VoxClipDocument(project: try project()), app: app, preview: DemoPreviewEngine(), exporter: RegressionExporter())
        defer { editor.close() }
        func silent() -> Bool {
            !editor.mediaMissing && editor.mediaReadOnlyNote == nil && editor.statusReadOnly == nil
                && StatusBarContent.make(app: app, editor: editor, now: Date())[.task] == nil
        }
        #expect(!editor.mediaResolved && silent(), "opening: the check has not answered")
        await editor.start()
        // The fixture's video is not on this Mac: the check answers that it is missing.
        #expect(editor.mediaMissing && editor.mediaReadOnlyNote == "Read-only until you locate the video")
        editor.reloadFromDocument(previousProjectID: editor.project.id)
        #expect(!editor.mediaResolved && silent(), "reverting: the check runs again")
        await editor.waitForPendingPreviewForAudit()
        #expect(editor.mediaMissing && editor.mediaReadOnlyNote == "Read-only until you locate the video")
    }
    @Test func aRefusedRelinkKeepsTheBannerAndExplainsWhy() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("different media".utf8).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        await editor.prepareMediaRelink(url: url, probe: MediaProbeResult(durationSeconds: editor.project.media.source.durationSeconds, isPlayable: true))
        editor.isLeaving = true
        await editor.confirmMediaRelink()
        #expect(editor.mediaRelinkCandidate != nil && editor.previewError?.isEmpty == false)
    }
    @Test func choosingThisClipCapturesItsTargetForTheHeaderAndExport() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        editor.presentExport()
        shell.choose(.clip("five-2"))
        editor.exportJob.selectScope(.thisClip, model: editor)
        #expect(editor.exportJob.requestedIDs == ["five-2"])
        #expect(editor.exportJobContext == "Clip 2")
        #expect(editor.exportTargets(editor.exportJob.scope, requestedIDs: editor.exportJob.requestedIDs) == [.clip("five-2")])
    }
    @Test func copyFeedbackResetsAndRestartsItsTimer() throws {
        let job = ExportJobState()
        job.captionCopied(); #expect(job.copied)
        let timer = try #require(job.captionCopyTimer)
        job.captionCopied(); #expect(!timer.isValid)
        let next = try #require(job.captionCopyTimer)
        next.fire(); #expect(!job.copied && job.captionCopyTimer == nil)
    }
    @Test func shareOpeningRequiresHTTPS() throws {
        for host in ["x.com", "www.linkedin.com"] {
            #expect(ShareText.allowsOpening(try #require(URL(string: "https://\(host)/"))))
            #expect(!ShareText.allowsOpening(try #require(URL(string: "http://\(host)/"))))
        }
        #expect(!ShareText.allowsOpening(try #require(URL(string: "https://example.com/"))))
    }

    @Test func exportEntryShowsTheRightPanelForItsRequestedClip() async throws {
        _ = NSApplication.shared
        let shell = WorkspaceShell(app: AppModel(settingsStore: RegressionSettingsStore()))
        await shell.attachForTesting(VoxClipDocument(project: try project()), selection: .fullTake, preview: DemoPreviewEngine())
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.mediaResolved = true; editor.mediaUnreadable = false; editor.refresh()
        shell.choose(.clip("five-1"))
        editor.presentExport()
        #expect(shell.panelJob(for: editor).rawValue == "export")
        #expect(editor.exportClipIDs == ["five-1"] && shell.viewerShown)
    }
    @Test func exportAndDifferentMediaConfirmationHaveNoModalPath() throws {
        let model = try source("EditorModel.swift")
        let view = try source("EditorView.swift")
        #expect(!model.contains("var showExport"))
        #expect(!view.contains("editorFlag(\\.showExport)"))
        let relink = try #require(model.range(of: "func locateMedia()"))
        let end = try #require(model.range(of: "func apply(", range: relink.upperBound..<model.endIndex))
        #expect(!model[relink.lowerBound..<end.lowerBound].contains("NSAlert"))
    }
    /// A connector whose one chat request runs until the test finishes it.
    private func heldTurn() -> (ScriptedConnector, AsyncStream<Void>, AsyncStream<Void>.Continuation) {
        let (running, runStarted) = AsyncStream<Void>.makeStream()
        let (ran, finishRun) = AsyncStream<Void>.makeStream()
        let done: JSONValue = .object(["say": .string("Read it."), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(script: [{ _, model in
            runStarted.yield(())
            for await _ in ran { break }
            return RawCompletion(object: done, model: model, stop: .complete)
        }])
        return (connector, running, finishRun)
    }
    private func shell(exporter: RegressionExporter, pending: Int = 0, connector: ScriptedConnector? = nil) async throws -> WorkspaceShell {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        if let connector {
            app.providerKeyStoreOverride = ChatTestKeys()
            app.connectorOverride = { _ in connector }
            app.set("llm.connector", .string(connector.id.rawValue))
        }
        let shell = WorkspaceShell(app: app)
        var fixture = try project()
        if pending > 0 {
            fixture.export.aspect = .landscape
            for number in 1...pending {
                fixture = try AgentTurns.record(.init(id: "turn-\(number)", createdAt: Date(), request: .init(text: "Edit"),
                                                      connector: "fixture", model: "fixture", state: .pending), in: fixture, threadId: "thread")
            }
        }
        await shell.attachForTesting(VoxClipDocument(project: fixture), selection: .fullTake, preview: DemoPreviewEngine(), exporter: exporter)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true; editor.mediaUnreadable = false; editor.refresh()
        return shell
    }
    @Test func releasingAPausedExportBeforeItStartsDoesNotLoseTheRelease() async throws {
        let exporter = RegressionExporter()
        await exporter.pauseFirstTarget()
        await exporter.releaseFirstTarget()
        let shell = try await shell(exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        editor.beginExport(targets: [.clip("five-1")], folder: directory)
        _ = try await TestDeadline.value(editor.exportTask, "previously released export")
        #expect(await exporter.jobs.count == 1)
        #expect(editor.exports.count == 1 && editor.exportError == nil && !editor.exporting)
    }
    @Test func exportPrimaryUsesTheSamePostingApprovalForItsLabelAndAction() throws {
        let exportSource = try source("ExportJob.swift")
        let titleUsesApproval = exportSource.contains("model.exportPrimaryTitle(targets, aspects: aspects, publish: approval)")
        let actionUsesApproval = exportSource.contains("folder: folder, aspects: aspects, publish: approval)")
        #expect(titleUsesApproval && actionUsesApproval)
    }

    @Test func disabledVoxConvoCannotPostAndKeepsTheFinishedVideo() async throws {
        let shell = try await shell(exporter: RegressionExporter(writesFiles: true)), editor = try #require(shell.editor)
        defer { editor.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let approval = VoxConvoExportState.Approval(handle: "creator", text: "My draft", addDisclosure: false)
        editor.beginExport(targets: [.clip("five-1")], folder: directory, publish: approval)
        _ = try await TestDeadline.value(editor.exportTask, "local export with unavailable publish")
        let state = editor.exportJob.voxConvo
        let finished = try #require(state.finished)
        #expect(editor.exportError == nil && editor.exports.count == 1)
        #expect(state.uploaded == nil && state.postedURL == nil)
        #expect(state.error?.contains(VoxConvoConnection.unavailableReason) == true)
        #expect(finished.fileUnchanged && !finished.draft.words.isEmpty)
        let data = try Data(contentsOf: finished.draft.file)
        let attributes = try FileManager.default.attributesOfItem(atPath: finished.draft.file.path)
        let date = try #require(attributes[.modificationDate] as? Date)
        try data.write(to: finished.draft.file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: finished.draft.file.path)
        #expect(!finished.fileUnchanged)
    }
    @Test func cancellingAPausedExportReleasesItsContinuation() async throws {
        let exporter = RegressionExporter()
        await exporter.pauseFirstTarget()
        let shell = try await shell(exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        editor.beginExport(targets: [.clip("five-1")], folder: directory)
        try #require(await TestDeadline.until { await !exporter.jobs.isEmpty })
        let task = try #require(editor.exportTask)
        task.cancel()
        _ = try await TestDeadline.value(task, "cancel paused export")
        #expect(editor.exports.isEmpty && editor.exportError == nil && !editor.exporting)
    }
    @Test func jobRunsAcrossPanelAndTabSwitchesThenDoneReturnsToPreviousJob() async throws {
        let exporter = RegressionExporter(); await exporter.pauseFirstTarget()
        let shell = try await shell(exporter: exporter), editor = try #require(shell.editor)
        defer { editor.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        shell.choose(.clip("five-1")); editor.presentExport()
        #expect(editor.exportJob.scope == .thisClip && editor.exportPrimaryTitle([.clip("five-1")]) == "Export Clip 1")
        editor.exportJob.fileNamePattern = "custom-{clip}"
        editor.beginExport(targets: [.clip("five-1")], folder: directory)
        try #require(await TestDeadline.until { await !exporter.jobs.isEmpty })
        #expect(editor.exporting)
        shell.choosePanelJob(.captions, for: editor); shell.choose(.clip("five-2"))
        editor.presentExport()
        #expect(editor.exporting && editor.exportJob.requestedIDs == ["five-1"])
        shell.choosePanelJob(.export, for: editor)
        #expect(editor.exportJobContext == "Clip 1" && editor.exportJob.fileNamePattern == "custom-{clip}")
        await exporter.releaseFirstTarget(); await editor.exportTask?.value
        #expect(!editor.exporting && editor.exports.count == 1 && editor.exportError == nil)
        #expect(editor.exports.first?.outputURL.lastPathComponent.hasPrefix("custom-") == true)
        editor.exportJob.selectShareTarget("five-1", model: editor)
        editor.exportJob.draft.edit("Keep this caption across a new render")
        editor.exportJob.draft.setDisclosure(true)
        editor.beginExport(targets: [.clip("five-1")], folder: directory); await editor.exportTask?.value
        #expect(editor.project.share.captions["five-1"] == "Keep this caption across a new render")
        #expect(editor.exportJob.draft.draftTarget == nil && !editor.exportJob.draft.addDisclosure)
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .captions && !editor.exportJob.isOpen)
    }
    /// The right panel's one job model (MVP integration): an export renders on while the panel shows another job. A new
    /// Rewrite brings its job forward and its discard question takes the panel while it waits, without touching the
    /// render; answered, Export shows again, and a Rewrite closed under Export leaves Export showing. The status bar's
    /// export item and the percent follow the render throughout, and Done goes back to Captions once Rewrite is gone.
    @Test func anExportRendersOnBehindTheRewriteJobAndItsQuestion() async throws {
        let exporter = RegressionExporter(); await exporter.pauseFirstTarget()
        let shell = try await shell(exporter: exporter), editor = try #require(shell.editor)
        defer { editor.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        shell.choose(.clip("five-1")); editor.presentExport()
        editor.beginExport(targets: [.clip("five-1")], folder: directory)
        await TestDeadline.until { await !exporter.jobs.isEmpty }
        for _ in 0..<2_000 where editor.exportPercent != 25 { await Task.yield() }
        func rendering() -> Bool {
            editor.exporting && editor.exportTask != nil && editor.exportPercent == 25 && editor.statusExport.text == "Exporting 25%"
                && editor.exportJob.isOpen && editor.exportJob.requestedIDs == ["five-1"] && PanelJob.available(in: editor).contains(.export)
        }
        #expect(rendering() && shell.panelJob(for: editor) == .export)
        let session = RewriteSession(editor: editor, scope: .selection(0...2), envelope: nil, connector: nil)
        editor.rewrite = session
        #expect(shell.panelJob(for: editor) == .rewrite && rendering())
        shell.choosePanelJob(.export, for: editor)
        #expect(shell.panelJob(for: editor) == .export && shell.exportReturnJob == .rewrite)
        var answered: [String] = []
        session.task.ask(PanelConfirm(question: "Discard this change?",
                                      cancel: PanelAction(id: "keepWorking", title: "Keep Working") { answered.append("keep"); session.task.dismissConfirm() },
                                      confirm: PanelAction(id: "discardChanges", title: "Discard Changes") { answered.append("discard") }))
        #expect(shell.panelJob(for: editor) == .rewrite && rendering())
        // Done can't end a render, and the question keeps the panel.
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .rewrite && rendering())
        session.task.confirm?.cancel.perform()
        #expect(answered == ["keep"] && shell.panelJob(for: editor) == .export && rendering())
        editor.closeRewrite(returnFocus: false)
        #expect(editor.rewrite == nil && shell.panelJob(for: editor) == .export && rendering())
        await exporter.releaseFirstTarget(); await editor.exportTask?.value
        #expect(!editor.exporting && editor.exports.count == 1 && editor.statusExport.text == "Exported")
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .transcript && !PanelJob.available(in: editor).contains(.export))
    }
    /// Every Export entry opens the right panel's Export job on its own target, over an open Rewrite, which stays in
    /// the switcher: the title row's Export (File › Export… calls the same `presentExport`) on the active tab, and an
    /// Explorer EXPORTS row's Export again and Retry on the row's clip, from another tab. Done goes back to Rewrite.
    @Test func everyExportEntryOpensTheJobOnItsTargetOverAnOpenRewrite() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        shell.choose(.clip("five-1"))
        let session = RewriteSession(editor: editor, scope: .selection(0...2), envelope: nil, connector: nil)
        editor.rewrite = session
        #expect(shell.panelJob(for: editor) == .rewrite)
        let controller = EditorWorkController(model: editor, shell: shell)
        defer { controller.tearDown() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = controller.view
        defer { window.contentView = nil; window.close() }
        controller.export.performClick(nil)
        #expect(shell.panelJob(for: editor) == .export && editor.exportJob.requestedIDs == ["five-1"] && shell.viewerShown)
        #expect(PanelJob.available(in: editor) == [.transcript, .captions, .music, .picture, .rewrite, .export, .demo] && window.attachedSheet == nil)
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .rewrite && !editor.exportJob.isOpen)
        let failed = ExportRecord(projectID: editor.project.id, targetID: "five-2", exportedAt: Date(timeIntervalSince1970: 1),
            planFingerprint: "", styleId: editor.project.captions.styleId, aspect: editor.project.export.aspect, outputPath: "",
            failed: true, retryFolder: "/fixture")
        let row = try #require(ExportsListModel(project: editor.project, records: [failed]).rows.first)
        editor.presentExport(row)
        #expect(shell.panelJob(for: editor) == .export && editor.exportJob.requestedIDs == ["five-2"] && editor.exportJobContext == "Clip 2")
        editor.presentExport(row, retry: true)
        #expect(shell.panelJob(for: editor) == .export && editor.exportJob.requestedIDs == ["five-2"] && editor.exportJob.folderOverride?.path == "/fixture")
        #expect(!editor.exporting && editor.activeClip?.id == "five-1" && editor.rewrite === session)
        editor.finishExportJob()
        #expect(shell.panelJob(for: editor) == .rewrite)
    }
    @Test func failedExportOffersTryAgainAndExplorerRetryOpensSetupWithTargetAndFolder() async throws {
        let exporter = RegressionExporter(failure: .exportFailed("Fixture failure"))
        let shell = try await shell(exporter: exporter), editor = try #require(shell.editor)
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.presentExport(clipIDs: ["five-1"])
        editor.beginExport(targets: [.clip("five-1")], folder: folder); await editor.exportTask?.value
        #expect(editor.exportError != nil && editor.exportPrimaryTitle([.clip("five-1")]) == "Try again")
        shell.choose(.clip("five-2")); editor.retryExport("five-1")
        #expect(!editor.exporting && editor.exportJob.requestedIDs == ["five-1"] && editor.exportJob.folderOverride == folder)
        #expect(shell.panelJob(for: editor) == .export)
        #expect(await exporter.jobs.count == 1)
    }
    @Test func relinkWaitsForExplicitUseAndCancelLeavesTheProjectUnchanged() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        let base = editor.project
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("different media".utf8).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let probe = MediaProbeResult(durationSeconds: base.media.source.durationSeconds, isPlayable: true)
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        await editor.prepareMediaRelink(url: url, probe: probe)
        #expect(editor.mediaRelinkCandidate != nil && editor.project == base && !undo.canUndo)
        editor.cancelMediaRelink(); await editor.confirmMediaRelink()
        #expect(editor.project == base && editor.mediaRelinkCandidate == nil && !undo.canUndo)
        // Choosing Another clears the candidate before its system picker; cancellation is the same no-op.
        await editor.prepareMediaRelink(url: url, probe: probe); editor.cancelMediaRelink()
        #expect(editor.project == base)
        await editor.prepareMediaRelink(url: url, probe: probe)
        undo.beginUndoGrouping(); await editor.confirmMediaRelink(); undo.endUndoGrouping()
        #expect(editor.project.media.source.absolutePath == url.path && undo.canUndo)
        undo.undo(); #expect(editor.project == base && !undo.canUndo)
    }
    @Test func relinkRejectsDurationMismatchAndStaleBanner() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        let base = editor.project
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("different media".utf8).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        await editor.prepareMediaRelink(url: url, probe: MediaProbeResult(durationSeconds: base.media.source.durationSeconds + 1, isPlayable: true))
        #expect(editor.mediaRelinkCandidate == nil && editor.project == base && editor.previewError?.contains("0.05") == true)
        await editor.prepareMediaRelink(url: url, probe: MediaProbeResult(durationSeconds: base.media.source.durationSeconds, isPlayable: true))
        #expect(editor.mediaRelinkCandidate != nil && editor.previewError == nil)
        editor.isLeaving = true; await editor.confirmMediaRelink()
        #expect(editor.project == base)
    }

    @Test func titleRowAndMenuShareThePanelEntryAndNeverAttachASheet() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        shell.choose(.clip("five-2"))
        shell.toggleViewer()
        let controller = EditorWorkController(model: editor, shell: shell)
        defer { controller.tearDown() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = controller.view
        controller.export.performClick(nil)
        #expect(shell.panelJob(for: editor) == .export && editor.exportClipIDs == ["five-2"] && shell.viewerShown)
        #expect(window.attachedSheet == nil)
        // The existing File > Export… selector calls this same entry with the same captured active scope.
        let menu = try source("VoxClipApp.swift")
        #expect(menu.contains("@objc private func exportProject(_ sender: Any?) { editor?.activateExportEntry() }"))
        #expect(menu.contains("add(file, \"Export…\", #selector(exportProject(_:)), \"e\", target: self)"))
        editor.finishExportJob(); editor.presentExport()
        #expect(editor.exportClipIDs == ["five-2"] && shell.panelJob(for: editor) == .export)
        window.contentView = nil; window.close()
    }
    @Test func exportControlsKeepAUsableScrollAndFooterAtTheMinimumColumn() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }; editor.presentExport(clipIDs: ["five-1"])
        let size = CGSize(width: 324, height: 322)
        let host = NSHostingView(rootView: PanelHost(model: editor, shell: shell, width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<100 { host.layoutSubtreeIfNeeded(); if !DebugRightColumn.scrollViews(in: host).isEmpty { break }; await Task.yield() }
        let scroll = try #require(DebugRightColumn.scrollViews(in: host).first)
        #expect(scroll.contentView.bounds.height >= 24)
        #expect(host.fittingSize.width <= size.width + 1)
    }

    @Test func existingExportEngineAndLedgerChecksStillPassInTheJob() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let results = try await DebugExport.run(app: AppModel(settingsStore: RegressionSettingsStore()), fixture: project(), directory: directory, captures: false)
        for result in results { #expect(result.passed, Comment(rawValue: result.name)) }
    }


    @Test func optionalShareSectionIsRememberedAcrossJobsAndDoneNeverRequiresSharing() async throws {
        let shell = try await shell(exporter: RegressionExporter()), editor = try #require(shell.editor)
        defer { editor.close() }
        #expect(!shell.app.bool("ui.export.shareExpanded"))
        editor.presentExport(); editor.finishExportJob()
        #expect(!editor.exportJob.isOpen && shell.panelJob(for: editor) == .transcript)
        #expect(shell.app.boolBinding("ui.export.shareExpanded").wrappedValue == false)
        shell.app.boolBinding("ui.export.shareExpanded").wrappedValue = true
        editor.presentExport(); editor.finishExportJob(); editor.presentExport()
        #expect(shell.app.bool("ui.export.shareExpanded"))
        #expect(!editor.exportJob.draft.addDisclosure)
    }

}
#endif
