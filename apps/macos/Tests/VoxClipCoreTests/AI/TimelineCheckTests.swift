import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct TimelineCheckTests {
    @Test func xLengthUsesTheSpedUpCut() throws {
        let vectors = try JSONDecoder().decode(JSONValue.self, from: FixtureLoader.data("fixtures/agent-chat/check-cases.json"))
        let clean = try #require(vectors[ai: "cases"].aiArray.first { $0[ai: "id"].aiString == "clean" })
        var project = try ProjectJSON.decode(JSONEncoder().encode(clean[ai: "project"]))
        var transcript = try #require(project.transcript)
        let scale = 150 / (try #require(transcript.words.last)).end
        for index in transcript.words.indices {
            transcript.words[index].start *= scale
            transcript.words[index].end *= scale
        }
        project.transcript = transcript
        project.media.source.durationSeconds = 150
        let clipID = "clip-main"
        let targets = TimelineCheck.Targets(names: ["X"])
        #expect(TimelineCheck.run(project: project, clipId: clipID, targets: targets).contains { $0.rule == "platform_length" })
        project.clipControls = [.init(clipId: clipID, speed: 1.25)]
        #expect(!TimelineCheck.run(project: project, clipId: clipID, targets: targets).contains { $0.rule == "platform_length" })
    }

    @Test func sharedVectors() throws {
        let data = try FixtureLoader.data("fixtures/agent-chat/check-cases.json")
        let cases = try JSONDecoder().decode(JSONValue.self, from: data)[ai: "cases"].aiArray
        #expect(!cases.isEmpty)
        let library = try CaptionStyleLibrary(shared: SharedResources.locate())
        for vector in cases {
            let clipID = "clip-main"
            let id = try #require(vector[ai: "id"].aiString)
            let project = try ProjectJSON.decoder().decode(Project.self, from: JSONEncoder().encode(vector[ai: "project"]))
            let style = library.style(id: project.captionSettings(forClip: clipID).styleId)
            let actual = TimelineCheck.run(project: project, clipId: clipID, targets: .init(
                names: vector[ai: "targets"].aiArray.compactMap(\.aiString), captionStyle: style,
                missingMediaKeys: Set(vector[ai: "missingMediaKeys"].aiArray.compactMap(\.aiString))))
            let expected = try JSONDecoder().decode([TimelineCheck.Line].self, from: JSONEncoder().encode(vector[ai: "lines"]))
            #expect(actual == expected, "\(id)")
            if id == "portrait-caption" {
                let fileCases = try #require(ExportCheckReplayTests.document()["cases"]?.aiArray)
                let fileCase = try #require(fileCases.first { $0[ai: "id"].aiString == "a-caption-in-the-9x16-bottom-band" })
                let r49 = ExportCheck.captions(try ExportCheckReplayTests.input(fileCase[ai: "input"]))
                #expect(r49.items.first?.band == .bottom && actual.first?.rule == "caption_band")
            }
        }
    }
}
