import Foundation
import os

public enum AgentSkillDraft {
    public final class Dispatch: Sendable, Equatable {
        private let sent = OSAllocatedUnfairLock(initialState: false)
        private let onSent: @Sendable () -> Void
        public init(onSent: @escaping @Sendable () -> Void = {}) { self.onSent = onSent }
        public var wasSent: Bool { sent.withLock { $0 } }
        func markSent() {
            let first = sent.withLock { sent in
                let first = !sent
                sent = true
                return first
            }
            if first { onSent() }
        }
        public static func == (left: Dispatch, right: Dispatch) -> Bool { left === right }
    }
    private struct Prompt: Decodable {
        let system: String
        let schemaName: String
        let schema: JSONValue
        let maxOutputTokens: Int
        let timeoutSeconds: Int
        let maxEvidenceBytes: Int
    }

    public struct Prepared: Sendable {
        public let maximumUSD: Decimal?
        let connector: any LLMConnector
        let model: String
        let request: LLMRequest

        public var connectorID: ConnectorID { connector.id }

        public func send(approved: Bool, keyApproved: Bool = false, dispatch: Dispatch? = nil) async throws -> String {
            if maximumUSD != nil && !approved { throw SkillEditorStore.EditError(message: "Confirm the price before drafting this skill.") }
            if maximumUSD != nil && !keyApproved { throw SkillEditorStore.EditError(message: AgentSkillDraft.keyApprovalReason) }
            var request = request
            request.agentChatKeyApproved = keyApproved && maximumUSD != nil
            if connector.id == .claudeCode { request.claudeBudgetUSD = maximumUSD }
            request.skillDraftDispatch = maximumUSD != nil ? dispatch : nil
            let response: RawCompletion
            do {
                response = try await connector.send(request, model: model)
            } catch LLMError.cliTooOld where request.claudeBudgetUSD != nil {
                throw SkillEditorStore.EditError(message: "Update Claude Code to set a budget for this request.")
            }
            guard response.stop == .complete else { throw SkillEditorStore.EditError(message: "The connector did not finish writing the skill.") }
            let output = response.object ?? response.text.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
            guard let markdown = output?[ai: "markdown"].aiString, SkillLibrary.draftName(markdown) != nil else {
                throw SkillEditorStore.EditError(message: "This skill has an invalid header.")
            }
            return markdown
        }
    }

    public static let keyApprovalReason = "Approve this key for the thread to draft a skill."

    public static func canDraft(_ turn: AgentTurn) -> Bool {
        turn.kind == .agent && turn.completedAt != nil && ![.running, .failed, .stopped].contains(turn.state)
    }

    public static func prepare(_ turn: AgentTurn, shared: SharedResources, connector: any LLMConnector) async throws -> Prepared {
        guard canDraft(turn) else { throw SkillEditorStore.EditError(message: "Wait until the turn finishes.") }
        guard connector.id.rawValue == turn.connector, !turn.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkillEditorStore.EditError(message: "The connector that ran this turn is unavailable.")
        }
        guard await connector.status() == .ready else {
            throw SkillEditorStore.EditError(message: "The connector that ran this turn is not ready.")
        }
        let usesKey: Bool
        switch connector.id {
        case .claudeCode, .codex:
            guard let billing = CLISignIn.agentChatBilling(await connector.knownCLIAuthMethod(), connector: connector.id) else {
                throw SkillEditorStore.EditError(message: "VoxClip couldn't tell how this connector is signed in.")
            }
            usesKey = billing == .apiKey
        case .ollama, .lmstudio, .appleFoundation: usesKey = false
        default: usesKey = true
        }
        if usesKey && connector.id == .codex {
            throw SkillEditorStore.EditError(message: "VoxClip can’t cap this request with a Codex API key.")
        }
        let prompt = try JSONDecoder().decode(Prompt.self, from: Data(contentsOf: shared.root.appending(path: "prompts/save-as-skill.json")))
        let evidence = try JSONEncoder().encode(JSONValue.object([
            "request": .string(turn.request.text), "summary": .string(turn.summary),
            "changes": .array(turn.changes.map { .string($0.label) }),
        ]))
        guard evidence.count <= prompt.maxEvidenceBytes else {
            throw SkillEditorStore.EditError(message: "This turn is too long to save as a skill.")
        }
        var request = LLMRequest(feature: .agentChat, system: prompt.system, instruction: String(decoding: evidence, as: UTF8.self),
                                 schemaName: prompt.schemaName, schema: prompt.schema, maxOutputTokens: prompt.maxOutputTokens,
                                 effort: .low, timeout: .seconds(prompt.timeoutSeconds), tag: "save-as-skill-v1")
        request.exactSingleSend = true
        guard usesKey else { return Prepared(maximumUSD: nil, connector: connector, model: turn.model, request: request) }
        let priced: ConnectorID = connector.id == .claudeCode ? .anthropic : connector.id
        let prices = try ClipAutopilotImagePrices(shared: shared)
        guard let rate = prices.usd(tokens: 1_000_000, connector: priced, model: turn.model) else {
            throw SkillEditorStore.EditError(message: "VoxClip can't price this request against the video’s cap.")
        }
        let input = evidence.count + prompt.system.utf8.count + (try JSONEncoder().encode(prompt.schema).count) + 2048
        var estimate = (Decimal(input) * 5 / 4 + Decimal(request.maxOutputTokens) * 10) * rate / 1_000_000
        var maximum = Decimal()
        NSDecimalRound(&maximum, &estimate, 2, .up)
        return Prepared(maximumUSD: maximum, connector: connector, model: turn.model, request: request)
    }
}
