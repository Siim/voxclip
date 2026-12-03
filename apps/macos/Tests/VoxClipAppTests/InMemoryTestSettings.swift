import VoxClipCore

actor InMemoryTestSettings: SettingsStore {
    let values: [String: JSONValue]
    private(set) var saved: [SettingsDocument] = []
    init(values: [String: JSONValue] = [:]) { self.values = values }
    func load() async throws -> SettingsDocument { saved.last ?? SettingsDocument(values: values) }
    func save(_ settings: SettingsDocument) async throws { saved.append(settings) }
    func flush() async throws {}
}
