import CryptoKit
import Foundation
import ImageIO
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
        // The page's random host is no part of the file it asked for (lead, step 3): "logo.png" is enough.
        #expect(report.contains("\u{201C}logo.png\u{201D}") && !report.contains("scene://") && !report.contains("/logo.png"))
        #expect(Self.stored(root).isEmpty)
        #expect(SceneTools.pageNotice == PageText.notice, "Core quotes with the scene client's notice")
    }

    /// The lead's point 4 of step 3: the creator's own picture is read through the renderer's own check (its place, a
    /// regular file, its size and digest), decoded at its own size; a file swapped since it was captured is refused.
    @Test func theCreatorsPictureIsReadThroughTheRenderersCheck() async throws {
        let root = ScenesFixture.temporary("data")
        var project = try Self.project()
        // A phone recording, 144 x 256 stored with a quarter turn: 256 x 144 upright.
        let still = try Data(contentsOf: ScenesFixture.shared.appendingPathComponent("fixtures/media/recording-0010.mp4"))
        let relative = try ContextDemoAsset.relativePath(projectId: project.id, assetId: "capture")
        let file = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try still.write(to: file)
        let asset = ContextDemoAsset(id: "capture", requestId: "request", target: .init(kind: .desktopApp, displayName: "Demo", locator: "org.voxclip.demo"),
                                     relativePath: relative, sha256: SHA256.hash(data: still).map { String(format: "%02x", $0) }.joined(),
                                     durationSeconds: 1, pixelWidth: 256, pixelHeight: 144, byteSize: Int64(still.count),
                                     createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let timeline = try RenderCallerInputs.timeline(project: project)
        let document = try ContextDemoDocument(project: project, planId: "plan", timeline: timeline)
            .placing(asset: asset, placement: .init(id: "placement", assetId: asset.id, source: .init(start: 0.2, end: 0.5), editedStartSeconds: 3),
                     expectedRevision: 0)
        project = try ContextDemoProject.setting(document, in: project, timeline: timeline)
        var draft = Self.draft(["index.html": Self.page])
        draft.pictures = [.init(id: "capture", name: "pictures/shot.png")]
        let host = Self.host(root)
        let made = try await host.make(draft, project)
        guard case .made(let digest, _) = made else { Issue.record("expected a page, got \(made)"); return }
        let png = root.appendingPathComponent("Scenes/\(digest)/pictures/shot.png")
        let source = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 256 && properties[kCGImagePropertyPixelHeight] as? Int == 144, "upright, at its own size")
        var swapped = still
        swapped[swapped.count - 1] ^= 0xFF
        try swapped.write(to: file)
        do {
            let again = try await host.make(draft, project)
            Issue.record("a swapped picture was read: \(again)")
        } catch {
            #expect(error.localizedDescription == "Picture capture couldn't be read: it changed or is missing. Capture it again in VoxClip.")
        }
    }

    /// The lead's step 4 through the real render: one note a beat, at its middle, in the page's pixels, with the face and
    /// free areas outside it; the words moved down onto the face are hidden more than at the top of the frame.
    @Test func whereThePersonIsIsMeasuredAtEachBeatsMiddle() async throws {
        let project = try Self.project()
        let notes = try await SceneToolHost.person(project, clipID: "clip-main", render: { _, _ in try await SceneCompositeTests.request() })
        let note = try #require(notes.count == 1 ? notes.first : nil)
        #expect(note.beat == "months" && note.page == PixelSize(width: 1080, height: 1920))
        #expect(abs(note.seconds - 1.5) < 0.05)
        let face = try #require(note.face)
        let top = try #require(note.hidden)
        #expect(!note.beside.isEmpty && !note.over.isEmpty && !note.overCaptionsHidden.isEmpty)
        for area in note.beside + note.over + note.overCaptionsHidden {
            #expect(area[0] >= face[0] + face[2] || face[0] >= area[0] + area[2] || area[1] >= face[1] + face[3] || face[1] >= area[1] + area[3],
                    "free area \(area) is off the face \(face)")
        }
        let page = try #require(try JSONSerialization.jsonObject(with: ScenesFixture.data("good")) as? [String: Any])
        let beats = try JSONSerialization.data(withJSONObject: try #require(page["beats"] as? [[String: Any]])
            .filter { $0["id"] as? String == "months" }
            .map { var beat = $0; beat["y"] = face[1]; beat["start"] = 0; beat["end"] = 2; return beat })
        let lower = try await SceneToolHost.person(project, clipID: "clip-main", render: { _, _ in
            try await SceneCompositeTests.request(data: ["beats": try JSONSerialization.jsonObject(with: beats)])
        })
        let onFace = try #require(lower.first?.hidden)
        #expect(onFace > top, "on the face \(onFace), at the top \(top)")
    }

    /// The lead after step 6: a beat whose biggest text is under a sixth of the picture's width (180 px at 1080) gets a note
    /// after it passes, never an error; at 200 px there is none.
    @Test func aSmallMainTextIsANoteNotAnError() async throws {
        let root = ScenesFixture.temporary("data")
        let made = try await Self.host(root).make(Self.draft(["index.html": Self.page]), try Self.project())
        guard case .made(_, let report) = made else { Issue.record("expected a page, got \(made)"); return }
        #expect(report.hasPrefix("9:16: Passes."), "\(report)")
        #expect(report.contains("Beat \u{201C}Hours\u{201D}: its biggest text is 140 px high, small on a phone."), "\(report)")
        let big = Self.page.replacingOccurrences(of: "font: 800 140px", with: "font: 800 200px")
        let larger = try await Self.host(root).make(Self.draft(["index.html": big]), try Self.project())
        guard case .made(_, let fine) = larger else { Issue.record("expected a page, got \(larger)"); return }
        #expect(!fine.contains("small on a phone"), "\(fine)")
    }

    /// The lead's step 4: a helper that ends while the page is checked is said in words, nothing is stored, and the check
    /// ends (bounded here at 60 s, so a hang fails instead of holding the run).
    @Test func aHelperThatEndsDuringTheCheckIsSaidAndNothingIsStored() async throws {
        let root = ScenesFixture.temporary("data")
        let script = root.appendingPathComponent("voxclip-scene")
        try "#!/bin/sh\nexit 3\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let host = SceneToolHost.make(locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]),
                                      shared: SharedResources(root: ScenesFixture.shared), helper: { script })
        let draft = Self.draft(["index.html": Self.page]), project = try Self.project()
        let said = try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                do {
                    let made = try await host.make(draft, project)
                    if case .refused(let report) = made { return report }
                    return "made: \(made)"
                } catch { return error.localizedDescription }
            }
            group.addTask { try await Task.sleep(for: .seconds(60)); return nil }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        let words = try #require(said, "the check didn't end within 60 s")
        #expect(words.contains("scene helper") && !words.hasPrefix("made"), "\(words)")
        #expect(!words.contains(root.path), "no paths: \(words)")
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

    /// Review 5, cause 2 (finding 7): an edit asks of its base what a look asks of a page. A captions-only edit of a page
    /// this Mac hasn't allowed hears the preview's refusal, and the page stays unallowed.
    @Test func anEditOfAPageThisMacHasNotAllowedHearsThePreviewsRefusal() async throws {
        let root = ScenesFixture.temporary("data")
        let staging = root.appendingPathComponent("copied", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data(Self.page.utf8).write(to: staging.appendingPathComponent("index.html"))
        let assets = SceneAssets(root: root.appendingPathComponent("Scenes"))
        let digest = try assets.store(staging)
        #expect(!assets.isAllowed(digest))
        let edited = try await Self.host(root).make(Self.draft([:], base: digest, check: .beats([])), try Self.project())
        #expect(edited == .refused(report: SceneFrames.needsOK), "\(edited)")
        #expect(!assets.isAllowed(digest))
    }

    /// A draft of `clip` with one beat a `(id, first word, last word, start offset, end offset)`, each beat's text its id.
    static func draft(clip: String, beats: [(String, String, String, Double, Double)], page: String = Self.page, base: String? = nil,
                      check: SceneDraft.Check = .everything, text: (String) -> String = { $0.uppercased() }) -> SceneDraft {
        let data: JSONValue = .object(["colors": .object(["text": .string("#ffffff")]),
                                       "beats": .array(beats.map { beat in
                                           .object(["id": .string(beat.0), "text": .string(text(beat.0)), "rect": .array([60, 700, 960, 300].map { .number($0) })])
                                       })])
        let scene = ProjectScene(id: "scene-\(clip)", clipId: clip, title: "Beats", asset: base ?? "", layers: [.front], captions: .shown,
                                 beats: beats.map { .init(id: $0.0, name: $0.0, firstWordId: $0.1, lastWordId: $0.2, startOffset: $0.3, endOffset: $0.4) },
                                 variants: ["9:16": data])
        return SceneDraft(base: base, files: base == nil ? ["index.html": page] : [:], pictures: [], fonts: [], scene: scene, check: check)
    }

    /// Review 5, cause 3 (finding 10): a page is checked as the renderer draws it, each group of beats by itself from its own
    /// frame 0. A page that needs both of its beats on load works on the whole clip's data but not on one group's, so it
    /// is refused before it is stored.
    @Test func aPageIsCheckedGroupByGroupAsItIsDrawn() async throws {
        let root = ScenesFixture.temporary("data")
        let both = Self.page.replacingOccurrences(of: "init(data, info) {",
                                                  with: "init(data, info) { if (data.beats.length < 2) throw new Error('This page draws both beats together.');")
        let made = try await Self.host(root).make(Self.draft(clip: "clip-two", beats: [("start", "w5", "w5", 0, 0), ("ship", "w11", "w12", 0, 0)], page: both),
                                                 try Self.project())
        guard case .refused(let report) = made else { Issue.record("expected a refusal, got \(made)"); return }
        #expect(report.contains("both beats together"), "\(report)")
        #expect(Self.stored(root).isEmpty)
    }

    /// Review 5, cause 3: a value outside the beats is drawn with every group, so it is unused only when no group uses it.
    /// An accent colour only the second beat shows is in use; a colour no beat shows is still refused.
    @Test func aValueOutsideTheBeatsIsUnusedOnlyWhenNoGroupUsesIt() async throws {
        let root = ScenesFixture.temporary("data")
        let accent = Self.page.replacingOccurrences(of: "e.style.color = data.colors.text;",
                                                    with: "e.style.color = b.id === 'ship' ? data.colors.accent : data.colors.text;")
        func draft(_ colors: JSONValue) -> SceneDraft {
            var draft = Self.draft(clip: "clip-two", beats: [("start", "w5", "w5", 0, 0), ("ship", "w11", "w12", 0, 0)], page: accent)
            draft.scene.variants["9:16"] = draft.scene.variants["9:16"].map { variant in
                guard case .object(var fields) = variant else { return variant }
                fields["colors"] = colors
                return .object(fields)
            }
            return draft
        }
        let used = try await Self.host(root).make(draft(.object(["text": .string("#ffffff"), "accent": .string("#ffb84d")])), try Self.project())
        guard case .made = used else { Issue.record("expected a page, got \(used)"); return }
        let unused = try await Self.host(root).make(draft(.object(["text": .string("#ffffff"), "accent": .string("#ffb84d"), "spare": .string("#123456")])),
                                                   try Self.project())
        guard case .refused(let report) = unused else { Issue.record("expected a refusal, got \(unused)"); return }
        #expect(report.contains("colors.spare"), "\(report)")
    }

    /// Review 5, cause 3: how long the check of a page drawn in eight groups takes (reported, never asserted).
    @Test func aPageInEightGroupsIsTimed() async throws {
        let root = ScenesFixture.temporary("data")
        let beats = stride(from: 1, through: 15, by: 2).map { ("w\($0)", "w\($0)", "w\($0)", 0.0, 0.0) }
        let started = ContinuousClock.now
        let made = try await Self.host(root).make(Self.draft(clip: "clip-main", beats: beats), try Self.project())
        print("CHECK-TIME eight groups: \(started.duration(to: .now))")
        guard case .made = made else { Issue.record("expected a page, got \(made)"); return }
    }

    /// Review 5, cause 3: a quick edit checks each changed beat at its own first, middle and last frame, counted in its
    /// group as it is drawn, so two touching beats are each seen; frames past the checker's limit are said to be left out.
    @Test func aQuickEditSamplesEachChangedBeatByItself() async throws {
        let root = ScenesFixture.temporary("data")
        let host = Self.host(root)
        let beats = [("hours", "w7", "w8", 0.0, 0.0), ("week", "w9", "w10", 0.0, 0.0)]
        guard case .made(let digest, _) = try await host.make(Self.draft(clip: "clip-two", beats: beats), try Self.project()) else {
            Issue.record("expected a page"); return
        }
        let edited = try await host.make(Self.draft(clip: "clip-two", beats: beats, base: digest, check: .beats(["hours", "week"]), text: { $0 + "!" }),
                                         try Self.project())
        guard case .made(_, let report) = edited else { Issue.record("expected a page, got \(edited)"); return }
        #expect(report.contains("Checked frames 0, 14, 29, 30, 44, 59;"), "\(report)")

        // Nineteen touching beats, three frames each, past the 48 one check takes.
        let many = (1...15).map { ("w\($0)", "w\($0)", "w\($0)", 0.0, 0.0) }
            + [("w1a", "w1", "w1", 0, -0.25), ("w1b", "w1", "w1", 0.25, 0), ("w2a", "w2", "w2", 0, -0.25), ("w2b", "w2", "w2", 0.25, 0)]
        guard case .made(let page, _) = try await host.make(Self.draft(clip: "clip-main", beats: many), try Self.project()) else {
            Issue.record("expected a page"); return
        }
        let all = try await host.make(Self.draft(clip: "clip-main", beats: many, base: page, check: .beats(Set(many.map(\.0))), text: { $0 + "!" }),
                                      try Self.project())
        guard case .made(_, let left) = all else { Issue.record("expected a page, got \(all)"); return }
        #expect(left.contains("frames of the changed beats were not checked"), "\(left)")
    }

    /// Review 5, cause 6 (finding 14): the face is measured on the picture as the frame shows it, the clip's motion cue
    /// applied, with graphics and without: a push-in makes the face bigger.
    @Test(arguments: [true, false])
    func theFaceIsMeasuredWhereTheMotionCueMovesIt(scene: Bool) async throws {
        let project = try Self.project()
        func face(pushed: Bool) async throws -> [Int] {
            let notes = try await SceneToolHost.person(project, clipID: "clip-main", render: { _, _ in
                var request = try await SceneCompositeTests.request()
                if !scene { request.scene = nil }
                if pushed {
                    request.motionClipID = "clip-main"
                    request.motionCues = [MotionCue(id: "push", clipID: "clip-main", sourceStart: 0, sourceEnd: 3,
                                                    keyframes: [.init(progress: 0, scale: 1.35), .init(progress: 1, scale: 1.35)])]
                }
                return request
            })
            return try #require(notes.first?.face)
        }
        let still = try await face(pushed: false), pushed = try await face(pushed: true)
        #expect(Double(pushed[2]) > Double(still[2]) * 1.2, "the face \(still), pushed in \(pushed)")
    }

    /// Review 5, cause 6 (finding 16): measuring opens the clip's recordings as the finished look does, through the source
    /// read's own check, so a recording the project doesn't hold is refused in the app's words, never by its name.
    @Test func measuringBindsItsFilesAsTheFinishedLookDoes() async throws {
        let root = ScenesFixture.temporary("data")
        let host = SceneToolHost.make(locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]), shared: SharedResources(root: ScenesFixture.shared),
                                      helper: { try ScenesFixture.helper() }, render: { _, _ in try await SceneCompositeTests.request() })
        let person = try #require(host.person)
        do {
            let notes = try await person(try Self.project(), "clip-main")
            Issue.record("measured a recording the project doesn't hold: \(notes.count) notes")
        } catch {
            #expect(error.localizedDescription == "The project's source video is missing. Relink it in VoxClip.")
        }
    }
}
