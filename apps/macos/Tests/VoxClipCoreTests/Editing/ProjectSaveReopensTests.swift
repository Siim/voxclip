import Foundation
import Testing
@testable import VoxClipCore

/// A save writes only what the app can open again: what `encodeForSave` accepts, `JSONProjectStore.decode` opens, and a
/// project it refuses leaves the good file on disk as it was (review 2b, B2).
@Suite(.offlineFixtures)
struct ProjectSaveReopensTests {
    private static let rect = ClipEffect.Rect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)

    private static func effectsProject() throws -> Project {
        try JSONProjectStore.decode(FixtureLoader.data("fixtures/clip-effects/effects-project.voxclip"))
    }

    /// The review's case: a transcribed project with a changed correction and a blur whose samples were set without a
    /// tracking mode. The encoder writes the missing mode as `none`, which can't carry samples, so the save is refused and
    /// the file saved before stays, still opening.
    @Test func aBlurWithSamplesAndNoTrackingModeIsRefusedAndTheSavedFileStays() async throws {
        var good = try Self.effectsProject()
        let word = try #require(good.transcript?.words.first { $0.kind == .word && good.edits.corrections[$0.id] == nil })
        good.edits.corrections[word.id] = "different"
        var bad = good
        bad.clipEffects.append(ClipEffect(id: "blur1", clipId: nil, kind: .blur, start: 0, end: 1, rect: Self.rect,
                                          track: [.init(t: 0, rect: Self.rect)]))
        #expect(bad.clipEffects.last?.tracking == nil)
        #expect(throws: (any Error).self, "a project that couldn't be opened again is not written") { try JSONProjectStore.encodeForSave(bad) }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-save-reopens-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("project.voxclip")
        let store = JSONProjectStore()
        let saved = try await store.saveSnapshot(good, to: url, overwrite: true)
        await #expect(throws: (any Error).self) { _ = try await store.saveSnapshot(bad, to: url, overwrite: true) }
        let onDisk = try Data(contentsOf: url)
        #expect(onDisk == saved, "the good file on disk is untouched")
        _ = try JSONProjectStore.decode(onDisk)
    }

    /// Every kind of effect with each optional field at nil, and with all of them at nil, in memory: whatever the save
    /// accepts, the store opens.
    @Test func whatASaveAcceptsTheStoreOpens() throws {
        let base = try Self.effectsProject()
        var effects = base.clipEffects
        effects.append(ClipEffect(id: "fx-motion-1", clipId: "clip-main", kind: .motionTemplate, start: 0.3, end: 2.3,
                                  template: .titleCard("A faster edit")))
        var tracked = try #require(effects.first { $0.kind == .blur })
        tracked.id = "fx-blur-tracked"
        tracked.tracking = .face
        tracked.track = [.init(t: 1, rect: Self.rect), .init(t: 1.2, rect: Self.rect)]
        effects.append(tracked)
        #expect(Set(effects.map(\.kind)) == Set(ClipEffect.Kind.allCases), "every kind of effect")
        var whole = base
        whole.clipEffects = effects
        _ = try JSONProjectStore.decode(JSONProjectStore.encodeForSave(whole))

        let clearing: [(String, (inout ClipEffect) -> Void)] = [
            ("clipId", { $0.clipId = nil }), ("wordIds", { $0.wordIds = nil }), ("rect", { $0.rect = nil }),
            ("tracking", { $0.tracking = nil }), ("track", { $0.track = nil }), ("text", { $0.text = nil }),
            ("position", { $0.position = nil }), ("scale", { $0.scale = nil }), ("sound", { $0.sound = nil }),
            ("gainDb", { $0.gainDb = nil }), ("animation", { $0.animation = nil }), ("template", { $0.template = nil }),
            ("look", { $0.look = nil }), ("rate", { $0.rate = nil }), ("imageFile", { $0.imageFile = nil }),
            ("fadeInSeconds", { $0.fadeInSeconds = nil }), ("fadeOutSeconds", { $0.fadeOutSeconds = nil }),
            ("mediaOffsetSeconds", { $0.mediaOffsetSeconds = nil }), ("gainPoints", { $0.gainPoints = nil }),
        ]
        let variants = clearing.map { name, clear in (name, [clear]) } + [("every optional field", clearing.map(\.1))]
        var accepted = 0, refused = 0
        for index in effects.indices {
            for (name, clears) in variants {
                var effect = effects[index]
                for clear in clears { clear(&effect) }
                var project = whole
                project.clipEffects[index] = effect
                guard let data = try? JSONProjectStore.encodeForSave(project) else { refused += 1; continue }
                accepted += 1
                #expect(throws: Never.self, "\(effect.kind) with \(name) at nil was saved: it opens") { _ = try JSONProjectStore.decode(data) }
            }
        }
        #expect(accepted > 0 && refused > 0, "accepted \(accepted), refused \(refused)")
    }
}
