import Foundation

enum AtomicJSON {
    static func write(_ data: Data, to url: URL, overwrite: Bool = true) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if overwrite {
            try data.write(to: url, options: .atomic)
        } else {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".voxclip-save-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.linkItem(at: temporary, to: url)
        }
    }

    static func encoded<Value: Encodable>(_ value: Value) throws -> Data {
        var data = try ProjectJSON.encoder().encode(value)
        data.append(10)
        return data
    }
}
