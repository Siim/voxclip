import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// read_frames with picture finished checks the shape of its arguments first, with the refusals Windows says too (review
/// cause 7, `shared/fixtures/agent-chat/finished-shape-cases.json`): a case without a refusal passes every shape check here
/// and answers needsMac there.
@Suite(.offlineFixtures) struct FinishedShapeCasesTests {
    struct Vector: Decodable {
        struct Case: Decodable { let name: String; let args: JSONValue; let refusal: String? }
        let project: String
        let cases: [Case]
    }

    static let shapeRefusals: Set<String> = [
        "Choose source or finished for picture.", "Give one to four project times inside a recording.",
        "Choose a clip id from read_clips.", "Name a proposal that propose_timeline returned.",
    ]

    @Test func everyCaseIsRefusedAsOnWindowsOrPassesItsShape() async throws {
        let vector = try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/finished-shape-cases.json")
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/\(vector.project)"))
        try #require(vector.cases.contains { $0.refusal == nil } && vector.cases.contains { $0.refusal != nil })
        let draw: HarnessFinishedDraw = { _, _, times in times.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") } }
        for item in vector.cases {
            let refusal: String?
            do {
                _ = try await HarnessTools.call(.readFrames, arguments: item.args, project: project, shared: nil, finishedFrames: draw, chat: false)
                refusal = nil
            } catch { refusal = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
            if let expected = item.refusal {
                #expect(refusal == expected, "\(item.name)")
            } else {
                // Past its shape: a saved clip draws; a proposal is looked up as staged, which no shape rule refuses.
                #expect(refusal.map { !Self.shapeRefusals.contains($0) } ?? true, "\(item.name): \(refusal ?? "")")
            }
        }
    }
}
