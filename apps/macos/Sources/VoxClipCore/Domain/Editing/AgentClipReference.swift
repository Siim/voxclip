import Foundation

public struct AgentClipReference: Codable, Sendable, Equatable {
    public let id: String
    public let number: Int
    public let title: String
}

extension AgentTurn {
    public mutating func addClipReferences(_ ids: [String], in project: Project) {
        var references = proposedClips ?? []
        var known = Set(references.map(\.id))
        for id in ids where known.insert(id).inserted {
            guard let index = project.edits.clips.firstIndex(where: { $0.id == id }) else { continue }
            references.append(.init(id: id, number: index + 1, title: project.edits.clips[index].title ?? "Untitled clip"))
        }
        proposedClips = references.isEmpty ? nil : references
    }
}

extension Project {
    public mutating func recordClipProposal(addedSince before: Project, title: String, mode: AgentThread.Mode) {
        let previous = Set(before.edits.clips.map(\.id))
        let added = edits.clips.map(\.id).filter { !previous.contains($0) }
        guard !added.isEmpty else { return }
        var thread = agentThread ?? AgentThread(id: "agent-\(id)", mode: mode)
        guard thread.turns.count < AgentThreadWire.maxTurns else { return }
        var turn = AgentTurn(id: "run-\(UUID().uuidString)", kind: .run, createdAt: Date(), request: .init(text: title),
                             connector: "", model: "", state: .kept)
        turn.addClipReferences(added, in: self)
        thread.turns.append(turn)
        agentThread = thread
    }
}
