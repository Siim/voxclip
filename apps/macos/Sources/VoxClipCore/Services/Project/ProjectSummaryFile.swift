import Foundation

public actor ProjectSummaryFile {
    private let url: URL

    public init(dataDirectory: URL) {
        url = dataDirectory.appendingPathComponent("project-summaries.json")
    }

    public func load() throws -> ProjectSummaryStore {
        do {
            return try ProjectJSON.decoder().decode(ProjectSummaryStore.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return ProjectSummaryStore()
        } catch is DecodingError {
            return ProjectSummaryStore()
        }
    }

    public func update(_ change: @Sendable (inout ProjectSummaryStore) -> Void) throws {
        var store = try load()
        change(&store)
        try AtomicJSON.write(AtomicJSON.encoded(store), to: url)
    }
}
