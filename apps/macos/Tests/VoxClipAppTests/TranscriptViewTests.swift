import AppKit
import Testing
import VoxClipCore
@testable import VoxClip

@MainActor struct TranscriptViewTests {
    @Test func pendingAgentWordsStayVisibleAndPartHeadsCarryPills() throws {
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures/projects")
        let original = try ContextDemoProject.upgradeToV4(JSONProjectStore.decode(Data(contentsOf: fixtures.appendingPathComponent("clip-from-long-take.voxclip"))))
        let words = try #require(original.transcript?.words)
        let head = words[3].id, cut = words[4].id, corrected = words[5].id, secondHead = words[8].id
        var proposed = original
        proposed.edits.cutWordIds.append(cut)
        proposed.edits.corrections[corrected] = "Quite clear"
        let clip = ClipRange(id: "pending-story", startWordId: head, endWordId: words[10].id,
                             parts: [.init(id: "first", startWordId: head, endWordId: words[6].id),
                                     .init(id: "second", startWordId: secondHead, endWordId: words[10].id)])
        proposed.edits.clips.append(clip)
        proposed.edits.activeClipId = clip.id
        let edit = try AgentTurns.change(from: original, to: proposed, id: "words", label: "Words", undoName: "Words")
        proposed = try AgentTurns.record(.init(id: "turn", createdAt: Date(timeIntervalSince1970: 1_700_000_000), request: .init(text: "Tighten this"),
                                               connector: "Claude", model: "test", state: .pending, changes: [try #require(edit)]),
                                         in: proposed, threadId: "thread")
        let model = EditorModel(document: VoxClipDocument(project: proposed, demo: true),
                                app: AppModel(settingsStore: RegressionSettingsStore()), preview: DemoPreviewEngine())
        defer { model.close() }
        model.mediaResolved = true
        model.refresh()
        model.showsCuts = false
        let coordinator = TranscriptTextView.Coordinator(model: model)
        let scroll = TranscriptTextView.makeScrollView(model: model, coordinator: coordinator)
        let text = try #require(scroll.documentView as? TranscriptNSTextView)
        TranscriptTextView.render(model, coordinator: coordinator)
        let renderer = coordinator.renderer
        let tint = DesignValues.nsColor("ai.tint")
        #expect(renderer.attributes[corrected]?[.vcUnderlineColor] as? NSColor == tint)
        #expect(renderer.attributes[cut]?[.vcStrike] as? Bool == true)
        #expect(renderer.attributes[head]?[.vcUnderlineColor] as? NSColor == tint)
        #expect(text.string.contains("Quite clear"))
        let first = try #require(text.map.span(id: head))
        let second = try #require(text.map.span(id: secondHead))
        #expect(text.spoken(first).contains("part 1"))
        #expect(text.spoken(second).contains("part 2"))
        #expect(text.spoken(second).contains("pending, from Claude"))
        #expect(text.attributedString().attribute(.attachment, at: max(0, first.range.location - 2), effectiveRange: nil) != nil)

        model.agentChat.keepProposal()
        TranscriptTextView.render(model, coordinator: coordinator)
        #expect(renderer.attributes[corrected]?[.vcUnderlineColor] == nil)
        #expect(!text.spoken(try #require(text.map.span(id: secondHead))).contains("part 2"))
    }
}
