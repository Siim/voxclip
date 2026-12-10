import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct CubeLUTTests {
    private struct Sample: Decodable, Sendable {
        let name: String
        let text: String
        let input: [Double]
        let amount: Double
        let output: [Double]
    }

    private struct Invalid: Decodable, Sendable {
        let text: String
        let line: Int
    }

    private struct Cases: Decodable {
        let samples: [Sample]
        let errors: [Invalid]
    }

    private static func cases() throws -> Cases {
        try JSONDecoder().decode(Cases.self, from: FixtureLoader.data("fixtures/looks/cube-cases.json"))
    }

    @Test func samplesDomainAndMixesTowardIdentity() throws {
        for sample in try Self.cases().samples {
            let lut = try CubeLUT.parse(sample.text)
            let pixel = lut.apply(SIMD3(sample.input[0], sample.input[1], sample.input[2]), amount: sample.amount)
            for channel in 0..<3 {
                #expect(abs(pixel[channel] - sample.output[channel]) < 0.000001, "\(sample.name)")
            }
        }
    }

    @Test func refusesInvalidTablesAtTheOffendingLine() throws {
        for invalid in try Self.cases().errors {
            #expect(throws: CubeLUT.ParseError(line: invalid.line)) { try CubeLUT.parse(invalid.text) }
        }
    }
}
