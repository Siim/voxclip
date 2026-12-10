import Foundation

public struct AgentClipReference: Codable, Sendable, Equatable {
    public let id: String
    public let number: Int
    public let title: String
    public var wasKept: Bool?
}

extension AgentTurn {
    fileprivate func proposesPendingClip(_ id: String) -> Bool {
        isPending && proposedClips?.contains(where: { $0.id == id && $0.wasKept != true }) == true
    }

    public func isIndividuallyKept(_ change: AgentChange) -> Bool {
        change.review == .kept || (!change.patch.isEmpty && change.patch.allSatisfy { isIndividuallyKept($0) })
    }

    func isIndividuallyKept(_ patch: AgentPatch) -> Bool {
        if (patch.beforeMissing == true || AgentEffectCard.catalogueLookClip(patch) != nil),
           events.contains(where: { $0.kind == .keep && $0.undoName == "Keep effect: \(patch.path)" }) { return true }
        guard patch.beforeMissing == true else { return false }
        return proposedClips?.contains { clip in
            guard clip.wasKept == true else { return false }
            let path = "/edits/clips[id=\(AgentPatchPath.escape(clip.id))]"
            return patch.path == path
        } == true
    }

    mutating func keepAddedClips(_ change: AgentChange, in project: inout Project) {
        for reference in proposedClips ?? [] {
            let path = "/edits/clips[id=\(AgentPatchPath.escape(reference.id))]"
            if change.patch.contains(where: { $0.path == path && $0.beforeMissing == true }) {
                _ = keepClipReference(reference.id, in: &project)
            }
        }
    }

    fileprivate mutating func keepClipReference(_ id: String, in project: inout Project) -> Bool {
        guard let clip = project.edits.clips.firstIndex(where: { $0.id == id }),
              let reference = proposedClips?.firstIndex(where: { $0.id == id && $0.wasKept != true }) else { return false }
        proposedClips?[reference].wasKept = true
        project.edits.clips[clip].selected = true
        return true
    }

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
    public func isPendingAgentClip(_ id: String) -> Bool {
        agentThread?.turns.contains { $0.proposesPendingClip(id) } == true
    }

    public func keepingPendingAgentClip(_ id: String) -> Project? {
        var next = self
        guard var thread = agentThread, let turn = thread.turns.firstIndex(where: { $0.proposesPendingClip(id) }),
              thread.turns[turn].keepClipReference(id, in: &next) else { return nil }
        AgentTurns.resolveKeptClipChanges(&thread.turns[turn])
        next.agentThread = thread
        return next
    }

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
