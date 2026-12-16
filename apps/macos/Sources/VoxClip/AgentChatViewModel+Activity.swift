import Foundation
import VoxClipCore

extension AgentChatViewModel {
    struct WorkingHeader {
        let title: String?
        let spokenLabel: String?
        let step: String?
        let thought: String?
        let agentCount: String?
        let workers: [WorkerRow]
        let animates: Bool
    }

    struct WorkerRow: Identifiable {
        let id: String
        let label: String
        let state: String
        let elapsed: String
        let spokenLabel: String
        let announcement: String
    }

    struct WorkingTurnRow: Identifiable, Equatable {
        let id: String
        let requestID: String
        let scopeLabel: String
        let label: String
        let stopping: Bool
        let spokenLabel: String
    }

    struct QueuedBubble: Identifiable, Equatable {
        let id: String
        let text: String
        let scopeLabel: String
        let statusLabel: String
        let workingRowLabel: String
        let skillName: String?
        let styleKitName: String?
    }

    func scopeLabel(_ scope: AgentChatScope) -> String {
        if case .clip(let id) = scope, let number = editor.clipNumber(id) {
            return "Clip \(number)"
        }
        return "All"
    }

    /// Where a scope sits in the clip tabs: whole-project work first, then Clip 1, Clip 2…; a clip without a tab last.
    func clipTabRank(_ scope: AgentChatScope) -> Int {
        guard case .clip(let id) = scope else { return 0 }
        return editor.clipNumber(id) ?? .max
    }

    /// Rows in clip tab order, keeping their given order (start time or queue order) within a clip. This sorts the
    /// presentation only: scheduler admission and queue placement keep their own order.
    func inClipTabOrder<Row>(_ rows: [Row], scope: (Row) -> AgentChatScope) -> [Row] {
        rows.enumerated().map { (rank: clipTabRank(scope($0.element)), offset: $0.offset, row: $0.element) }
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.offset < $1.offset }
            .map(\.row)
    }

    var workingRows: [WorkingTurnRow] {
        let turns = activity.runningTurns.enumerated().sorted { $0.element.startedAt != $1.element.startedAt
            ? $0.element.startedAt < $1.element.startedAt : $0.offset < $1.offset }.map(\.element)
        return inClipTabOrder(turns, scope: \.scope).map { turn in
            let scope = scopeLabel(turn.scope)
            let progress = turn.progress.trimmingCharacters(in: .whitespacesAndNewlines)
            let step = turn.activeStep.map { label(for: $0) }
            let text = step ?? (!progress.isEmpty ? progress : (!turn.requestText.isEmpty ? turn.requestText : "Working…"))
            let spoken = turn.stopping ? "\(scope), stopping" : "\(scope), \(text)"
            return WorkingTurnRow(id: turn.id, requestID: turn.requestID, scopeLabel: scope, label: text,
                                  stopping: turn.stopping, spokenLabel: spoken)
        }
    }

    var queuedBubbles: [QueuedBubble] {
        if !hasLiveSession {
            let project = editor.project, clipID = editor.renderedActiveClipID
            return inClipTabOrder(persistedQueuedTurns) {
                AgentChatScope.resolve(request: $0.request, in: project, defaultClipID: clipID)
            }.map { turn in
                let scope = AgentChatScope.resolve(request: turn.request, in: project, defaultClipID: clipID)
                let scopeLabel = self.scopeLabel(scope)
                return QueuedBubble(id: turn.id, text: turn.request.text, scopeLabel: scopeLabel,
                                    statusLabel: "Queued",
                                    workingRowLabel: "Queued · \(scopeLabel)",
                                    skillName: turn.request.skill?.name,
                                    styleKitName: turn.request.styleKit?.mentionName)
            }
        }
        return inClipTabOrder(activity.queuedTurns, scope: \.scope).map { item in
            let scope = scopeLabel(item.scope)
            let statusLabel = switch item.placement {
            case .upNext: "Up next"
            case .queued: "Queued"
            }
            return QueuedBubble(id: item.id, text: item.request.text, scopeLabel: scope,
                                statusLabel: statusLabel,
                                workingRowLabel: "Queued · \(scope)",
                                skillName: item.request.skill?.name,
                                styleKitName: item.request.styleKit?.mentionName)
        }
    }

    /// One keyed activity list for Chat and Changes. A waiting request appears here once, never also as a thread bubble.
    /// A worker is not a row. Running and waiting rows share the request id, so promotion keeps that identity.
    struct ActivityItem: Identifiable, Equatable {
        enum Body: Equatable {
            case running(WorkingTurnRow)
            case waiting(QueuedBubble)
            case runOn(QueueRunOn)
        }

        let body: Body
        var id: String {
            switch body {
            case .running(let row): row.id
            case .waiting(let item): item.id
            case .runOn: "run-on"
            }
        }
    }

    var activityList: [ActivityItem] {
        var items = workingRows.map { ActivityItem(body: .running($0)) }
        if !queuedBubbles.isEmpty, let runOn = queueRunOn {
            items.append(ActivityItem(body: .runOn(runOn)))
        }
        items.append(contentsOf: queuedBubbles.map { ActivityItem(body: .waiting($0)) })
        return items
    }

    /// The saved queue's header and its one action (#112). After Not Now or reopening, the queue waits for the creator: the
    /// header names the agent it would run on now, and the action carries that agent's binding, so a change since is refused
    /// and the header shows the new one. With no agent to run on, the action reads Resume and waits with the composer's reason.
    struct QueueRunOn: Equatable {
        let header: String?
        let action: String
        let binding: String?
    }

    var queueRunOn: QueueRunOn? {
        guard needsResumeQueued, !queuedBubbles.isEmpty else { return nil }
        // It names the binding the chat shows: the pinned one while busy, Settings' choice while idle (#112).
        guard let binding = gateBinding, let provider = editor.app.providers.first(where: { $0.id == binding.connectorID.rawValue }) else {
            return .init(header: nil, action: "Resume", binding: nil)
        }
        return .init(header: "Waiting for you to run these on \(provider.shortName)", action: "Run on \(provider.shortName)",
                     binding: binding.key)
    }

    var openQuestions: [AgentChatActivity.OpenQuestion] { inClipTabOrder(activity.openQuestions, scope: \.scope) }

    var activeWorkerClipIDs: Set<String> {
        var ids = Set(activity.workers.lazy.filter { $0.endedAt == nil }.map(\.id))
        for turn in activity.runningTurns {
            if let clipID = turn.scope.clipID { ids.insert(clipID) }
        }
        return ids
    }
    var showsWorkingActivity: Bool { isRunning || !activeWorkerClipIDs.isEmpty || !queuedBubbles.isEmpty }

    func workingHeader(at time: Date, reduceMotion: Bool) -> WorkingHeader? {
        let activelyWorking = isRunning || !activeWorkerClipIDs.isEmpty
        let visibleWorkers = activity.workers.filter { $0.endedAt == nil || workerActivityTurnID == activity.turnID }
        guard activelyWorking || !visibleWorkers.isEmpty || !queuedBubbles.isEmpty else { return nil }
        let workers = visibleWorkers.map { workerRow($0, at: time) }
        let workerStart = activity.workers.map(\.startedAt).min() ?? time
        let elapsed = Self.seconds(isRunning && activity.startedAt != nil ? elapsedTime(at: time) : time.timeIntervalSince(workerStart))
        let thought = activity.thoughtSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkingHeader(title: activelyWorking ? "Working · \(Self.timerLabel(elapsed))" : nil,
                             spokenLabel: activelyWorking ? "Working, \(Self.spokenTime(elapsed))" : nil,
                             step: currentStepLabel, thought: thought.isEmpty ? nil : thought,
                             agentCount: workers.isEmpty ? nil : "\(workers.count) \(workers.count == 1 ? "agent" : "agents") in this turn",
                             workers: workers, animates: activelyWorking && !reduceMotion)
    }

    func workerRow(_ worker: AgentChatActivity.Worker, at time: Date) -> WorkerRow {
        let elapsed = Self.seconds((worker.endedAt ?? time).timeIntervalSince(worker.startedAt))
        let label = workerLabel(worker)
        let status: String
        var retry: Int?
        switch worker.state {
        case .planning: status = "Planning"
        case .checking: status = "Checking"
        case .applying: status = "Applying"
        case .done: status = "Done"
        case .failed: status = "Failed"
        case .waitingForRateLimit(let retryAt):
            status = "Waiting for Claude (rate limited)"
            retry = Self.seconds(retryAt.timeIntervalSince(time).rounded(.up))
        }
        let state = status + (retry.map { " · retry in \(Self.timerLabel($0))" } ?? "")
        let announcement = "\(label), \(status)"
        let spokenRetry = retry.map { ", retry in \(Self.spokenTime($0))" } ?? ""
        return WorkerRow(id: worker.id, label: label, state: state, elapsed: Self.timerLabel(elapsed),
                         spokenLabel: "\(announcement)\(spokenRetry), \(Self.spokenTime(elapsed))", announcement: announcement)
    }

    func stepPresentation(for turn: AgentTurn, compact: Bool) -> (visible: [AgentTurn.Step], folded: [AgentTurn.Step], foldedLabel: String?, spokenLabel: String?) {
        let display = compact && steps == .show ? .hideSuccessful : steps
        let finished = turn.completedAt != nil
        let folded = display == .hideSuccessful ? turn.steps.filter { finished || $0.ok } : []
        let visible = display == .show ? turn.steps : turn.steps.filter { !$0.ok && (display == .hide || !finished) }
        let elapsed = turn.completedAt.map { Self.seconds($0.timeIntervalSince(turn.createdAt)) } ?? folded.reduce(0) { $0 + $1.ms } / 1000
        guard !folded.isEmpty else { return (visible, folded, nil, nil) }
        return (visible, folded, Self.stepSummary(folded.count, seconds: elapsed), "\(Self.stepCount(folded.count)), \(Self.spokenTime(elapsed))")
    }

    static func stepSummary(_ count: Int, seconds: Int) -> String { "\(stepCount(count)) · \(timerLabel(seconds))" }
    private static func stepCount(_ count: Int) -> String { "\(count) \(count == 1 ? "step" : "steps")" }
    private static func seconds(_ duration: TimeInterval) -> Int { Int(max(0, duration)) }
    private static func timerLabel(_ seconds: Int) -> String { "\(seconds / 60):\(String(format: "%02d", seconds % 60))" }
    private static func spokenTime(_ seconds: Int) -> String {
        let minutes = seconds / 60, remainder = seconds % 60
        let secondsLabel = "\(remainder) \(remainder == 1 ? "second" : "seconds")"
        guard minutes > 0 else { return secondsLabel }
        let minutesLabel = "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
        return remainder == 0 ? minutesLabel : "\(minutesLabel), \(secondsLabel)"
    }
}
