import Foundation
import Testing
@testable import VoxClipCore

/// The creator's own picture in Context demo (spec/context-demo.md, "Your own picture"): the shared fit vectors for 16:9, 9:16 and
/// 1:1, and a v4 project holding one, which needs no new field or version. C# runs the same vectors (ContextDemoOwnPictureTests).
@Suite(.offlineFixtures) struct ContextDemoOwnPictureTests {
    private struct Size: Decodable { let width: Double; let height: Double }
    private struct Frame: Decodable { let x: Double; let y: Double; let width: Double; let height: Double }
    private struct Case: Decodable { let name: String; let picture: Size; let expected: [String: Frame] }
    private struct Vectors: Decodable { let locator: String; let outputs: [String: Size]; let cases: [Case] }

    @Test func theWholePictureShowsInEveryShape() throws {
        let vectors = try JSONDecoder().decode(Vectors.self, from: FixtureLoader.data("fixtures/context-demo/picture-fit.json"))
        #expect(vectors.locator == ContextDemoOwnPicture.target.locator)
        #expect(Set(vectors.outputs.keys) == ["16:9", "9:16", "1:1"])
        var checked = 0
        for item in vectors.cases {
            for (shape, output) in vectors.outputs {
                let expected = try #require(item.expected[shape], "\(item.name) \(shape)")
                let frame = ContextDemoOwnPicture.fit(pictureWidth: item.picture.width, pictureHeight: item.picture.height,
                                                     outputWidth: output.width, outputHeight: output.height)
                for (actual, wanted) in [(frame.x, expected.x), (frame.y, expected.y), (frame.width, expected.width), (frame.height, expected.height)] {
                    #expect(abs(actual - wanted) < 0.000_001, "\(item.name) \(shape): \(frame)")
                }
                // Whole: inside the output, touching two opposite edges, with the picture's shape.
                #expect(frame.x >= 0 && frame.y >= 0 && frame.x + frame.width <= output.width + 0.000_001
                    && frame.y + frame.height <= output.height + 0.000_001)
                #expect(abs(frame.width - output.width) < 0.000_001 || abs(frame.height - output.height) < 0.000_001)
                #expect(abs(frame.width / frame.height - item.picture.width / item.picture.height) < 0.000_001)
                checked += 1
            }
        }
        #expect(checked == vectors.cases.count * 3)
    }

    @Test func aV4ProjectHoldsThePictureAsADesktopTargetWithoutANewVersion() throws {
        var value = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/context-demo/v4-project.voxclip"))
        guard case .object(var root) = value, case .object(var demo)? = root["contextDemo"],
              case .array(var assets)? = demo["assets"], case .object(var asset)? = assets.first else {
            Issue.record("Expected the v4 fixture to hold one asset")
            return
        }
        asset["target"] = .object(["kind": .string("desktopApp"), "displayName": .string("Picture"),
                                   "locator": .string("com.voxclip.picture")])
        assets[0] = .object(asset)
        demo["assets"] = .array(assets)
        root["contextDemo"] = .object(demo)
        value = .object(root)
        let project = try ProjectJSON.decode(JSONEncoder().encode(value))
        let stored = try #require(project.contextDemo?.assets.first)
        #expect(project.schemaVersion == 4)
        #expect(stored.target == ContextDemoOwnPicture.target)
        #expect(ContextDemoOwnPicture.isPicture(stored.target))
        #expect(try ProjectJSON.decode(ProjectJSON.encode(project)) == project)
        // A recording of an app whose bundle ID is not the reserved locator stays an ordinary recording.
        #expect(!ContextDemoOwnPicture.isPicture(ContextDemoTarget(kind: .desktopApp, displayName: "Preview", locator: "com.apple.Preview")))
        #expect(!ContextDemoOwnPicture.isPicture(ContextDemoTarget(kind: .webPage, displayName: "x", locator: "com.voxclip.picture")))
    }
}
