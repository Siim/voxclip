import Foundation

public enum RecordingLogChoice {
    private static let key = "recordingLog"

    public static func read(_ extensions: [String: JSONValue]?) -> [String: String] {
        guard case let .object(values) = extensions?[key] else { return [:] }
        return values.compactMapValues { value in
            guard case let .string(choice) = value, choice == "none" || CameraLogProfile(rawValue: choice) != nil || ImportedLUTLibrary.isID(choice) else { return nil }
            return choice
        }
    }

    public static func setting(_ choice: String?, for recording: String, in extensions: [String: JSONValue]?) -> [String: JSONValue] {
        var result = extensions ?? [:]
        var choices = read(extensions)
        choices[recording] = choice
        result[key] = choices.isEmpty ? nil : .object(choices.mapValues(JSONValue.string))
        return result
    }

    public static func resolve(_ choice: String?, detected: CameraLogProfile?, dLogMLUT: String?) -> String? {
        switch choice ?? detected?.rawValue {
        case CameraLogProfile.appleLog.rawValue: return CameraLogProfile.appleLog.rawValue
        case CameraLogProfile.dLogM.rawValue: return dLogMLUT
        case let id? where ImportedLUTLibrary.isID(id): return id
        default: return nil
        }
    }

    public static func displayLabel(_ choice: String?, detected: CameraLogProfile?, dLogMLUT: String?) -> String {
        let isDLogM = (choice ?? detected?.rawValue) == CameraLogProfile.dLogM.rawValue
        switch resolve(choice, detected: detected, dLogMLUT: dLogMLUT) {
        case CameraLogProfile.appleLog.rawValue: return "Apple Log → Rec.709"
        case .some where isDLogM: return "D-Log M → Rec.709"
        case .some: return "LUT → Rec.709"
        case nil where isDLogM: return "D-Log M · Add a conversion LUT"
        default: return "As filmed"
        }
    }
}

public enum CameraLogProfile: String, Codable, Sendable {
    case appleLog = "apple-log"
    case dLogM = "d-log-m"

    public static func detect(transfer: String?, primaries: String?, makerProfile: String?) -> Self? {
        func tag(_ value: String?) -> String {
            value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        }
        let transfer = tag(transfer)
        let gamut = tag(primaries)
        let profile = tag(makerProfile)
        switch transfer {
        case "com.apple.rec2020.apple-log", "apple-log", "apple log": return .appleLog
        case "com.apple.rec2020.apple-log2", "apple-log2", "apple log 2": return nil
        case "d-log m", "d-log-m": return .dLogM
        default: break
        }
        if ["dji d-log m", "d-log m", "d-log-m"].contains(profile) { return .dLogM }
        if ["apple-log", "apple log"].contains(profile), ["", "bt2020", "rec2020", "itu_r_2020"].contains(gamut) {
            return .appleLog
        }
        return nil
    }

    public static func appleLogToDisplay(_ encoded: SIMD3<Double>) -> SIMD3<Double> {
        func decode(_ value: Double) -> Double {
            if value >= 0.2085553187 { return exp2((value - 0.69336945) / 0.08550479) - 0.00964052 }
            return sqrt(max(0, value) / 47.28711236) - 0.05641088
        }

        let red = decode(encoded.x)
        let green = decode(encoded.y)
        let blue = decode(encoded.z)
        let linearRed = 1.660491 * red - 0.587641 * green - 0.072850 * blue
        let linearGreen = -0.124550 * red + 1.132900 * green - 0.008350 * blue
        let linearBlue = -0.018151 * red - 0.100579 * green + 1.118730 * blue
        let peak = max(linearRed, max(linearGreen, linearBlue))
        let scale = peak > 0.75 ? (1 - 0.25 / (1 + 4 * (peak - 0.75))) / peak : 1
        func display(_ value: Double) -> Double { pow(max(0, value * scale), 1 / 2.4) }
        return SIMD3(display(linearRed), display(linearGreen), display(linearBlue))
    }
}
