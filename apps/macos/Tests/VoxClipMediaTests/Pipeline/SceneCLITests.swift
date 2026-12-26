import CoreGraphics
import Foundation
import Testing
@testable import VoxClipCore
import VoxClipMedia

/// Scene plan package 5 on the command line: the scene tools answer only with `--scenes`, the one way to turn the switch on
/// outside tests. A page goes through the same checks as in the chat and is saved into the closed project in one write.
@Suite struct SceneCLITests {
    @Test func theGuideNeedsTheSwitch() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try runCLI(["scene-guide"], directory: directory)
        #expect(off.status != 0)
        #expect(off.stderr.contains("--scenes"))
        #expect(off.stdout.isEmpty)
        let on = try runCLI(["scene-guide", "--scenes"], directory: directory)
        try #require(on.status == 0, "\(on.stderr)")
        #expect(try on.json["guide"] as? String == SceneGuide.text(shared: SharedResources.locate()))
    }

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

    static func write(_ page: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "clipId": "clip-two", "title": "Hours saved", "files": [["name": "index.html", "text": page]],
            "layers": ["front"], "captions": "shown",
            "beats": [["id": "hours", "name": "Hours saved", "firstWordId": "w7", "lastWordId": "w8"]],
            "data": ["9:16": ["colors": ["text": "#ffffff"], "beats": [["id": "hours", "text": "HOURS", "rect": [60, 700, 960, 300]]]]],
        ])
    }

    /// Decisions 2 to 4 through the command line: a page is checked, stored, allowed and saved; read gives it back; an
    /// edit of its data keeps the folder and checks only the changed beat; a page with mistakes leaves the project as it was.
    @Test(.enabled(if: CGSessionCopyCurrentDictionary() != nil, "draws pages: needs a login session with a window server"))
    func aPageIsWrittenReadAndEditedThroughTheCommandLine() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("Talk.voxclip")
        try FileManager.default.copyItem(at: try FixtureLoader.sharedRoot(environment: [:]).appendingPathComponent("fixtures/scenes/v11-project.voxclip"), to: project)
        func run(_ arguments: [String], _ input: Data? = nil) throws -> CLIResult {
            try runCLI(arguments + ["--project", project.path, "--scenes"], directory: directory, timeout: 600, input: input)
        }
        let written = try run(["write-scene"], try Self.write(Self.page))
        try #require(written.status == 0, "\(written.stderr) \(String(decoding: written.stdout, as: UTF8.self))")
        #expect(try written.json["label"] as? String == "Graphics: 1 moment")
        let saved = try JSONProjectStore.decode(Data(contentsOf: project))
        let scene = try #require(saved.scenes.first { $0.clipId == "clip-two" })
        let assets = SceneAssets(root: directory.appendingPathComponent("data/Scenes"))
        #expect(assets.isAllowed(scene.asset))
        #expect(try String(contentsOf: assets.check(scene.asset).appendingPathComponent("index.html"), encoding: .utf8) == Self.page)

        let read = try run(["read-scene", "--clip", "clip-two"])
        try #require(read.status == 0, "\(read.stderr)")
        let files = try #require((read.json["scene"] as? [String: Any])?["files"] as? [[String: Any]])
        #expect(files.map { $0["name"] as? String } == ["index.html"] && files.first?["text"] as? String == Self.page)

        let edit = try JSONSerialization.data(withJSONObject: ["clipId": "clip-two", "set": [["shape": "9:16", "pointer": "/beats/0/text", "value": "HOURS SAVED"]]])
        let edited = try run(["edit-scene"], edit)
        try #require(edited.status == 0, "\(edited.stderr) \(String(decoding: edited.stdout, as: UTF8.self))")
        #expect((try edited.json["check"] as? String)?.contains("Values not checked again") == true)
        let after = try #require(try JSONProjectStore.decode(Data(contentsOf: project)).scenes.first { $0.clipId == "clip-two" })
        #expect(after.asset == scene.asset)
        #expect(after.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("HOURS SAVED"))

        let before = try Data(contentsOf: project)
        let broken = Self.page.replacingOccurrences(of: "<div data-layer=\"front\" id=\"front\"></div>",
                                                    with: "<div data-layer=\"front\" id=\"front\"></div><img src=\"logo.png\">")
        let refused = try run(["write-scene"], try Self.write(broken))
        #expect(refused.status == 3)
        #expect((try refused.json["refusal"] as? String)?.contains("Fix this first: ") == true)
        #expect(try Data(contentsOf: project) == before)
    }

    /// The stdio server lists the scene tools only with `--scenes`, takes a call of up to 2 MB then, and says in words when
    /// a call is larger; without the switch it is as before.
    @Test func theStdioServerListsTheToolsAndSaysWhenACallIsTooLarge() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("Talk.voxclip")
        try FileManager.default.copyItem(at: try FixtureLoader.sharedRoot(environment: [:]).appendingPathComponent("fixtures/scenes/v11-project.voxclip"), to: project)
        func lines(_ oversized: Int) -> Data {
            var input = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8 + [10])
            input += Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8 + [10])
            input += Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_clips","arguments":{"x":""#.utf8)
            input += Data(repeating: UInt8(ascii: "a"), count: oversized) + Data(#""}}}"#.utf8 + [10])
            return input
        }
        func replies(_ result: CLIResult) throws -> [JSONValue] {
            try String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        }
        let on = try replies(try runCLI(["mcp", "--project", project.path, "--scenes"], directory: directory, input: lines(SceneTools.maximumRequestBytes)))
        let names = on[1][ai: "result"][ai: "tools"].aiArray.compactMap { $0[ai: "name"].aiString }
        #expect(Array(names.suffix(4)) == ["scene_guide", "write_scene", "edit_scene", "read_scene"])
        #expect(on.last?[ai: "error"][ai: "message"] == .string(SceneTools.tooLarge))
        let off = try replies(try runCLI(["mcp", "--project", project.path], directory: directory, input: lines(HarnessInbox.maximumBytes)))
        #expect(!off[1][ai: "result"][ai: "tools"].aiArray.contains { $0[ai: "name"].aiString?.contains("scene") == true })
        #expect(off.last?[ai: "error"][ai: "message"] == .string("Message is too large."))
    }
}
