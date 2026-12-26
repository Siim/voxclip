import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
import VoxClipSceneClient

/// Scene plan package 5, step 2: the one place a page is made, with the real helper and checker. A page with two mistakes
/// is refused with its first fix and nothing is stored; a page that tries to get out is refused; a correct page is stored,
/// allowed on this Mac, and its pictures recorded beside it; an edit of data only checks the frames of the beats it changed.
@Suite(.serialized, .enabled(if: ScenesHost.canDrawPages, ScenesHost.noWindowServer), .timeLimit(.minutes(20)))
struct SceneToolHostTests {
    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><style>
    html, body { margin: 0; background: transparent; overflow: hidden; width: 1080px; height: 1920px }
    [data-layer] { position: absolute; inset: 0; isolation: isolate }
    .word { position: absolute; display: flex; align-items: center; justify-content: center; font: 800 140px -apple-system, sans-serif }
    </style></head><body><div data-layer="front" id="front"></div>
    <script>
    let beats = [], fps = 30;
    window.scene = {
      ready: Promise.resolve(),
      init(data, info) {
        fps = info.fps;
        beats = data.beats.map(b => {
          const e = document.createElement('div'); e.className = 'word'; e.textContent = b.text; e.style.color = data.colors.text;
          const [x, y, w, h] = b.rect; e.style.cssText += `;left:${x}px;top:${y}px;width:${w}px;height:${h}px`;
          document.getElementById('front').appendChild(e); return { b, e };
        });
      },
      async seek(frame) { const t = frame / fps; for (const { b, e } of beats) e.style.opacity = t >= b.start && t < b.end ? 1 : 0; },
    };
    </script></body></html>
    """

    static func project() throws -> Project {
        try ProjectJSON.decode(Data(contentsOf: ScenesFixture.shared.appendingPathComponent("fixtures/scenes/v11-project.voxclip")))
    }

    static func draft(_ files: [String: String], base: String? = nil, check: SceneDraft.Check = .everything,
                      text: String = "HOURS") -> SceneDraft {
        let data: JSONValue = .object(["colors": .object(["text": .string("#ffffff")]),
                                       "beats": .array([.object(["id": .string("hours"), "text": .string(text),
                                                                 "rect": .array([60, 700, 960, 300].map { .number($0) })])])])
        let scene = ProjectScene(id: "scene-2", clipId: "clip-two", title: "Hours", asset: base ?? "", layers: [.front], captions: .shown,
                                 beats: [.init(id: "hours", name: "Hours", firstWordId: "w7", lastWordId: "w8")], variants: ["9:16": data])
        return SceneDraft(base: base, files: files, pictures: [], fonts: [], scene: scene, check: check)
    }

    static func host(_ root: URL) -> HarnessSceneHost {
        SceneToolHost.make(locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]), shared: SharedResources(root: ScenesFixture.shared),
                           helper: { try ScenesFixture.helper() })
    }

    static func stored(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Scenes").path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    @Test func aPageWithTwoMistakesGetsItsFirstFixAndNothingIsStored() async throws {
        let root = ScenesFixture.temporary("data")
        // Two mistakes: a picture the folder doesn't have, and paint outside every layer.
        let broken = Self.page.replacingOccurrences(of: "<div data-layer=\"front\" id=\"front\"></div>",
                                                    with: "<div data-layer=\"front\" id=\"front\"></div><img src=\"logo.png\"><div style=\"position:absolute;left:0;top:0;width:200px;height:200px;background:#f00\"></div>")
        let made = try await Self.host(root).make(Self.draft(["index.html": broken]), try Self.project())
        guard case .refused(let report) = made else { Issue.record("expected a refusal, got \(made)"); return }
        #expect(report.hasPrefix(PageText.notice))
        #expect(report.contains("Nothing was proposed: the page has problems at 9:16."))
        #expect(report.contains("Fix this first: ") && report.contains("Also: "))
        #expect(report.contains("logo.png") && report.contains("outside every data-layer"))
        #expect(Self.stored(root).isEmpty)
    }

    /// The hostile page tries every way out (shared/fixtures/scenes/pages/seal): written through the tools it is refused.
    @Test func aPageThatTriesToGetOutIsRefused() async throws {
        let root = ScenesFixture.temporary("data")
        let seal = ScenesFixture.shared.appendingPathComponent("fixtures/scenes/pages/seal")
        let files = ["index.html": try String(contentsOf: seal.appendingPathComponent("index.html"), encoding: .utf8),
                     "asset.txt": try String(contentsOf: seal.appendingPathComponent("asset.txt"), encoding: .utf8)]
        let made = try await Self.host(root).make(Self.draft(files), try Self.project())
        guard case .refused(let report) = made else { Issue.record("expected a refusal, got \(made)"); return }
        #expect(report.contains("Fix this first: "))
        #expect(Self.stored(root).isEmpty)
    }

    @Test func aCorrectPageIsStoredAndAllowedAndAnEditOfDataChecksOnlyItsBeats() async throws {
        let root = ScenesFixture.temporary("data")
        let host = Self.host(root)
        let made = try await host.make(Self.draft(["index.html": Self.page]), try Self.project())
        guard case .made(let digest, let report) = made else { Issue.record("expected a page, got \(made)"); return }
        let assets = SceneAssets(root: root.appendingPathComponent("Scenes"))
        #expect(assets.isAllowed(digest))
        #expect(try assets.check(digest).lastPathComponent == digest)
        #expect(report.hasPrefix("9:16: Passes.") && !report.contains("Values not checked again"))
        #expect(try host.files(digest) == ["index.html": Data(Self.page.utf8)])
        let edited = try await host.make(Self.draft([:], base: digest, check: .beats(["hours"]), text: "HOURS SAVED"), try Self.project())
        guard case .made(let same, let second) = edited else { Issue.record("expected a page, got \(edited)"); return }
        #expect(same == digest, "data lives in the project: the folder stays")
        #expect(second.contains("Values not checked again"))
        #expect(second.contains("0 of"))
    }
}
