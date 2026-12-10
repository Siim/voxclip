import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) struct CameraLogTests {
    @Test func namesTheSavedDLogMDefaultButNotTheSameLUTAssignedManually() {
        let lut = "lut" + String(repeating: "a", count: 37)
        #expect(RecordingLogChoice.displayLabel(nil, detected: .dLogM, dLogMLUT: lut) == "D-Log M → Rec.709")
        #expect(RecordingLogChoice.displayLabel("d-log-m", detected: nil, dLogMLUT: lut) == "D-Log M → Rec.709")
        #expect(RecordingLogChoice.displayLabel(lut, detected: .dLogM, dLogMLUT: lut) == "LUT → Rec.709")
    }

    @Test func recordingChoicesRoundTripAndOverrideDetection() throws {
        let extensions = RecordingLogChoice.setting("none", for: "first", in: ["other": .bool(true)])
        let saved = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(extensions))
        let choices = RecordingLogChoice.read(saved)
        #expect(saved["other"] == .bool(true))
        #expect(RecordingLogChoice.resolve(choices["first"], detected: .appleLog, dLogMLUT: nil) == nil)
        #expect(RecordingLogChoice.resolve(choices["second"], detected: .appleLog, dLogMLUT: nil) == "apple-log")
        let lut = "lut" + String(repeating: "a", count: 37)
        #expect(RecordingLogChoice.resolve("d-log-m", detected: nil, dLogMLUT: lut) == lut)
        #expect(RecordingLogChoice.resolve(nil, detected: .dLogM, dLogMLUT: nil) == nil)
    }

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
