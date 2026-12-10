import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct CubeLUTTests {
    @Test func rejectsAnOversizedRowWithoutCollectingTheRestOfTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("cube")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "LUT_1D_SIZE 2\r\n0 0 0\r" + String(repeating: "0 ", count: 2_000_000) + String(repeating: "\n", count: 12_000_000)
        try Data(text.utf8).write(to: url)
        let fromDisk = try String(contentsOf: url, encoding: .utf8)
        let start = ContinuousClock.now
        #expect(throws: CubeLUT.ParseError(line: 3)) { try CubeLUT.parse(fromDisk) }
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .seconds(1), "Malformed LUT parse took \(elapsed)")
    }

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
        let imported: Import
    }

    private struct Import: Decodable {
        let text: String
        let id: String
        let label: String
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

    @Test func importsByContentAndLoadsAfterTheOriginalIsGone() throws {
        let row = try Self.cases().imported
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.cube")
        try Data(row.text.utf8).write(to: original)
        let library = ImportedLUTLibrary(dataDirectory: directory)
        try library.importFile(at: original)
        try library.setDLogMDefault(row.id)
        try FileManager.default.removeItem(at: original)

        let reopened = ImportedLUTLibrary(dataDirectory: directory)
        #expect(reopened.entries() == [.init(id: row.id, label: row.label)])
        #expect(try reopened.load(id: row.id).title == row.label)
        #expect(reopened.dLogMDefault == row.id)
        #expect(!ClipColorGrade(preset: row.id).isNeutral)
    }
}
