import Foundation
import Testing
@testable import VoxClipCore

/// The title-over-face note's arithmetic and text on made-up geometry, the vector Windows replays too.
@Suite struct TextOverFaceVectorTests {
    struct Vector: Decodable {
        struct Band: Decodable { let left, right, top, bottom: Double }
        struct Feature: Decodable { let face: ClipEffect.Rect; let features: ClipEffect.Rect }
        struct Cover: Decodable { let box: ClipEffect.Rect; let face: ClipEffect.Rect; let cover: Double }
        struct Case: Decodable {
            let name: String
            let items: [TextOverFace.Item]
            let samples: [TextOverFace.Sample]
            let lines: [TimelineCheck.Line]
        }
        let coverLimit: Double
        let timeLimit: Double
        let featureBand: Band
        let featureCases: [Feature]
        let covers: [Cover]
        let cases: [Case]
    }

    static func vector() throws -> Vector { try FixtureLoader.decode(Vector.self, at: "fixtures/agent-chat/text-over-face-cases.json") }

    @Test func limitsAndCoverAreTheVectors() throws {
        let vector = try Self.vector()
        #expect(TextOverFace.coverLimit == vector.coverLimit)
        #expect(TextOverFace.timeLimit == vector.timeLimit)
        let band = TextOverFace.featureBand
        #expect([band.left, band.right, band.top, band.bottom] == [vector.featureBand.left, vector.featureBand.right,
                                                                   vector.featureBand.top, vector.featureBand.bottom])
        for item in vector.featureCases {
            let features = TextOverFace.features(inFace: item.face)
            for (actual, expected) in zip([features.x, features.y, features.width, features.height],
                                          [item.features.x, item.features.y, item.features.width, item.features.height]) {
                #expect(abs(actual - expected) < 1e-12)
            }
        }
        for item in vector.covers { #expect(abs(TextOverFace.cover(item.box, face: item.face) - item.cover) < 1e-9) }
    }

    @Test func everyCaseGivesItsLines() throws {
        for item in try Self.vector().cases {
            #expect(TextOverFace.lines(item.items, samples: item.samples) == item.lines, "\(item.name)")
        }
    }
}
