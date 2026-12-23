import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipTestSupport
@testable import VoxClip

@Suite(.paidVersionsOn) @MainActor final class PaidVersionServiceTests {
    static func replay() throws -> JSONValue {
        let file = try SharedResources.locate().root.appendingPathComponent("fixtures/agent-chat/replays/alternates.json")
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    }

    static func wav(in root: URL) throws -> Data {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("sample.wav")
        let file = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
        try file.append(Data(repeating: 1, count: 384_000))
        try file.finish()
        return try Data(contentsOf: url)
    }

    static func editorForReplay(music: Bool) async throws -> EditorModel {
        let fixture = try replay()
        let project = try ProjectJSON.decode(JSONEncoder().encode(fixture[ai: "project"]))
        let script = fixture[ai: music ? "paidMusicABSameSlot" : "paidVoiceABSameSlot"]
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
                                           connector: ScriptedConnector(replies: script[ai: "replies"].aiArray), model: "fixture")
        await session.send(.init(text: try #require(script[ai: "request"].aiString)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        let editor = EditorModel(document: VoxClipDocument(project: session.project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        return editor
    }

    static func take(_ letter: String, on basis: Project) throws -> VoiceTakeInlineResult {
        let node = try replay()[ai: "paidVoiceABSameSlot"][ai: "placedTake" + letter]
        let asset = try ProjectJSON.decoder().decode(VoiceLabAsset.self, from: JSONEncoder().encode(node[ai: "asset"]))
        let segment = try ProjectJSON.decoder().decode(VoiceLabSegment.self, from: JSONEncoder().encode(node[ai: "segment"]))
        var placed = basis
        placed.voiceLab.assets = (basis.voiceLab.assets ?? []) + [asset]
        placed.voiceLab.segments.append(segment)
        return .init(placed: placed, assetID: asset.id, spentUSD: 0.05, segments: [segment], assets: [asset], voice: nil, videoAssets: [])
    }

    /// The turn's purchases as the chat shows them: each one's whole amount.
    private static func purchases(_ turn: AgentTurn) -> [Decimal?] {
        turn.events.indices.filter { turn.purchaseReceipts(at: $0).first == $0 }
            .map { turn.purchaseReceipts(at: $0).compactMap { AgentTurns.receiptAmount(turn.events[$0]) }.reduce(0, +) }
    }

    @Test(arguments: [false, true]) func checkoutCompareKeepUndo(music: Bool) async throws {
        let editor = try await Self.editorForReplay(music: music)
        let root = editor.app.locations.root
        let originalMusic = editor.project.music
        defer { editor.close(); try? FileManager.default.removeItem(at: root) }
        let chat = editor.agentChat
        let service = chat.paidVersions
        service.prerequisites = { _ in nil }
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)
        var calls = 0
        service.voice = VoiceTakeService(generate: { basis, _, _, _, _, _, charge, persist in
            #expect(basis.voiceLab.segments.isEmpty)
            let result = try Self.take(calls == 0 ? "A" : "B", on: basis)
            calls += 1
            charge(0.03)
            #expect(chat.turns.first?.offers.filter { $0.state == .bought }.count == calls)
            charge(0.02)
            // Each accepted charge is a receipt of its own; the chat shows them as one purchase (0.1.0 review A4).
            #expect(chat.turns.first.map(Self.purchases) == Array(repeating: Decimal(string: "0.05"), count: calls))
            #expect(chat.turns.first?.events.suffix(2).map(\.undoName) == ["$0.03", "$0.02"])
            persist(result.assetID)
            #expect(chat.turns.first?.offers.contains { $0.assetId == result.assetID } == true)
            return result
        })
        if music {
            let url = root.appendingPathComponent("sample.wav")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
            try file.append(Data(repeating: 1, count: 384_000))
            try file.finish()
            let bytes = try Data(contentsOf: url)
            service.music?.compose = { quote, accepted in
                await accepted()
                await accepted()
                var audio = bytes
                if quote.prompt.contains("string") { audio[audio.count - 1] = 2 }
                return (audio, "wav")
            }
            try #require(service.music != nil)
        }
        for letter in ["A", "B"] {
            let current = try #require(chat.openChange)
            chat.selectChangeAlternate(current, id: letter)
            let id = try #require(chat.activeAlternate(for: current)?.offerId)
            #expect(service.action(for: id)?.title.hasPrefix("Generate to hear · ") == true)
            await service.generateVersion(offerID: id)
            let ready = try #require(chat.openChange)
            try #require(chat.activeAlternate(for: ready)?.hasBoundPatch == true)
            #expect(service.action(for: id) == nil)
            #expect(editor.openRewrite == nil && editor.musicPanel.phase == .idle)
            #expect(editor.changePreviewCursor == row.cursor)
            let preview = try AgentTurns.previewAlternate(editor.project, turnId: row.turnID, changeId: row.change.id, alternateId: letter)
            let offer = try #require(chat.turns.first?.offers.first { $0.id == id })
            if music {
                let tracks = preview.music.filter { $0.clipId == offer.target }
                #expect(tracks.count == 1)
                #expect(tracks.first?.duckDb == offer.musicShape?.duckDb)
                #expect(tracks.first?.id == offer.assetId)
                #expect(preview.music.filter { $0.clipId != offer.target } == originalMusic)
            } else { #expect(preview.voiceLab.segments.map(\.id) == ["vl-alt-" + letter.lowercased()]) }
        }
        #expect(chat.turns.first?.offers.compactMap(\.assetId).count == 2)
        #expect(chat.turns.first.map(Self.purchases)?.count == 2)
        #expect(Set(chat.turns.first?.offers.compactMap(\.assetId) ?? []).count == 2)
        let ready = try #require(chat.openChange)
        chat.selectChangeAlternate(ready, id: "A")
        chat.selectChangeAlternate(ready, id: "B")
        #expect(!undo.canUndo)
        undo.beginUndoGrouping()
        chat.keepChangeCard(ready)
        undo.endUndoGrouping()
        #expect(undo.canUndo)
        #expect(chat.reviewRows.first?.state == .kept)
        if music {
            let kept = try #require(chat.turns.first?.offers.last)
            let tracks = editor.project.music.filter { $0.clipId == kept.target }
            #expect(tracks.count == 1 && tracks.first?.id == kept.assetId)
        }
        else { #expect(editor.project.voiceLab.segments.map(\.id) == ["vl-alt-b"]) }
        undo.beginUndoGrouping()
        chat.undo(row.turnID, change: row.change.id)
        undo.endUndoGrouping()
        #expect(editor.project.voiceLab.segments.isEmpty && editor.project.music == originalMusic)
        #expect(chat.turns.first?.offers.compactMap(\.assetId).count == 2)
    }

    /// Paid versions are off in 0.1.0: a saved project that holds unbought ones opens, saves and keeps every field, and the
    /// card says why they can't be generated.
    @Test(arguments: [false, true]) func withPaidVersionsOffAnUnboughtVersionStaysButIsNotGenerated(music: Bool) async throws {
        let editor = try await Self.editorForReplay(music: music)
        defer { editor.close(); try? FileManager.default.removeItem(at: editor.app.locations.root) }
        let saved = try ProjectJSON.encode(editor.project)
        try await AgentPaidVersions.$override.withValue(false) {
            #expect(try ProjectJSON.encode(ProjectJSON.decode(saved)) == saved)
            let chat = editor.agentChat, service = chat.paidVersions
            service.prerequisites = { _ in nil }
            var attempts = 0
            service.voice = VoiceTakeService(generate: { _, _, _, _, _, _, _, _ in attempts += 1; throw CancellationError() })
            service.music?.compose = { _, _ in await MainActor.run { attempts += 1 }; throw CancellationError() }
            let row = try #require(chat.waitingReviewRows.first)
            chat.openReviewRow(row)
            for letter in ["A", "B"] {
                chat.selectChangeAlternate(try #require(chat.openChange), id: letter)
                let current = try #require(chat.openChange)
                let id = try #require(chat.activeAlternate(for: current)?.offerId)
                let action = try #require(service.action(for: id))
                #expect(action.title.hasPrefix("Generate to hear · "))
                #expect(action.reason == "Paid versions come later. Use Rewrite or Music for now.")
                #expect(action.topUp == nil)
                #expect(chat.keepCardReason(current) == action.reason)
                #expect(editor.changePreviewReason(for: row.cursor) == action.reason)
                await service.generateVersion(offerID: id)
                await service.generateVersion(offerID: id, topUp: 1)
            }
            #expect(attempts == 0)
            #expect(try ProjectJSON.encode(editor.project) == saved)
        }
    }

    /// One bought while they were on is still placed for free, and nothing about it is hidden.
    @Test(arguments: [false, true]) func withPaidVersionsOffABoughtVersionIsStillPlacedForFree(music: Bool) async throws {
        let editor = try await Self.editorForReplay(music: music)
        defer { editor.close(); try? FileManager.default.removeItem(at: editor.app.locations.root) }
        let chat = editor.agentChat, service = chat.paidVersions
        service.prerequisites = { _ in nil }
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)
        let id = try #require(chat.activeAlternate(for: row)?.offerId)
        service.voice = VoiceTakeService(generate: { basis, _, _, _, _, _, charge, persist in
            let result = try Self.take("A", on: basis)
            charge(result.spentUSD)
            persist(result.assetID)
            throw CancellationError()
        }, hasRecoverableAsset: { _, _ in true }, recover: { _, basis in try Self.take("A", on: basis) })
        if music {
            let wave = try Self.wav(in: editor.app.locations.root)
            // Stopped after the charge: the track is stored and paid for, and not placed yet.
            service.music?.compose = { _, accepted in
                await accepted()
                await MainActor.run { service.stop() }
                return (wave, "wav")
            }
        }
        await service.generateVersion(offerID: id)
        try #require(chat.turns.first?.offers.first { $0.id == id }?.assetId != nil)
        let events = chat.turns.first?.events
        try await AgentPaidVersions.$override.withValue(false) {
            let current = try #require(chat.openChange)
            let version = try #require(chat.activeAlternate(for: current))
            #expect(!version.hasBoundPatch)
            #expect(service.suffix(for: version) == "Paid")
            let action = try #require(service.action(for: id))
            #expect(action.title == (music ? "Place paid track" : "Place paid take"))
            #expect(action.reason == nil && action.topUp == nil)
            await service.generateVersion(offerID: id)
            let placed = try #require(chat.openChange)
            #expect(chat.activeAlternate(for: placed)?.hasBoundPatch == true)
            #expect(chat.keepCardReason(placed) == nil)
            #expect(chat.turns.first?.events == events)
        }
    }

    @Test func repricingRequiresAnotherClickAndExplicitTopUp() async throws {
        let editor = try await Self.editorForReplay(music: false)
        defer { editor.close(); try? FileManager.default.removeItem(at: editor.app.locations.root) }
        let chat = editor.agentChat
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)
        let id = try #require(chat.activeAlternate(for: row)?.offerId)
        let service = chat.paidVersions
        #expect(service.action(for: id)?.reason != nil)
        service.prerequisites = { _ in nil }
        let left = try #require(chat.capLeft)
        var attempts = 0
        service.voice = VoiceTakeService(generate: { _, _, _, _, _, _, _, _ in
            attempts += 1
            throw VoiceTakeServiceError.priceChanged(updatedUSD: left + 1)
        })
        await service.generateVersion(offerID: id)
        #expect(chat.capLeft == left)
        #expect(chat.turns.first?.offers.first?.state == .offered)
        #expect(chat.notice?.contains("Click Generate to hear again.") == true)
        let extra = try #require(service.action(for: id)?.topUp)
        await service.generateVersion(offerID: id)
        #expect(attempts == 1)
        await service.generateVersion(offerID: id, topUp: extra)
        #expect(attempts == 2)
    }

    @Test(arguments: [false, true]) func interruptedOrRevised(withdrawn: Bool) async throws {
        let editor = try await Self.editorForReplay(music: false)
        defer { editor.close(); try? FileManager.default.removeItem(at: editor.app.locations.root) }
        let chat = editor.agentChat
        let service = chat.paidVersions
        service.prerequisites = { _ in nil }
        let row = try #require(chat.waitingReviewRows.first)
        chat.openReviewRow(row)
        chat.selectChangeAlternate(row, id: "B")
        let id = try #require(chat.activeAlternate(for: row)?.offerId)
        var charges = 0
        service.voice = VoiceTakeService(generate: { basis, _, _, _, _, _, charge, persist in
            let result = try Self.take("B", on: basis)
            #expect(service.generatingOfferID == id)
            await service.generateVersion(offerID: id)
            if withdrawn {
                var revised = editor.project
                var thread = try #require(revised.agentThread)
                var turn = thread.turns[0]
                for index in 0..<2 {
                    var fresh = turn.offers[index]
                    turn.offers[index].state = .declined
                    fresh.id += "-new"
                    turn.offers.append(fresh)
                    turn.changes[0].alternates?[index].offerId = fresh.id
                }
                thread.turns[0] = turn
                revised.agentThread = thread
                editor.replace(revised, name: "Revise", fromAgentChat: true)
            }
            charges += 1
            charge(result.spentUSD)
            persist(result.assetID)
            if !withdrawn { throw CancellationError() }
            return result
        }, hasRecoverableAsset: { _, _ in true }, recover: { _, basis in try Self.take("B", on: basis) })
        await service.generateVersion(offerID: id)
        let current = try #require(chat.openChange)
        #expect(chat.keepCardReason(current) != nil)
        #expect(editor.changePreviewCursor == nil)
        #expect(chat.turns.first?.offers.first { $0.id == id }?.assetId != nil)
        if withdrawn {
            #expect(chat.notice == AgentTurns.withdrawnTake)
            #expect(chat.activeAlternate(for: current)?.offerId == id + "-new")
            #expect(chat.activeAlternate(for: current)?.patch.isEmpty == true)
        } else {
            #expect(service.action(for: id)?.title == "Place paid take")
            await service.generateVersion(offerID: id)
            #expect(chat.openChange.flatMap { chat.activeAlternate(for: $0) }?.hasBoundPatch == true)
        }
        #expect(charges == 1)
    }
}
