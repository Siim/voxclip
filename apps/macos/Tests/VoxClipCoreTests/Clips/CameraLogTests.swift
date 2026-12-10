import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct CameraLogTests {
    private struct Detection: Decodable {
        let transfer: String?
        let primaries: String?
        let profile: String?
        let expected: String?
    }

    private struct Conversion: Decodable {
        let encoded: [Double]
        let display: [Double]
    }

    private struct Cases: Decodable {
        let detection: [Detection]
        let conversion: [Conversion]
    }

    private func vectors() throws -> Cases {
        try JSONDecoder().decode(Cases.self, from: FixtureLoader.data("fixtures/looks/camera-log-cases.json"))
    }

    @Test func detectsOnlyExplicitCameraProfiles() throws {
        for row in try vectors().detection {
            let actual = CameraLogProfile.detect(transfer: row.transfer, primaries: row.primaries, makerProfile: row.profile)
            #expect(actual?.rawValue == row.expected, "\(row.transfer ?? "") \(row.profile ?? "")")
        }
    }

    @Test func convertsAppleLogToRec709Display() throws {
        for row in try vectors().conversion {
            let actual = CameraLogProfile.appleLogToDisplay(SIMD3(row.encoded[0], row.encoded[1], row.encoded[2]))
            for channel in 0..<3 { #expect(abs(actual[channel] - row.display[channel]) < 0.00005) }
        }
    }
}
