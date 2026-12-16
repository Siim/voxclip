import Foundation
import os

public enum AgentSkillDraft {
    /// Where one request stands against its sender (r23 D3): a request is claimed right before it goes out, and one its
    /// owner withdrew first never goes out. One lock decides, so a request is either withdrawn or sent, never both.
    public final class Dispatch: Sendable, Equatable {
        private enum State { case idle, sending, sent, withdrawn }
        private typealias Waiter = @Sendable (Bool) -> Void
        private struct Launch {
            var state = State.idle
            var withdrawRequested = false
            var waiters: [Waiter] = []
        }
        private let launch = OSAllocatedUnfairLock(initialState: Launch())
        private let onSent: @Sendable () -> Void
        public init(onSent: @escaping @Sendable () -> Void = {}) { self.onSent = onSent }
        public var wasSent: Bool { launch.withLock { $0.state == .sent } }
        public var wasWithdrawn: Bool { launch.withLock { $0.state == .withdrawn } }
        public var isWithdrawRequested: Bool { launch.withLock { $0.state == .withdrawn || $0.withdrawRequested } }
        /// Claims the request right before it goes out. False when its owner withdrew it: nothing may be sent.
        public func beginSend() -> Bool {
            launch.withLock { launch in
                if launch.state == .withdrawn { return false }
                if launch.state == .idle { launch.state = .sending }
                return true
            }
        }
        /// The request couldn't start (its process didn't spawn), so nothing went out (r25 E3): it isn't sent, isn't charged,
        /// and its owner can still withdraw it.
        public func failedToStart() {
            let waiters: [Waiter] = launch.withLock { launch in
                guard launch.state == .sending else { return [] }
                launch.state = launch.withdrawRequested ? .withdrawn : .idle
                defer { launch.waiters = [] }
                return launch.waiters
            }
            for waiter in waiters { waiter(true) }
        }
        /// Withdraws a request that hasn't started going out. False once it has: it may have been charged.
        public func withdraw() -> Bool {
            launch.withLock { launch in
                guard launch.state == .idle else { return false }
                launch.state = .withdrawn
                return true
            }
        }
        public func requestWithdraw(_ onSettled: @escaping @Sendable (Bool) -> Void) {
            let withdrawn: Bool? = launch.withLock { launch in
                if launch.state == .sending {
                    launch.withdrawRequested = true
                    launch.waiters.append(onSettled)
                    return nil
                }
                if launch.state == .idle { launch.state = .withdrawn }
                return launch.state == .withdrawn
            }
            if let withdrawn { onSettled(withdrawn) }
        }
        public func settleForLeave() async -> Bool {
            await withCheckedContinuation { continuation in
                requestWithdraw { continuation.resume(returning: $0) }
            }
        }
        /// The request went out. Returns false, and tells no one, when it had been withdrawn.
        @discardableResult public func markSent() -> Bool {
            let waiters: [Waiter]? = launch.withLock { launch in
                switch launch.state {
                case .withdrawn, .sent: return nil
                case .idle, .sending:
                    launch.state = .sent
                    defer { launch.waiters = [] }
                    return launch.waiters
                }
            }
            guard let waiters else { return wasSent }
            onSent()
            for waiter in waiters { waiter(false) }
            return true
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
        /// For a learning: the SHA-256 of the recipe this request quotes (`SkillPassages.hash`).
        public internal(set) var recipe: String?
        let connector: any LLMConnector
        let model: String
        let request: LLMRequest
        /// The binding this request sends to (#112): its source turn's connector and model on the path it goes through.
        /// Key approval is checked for this binding, never the one the chat shows; nil when none matches, so it asks.
        public internal(set) var binding: AgentChatBinding?

        public var connectorID: ConnectorID { connector.id }

        /// Sends a priced request only when `session` approved this request's own binding (#112).
        @MainActor
        public func send(approved: Bool, approvedIn session: AgentChatSession?, dispatch: Dispatch? = nil) async throws -> String {
            try await send(approved: approved, keyApproved: keyApproved(in: session), dispatch: dispatch)
        }

        /// A `learn-into-skill-v1` reply, sent only when `session` approved this request's own binding (#112).
        @MainActor
        public func sendEdit(approved: Bool, approvedIn session: AgentChatSession?, dispatch: Dispatch? = nil) async throws -> JSONValue {
            try await sendEdit(approved: approved, keyApproved: keyApproved(in: session), dispatch: dispatch)
        }

        /// Whether `session` approved the binding this request really sends to.
        @MainActor
        public func keyApproved(in session: AgentChatSession?) -> Bool {
            guard let binding, let session else { return false }
            return session.isApproved(binding)
        }

        func send(approved: Bool, keyApproved: Bool = false, dispatch: Dispatch? = nil) async throws -> String {
            let output = try await complete(approved: approved, keyApproved: keyApproved, dispatch: dispatch)
            guard let markdown = output?[ai: "markdown"].aiString, SkillLibrary.draftName(markdown) != nil else {
                throw SkillEditorStore.EditError(message: "This skill has an invalid header.")
            }
            return markdown
        }

        /// A `learn-into-skill-v1` reply, unvalidated: `LearningsStore.approve` applies it or records why it couldn't.
        func sendEdit(approved: Bool, keyApproved: Bool = false, dispatch: Dispatch? = nil) async throws -> JSONValue {
            guard let output = try await complete(approved: approved, keyApproved: keyApproved, dispatch: dispatch), output.aiObject != nil else {
                throw SkillEditorStore.EditError(message: SkillPassages.Failure.invalid.reason)
            }
            return output
        }

        private func complete(approved: Bool, keyApproved: Bool, dispatch: Dispatch?) async throws -> JSONValue? {
            if maximumUSD != nil && !approved { throw SkillEditorStore.EditError(message: "Confirm the price before drafting this skill.") }
            if maximumUSD != nil && !keyApproved { throw SkillEditorStore.EditError(message: AgentSkillDraft.keyApprovalReason) }
            var request = request
            request.agentChatKeyApproved = keyApproved && maximumUSD != nil
            if connector.id == .claudeCode { request.claudeBudgetUSD = maximumUSD }
            // Every request reports when it goes out, so a failure after that can be told from one before it.
            request.skillDraftDispatch = dispatch
            let response: RawCompletion
            do {
                response = try await connector.send(request, model: model)
            } catch LLMError.cliTooOld where request.claudeBudgetUSD != nil {
                throw SkillEditorStore.EditError(message: "Update Claude Code to set a budget for this request.")
            }
            guard response.stop == .complete else { throw SkillEditorStore.EditError(message: "The connector did not finish writing the skill.") }
            return response.object ?? response.text.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        }
    }

    public static let keyApprovalReason = "Approve this key for the thread to draft a skill."

    public static func canDraft(_ turn: AgentTurn) -> Bool {
        turn.kind == .agent && turn.completedAt != nil && ![.running, .failed, .stopped].contains(turn.state)
    }

    /// `binding` is the one the request goes through (#112); it is kept only when it names this turn's connector and model.
    public static func prepare(_ turn: AgentTurn, shared: SharedResources, connector: any LLMConnector,
                               binding: AgentChatBinding? = nil) async throws -> Prepared {
        guard canDraft(turn) else { throw SkillEditorStore.EditError(message: "Wait until the turn finishes.") }
        let evidence = JSONValue.object([
            "request": .string(turn.request.text), "summary": .string(turn.summary),
            "changes": .array(turn.changes.map { .string($0.label) }),
        ])
        return try await prepare(evidence, prompt: "save-as-skill", tag: "save-as-skill-v1", tooLong: "This turn is too long to save as a skill.",
                                 wire: turn.connector, model: turn.model, shared: shared, connector: connector, binding: binding)
    }

    /// Approve for a learning (#113): one skill-edit request with the recipe and the rule, on the connector and model
    /// of the turn that offered it, priced and capped exactly as Save as skill.
    public static func prepareLearning(_ learning: Learning, skills: SkillEditorStore, shared: SharedResources,
                                       connector: any LLMConnector, binding: AgentChatBinding? = nil) async throws -> Prepared {
        guard let recipe = skills.library().entries.first(where: { $0.name == learning.skill })?.markdown else {
            throw SkillEditorStore.EditError(message: "This skill is no longer in your library.")
        }
        let evidence = JSONValue.object(["recipe": .string(recipe), "rule": .string(learning.rule)])
        var prepared = try await prepare(evidence, prompt: "learn-into-skill", tag: "learn-into-skill-v1", tooLong: "This skill is too long to edit here.",
                                         wire: learning.connector, model: learning.model, shared: shared, connector: connector, binding: binding)
        prepared.recipe = SkillPassages.hash(recipe)
        return prepared
    }

    private static func prepare(_ evidenceValue: JSONValue, prompt name: String, tag: String, tooLong: String, wire: String, model: String,
                                shared: SharedResources, connector: any LLMConnector, binding: AgentChatBinding?) async throws -> Prepared {
        let binding = binding.flatMap { $0.connectorID == connector.id && $0.model == model ? $0 : nil }
        guard connector.id.rawValue == wire, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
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
        let prompt = try JSONDecoder().decode(Prompt.self, from: Data(contentsOf: shared.root.appending(path: "prompts/\(name).json")))
        let evidence = try JSONEncoder().encode(evidenceValue)
        guard evidence.count <= prompt.maxEvidenceBytes else { throw SkillEditorStore.EditError(message: tooLong) }
        var request = LLMRequest(feature: .agentChat, system: prompt.system, instruction: String(decoding: evidence, as: UTF8.self),
                                 schemaName: prompt.schemaName, schema: prompt.schema, maxOutputTokens: prompt.maxOutputTokens,
                                 effort: .low, timeout: .seconds(prompt.timeoutSeconds), tag: tag)
        request.exactSingleSend = true
        guard usesKey else { return Prepared(maximumUSD: nil, connector: connector, model: model, request: request, binding: binding) }
        let priced: ConnectorID = connector.id == .claudeCode ? .anthropic : connector.id
        let prices = try ClipAutopilotImagePrices(shared: shared)
        guard let rate = prices.usd(tokens: 1_000_000, connector: priced, model: model) else {
            throw SkillEditorStore.EditError(message: "VoxClip can't price this request against the video’s cap.")
        }
        let input = evidence.count + prompt.system.utf8.count + (try JSONEncoder().encode(prompt.schema).count) + 2048
        var estimate = (Decimal(input) * 5 / 4 + Decimal(request.maxOutputTokens) * 10) * rate / 1_000_000
        var maximum = Decimal()
        NSDecimalRound(&maximum, &estimate, 2, .up)
        return Prepared(maximumUSD: maximum, connector: connector, model: model, request: request, binding: binding)
    }
}
