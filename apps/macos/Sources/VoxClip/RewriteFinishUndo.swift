import Foundation
import VoxClipCore

@MainActor final class RewriteFinishUndo {
    enum Review { case text, takes, wholeClip }

    private let record: RewriteSavedProposal
    private let scope: RewriteScope
    private let tabClipID: String?
    private let retainedReview: RewriteSession?
    private let takeReview: (plan: ClipTakePlan, selections: [ClipTakePlan.FinishSelection])?
    private let transcript: TranscriptProposal?
    private let review: Review
    private weak var reopened: RewriteSession?
    private var reopenedRevision: Int?
    private var reopenedProposal: TranscriptProposal?
    private var reopenedTakeSelections: [ClipTakePlan.FinishSelection]?
    private var draftData: Data?
    private var finishedDraftData: Data?
    private(set) var isFinished: Bool

    init?(_ session: RewriteSession, review: Review, isFinished: Bool = true) {
        guard session.editor.undoManager != nil, let record = session.finishProposalSnapshot() else { return nil }
        self.record = record
        scope = session.rewriteScope
        tabClipID = session.project.edits.activeClipId
        self.review = review
        self.isFinished = isFinished
        retainedReview = review == .text ? nil : session
        takeReview = review == .takes ? session.takePlan.map { ($0, $0.finishSelections) } : nil
        transcript = session.ownProposal
    }

    func captureFinishedDraft(from session: RewriteSession) {
        isFinished = true
        guard let url = session.draftProposalURL, let data = session.draftProposalData,
              (try? Data(contentsOf: url)) == data else { return }
        finishedDraftData = data
    }

    func prepareToRestore(in editor: EditorModel, project: Project) {
        guard isFinished, review == .takes, editor.project.id == record.projectId,
              let retainedReview, retainedReview.canResumeFinishedReview(on: project),
              let session = editor.openRewrite, session.savedProposalScope == record.scope,
              session.takePlan.map({ $0.approvalID != nil && $0.phrases.allSatisfy(\.takes.isEmpty) }) ?? true,
              !session.hasPaidPatchWork, !session.isReasking, session.ownProposal?.threads.isEmpty == true,
              let finishedDraftData, session.draftProposalData == finishedDraftData,
              let url = draftURL(in: editor), (try? Data(contentsOf: url)) == finishedDraftData,
              let saved = RewriteSavedProposalStore.load(url), var current = session.finishProposalSnapshot() else { return }
        current.savedAt = saved.savedAt
        guard current == saved else { return }
        session.closeReappliedFinish(paid: false)
    }

    func restore(in editor: EditorModel) {
        guard isFinished, editor.project.id == record.projectId else { return }
        if review == .wholeClip, editor.openRewrite === retainedReview, retainedReview != nil { return }
        var draft = record
        draft.savedAt = Date()
        let url = draftURL(in: editor)
        draftData = nil
        reopened = nil
        reopenedTakeSelections = nil
        // A different draft that still loads is another version's: Undo stops there. One that no longer loads (damaged,
        // of another schema; a read leaves it now) stays as it is, and the review comes back in memory only.
        var keepsFile = false
        if let url, FileManager.default.fileExists(atPath: url.path),
           finishedDraftData == nil || (try? Data(contentsOf: url)) != finishedDraftData {
            guard RewriteSavedProposalStore.load(url) == nil else { return }
            keepsFile = true
        }
        if !keepsFile, let url, let data = try? RewriteSavedProposalStore.encode(draft) {
            do {
                try RewriteSavedProposalStore.write(data, to: url)
                draftData = data
            } catch {
                Task { [log = editor.app.log] in await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rewrite finish draft save failed")) }
            }
        }
        editor.refreshSavedRewriteDrafts()
        guard editor.openRewrite == nil, !editor.transcription.isRunning, editor.setScope(tabClipID) else { return }
        editor.cancelRewriteOpen()
        if let retainedReview, retainedReview.canResumeFinishedReview(on: editor.project) {
            if let takeReview, retainedReview.takePlan === takeReview.plan {
                takeReview.plan.restoreFinishSelections(takeReview.selections)
            }
            retainedReview.resumeFinishedReview(proposal: transcript, draftData: draftData)
            editor.openRewrite = retainedReview
            editor.revealRewritePanel()
        } else {
            editor.openRewriteSession(scope: scope, instruction: draft.instruction, restoringDraft: draft.scope, finish: draft)
            if review == .text, let transcript, var proposal = editor.openRewrite?.ownProposal {
                proposal.threads = transcript.threads
                editor.proposal = proposal
            }
        }
        guard let session = editor.openRewrite else { return }
        reopened = session
        reopenedRevision = session.revision
        reopenedProposal = session.ownProposal
        reopenedTakeSelections = session.takePlan?.finishSelections
        editor.announce("Rewrite is back on \(session.task.words.name). Nothing was sent.")
    }

    func reapply(in editor: EditorModel) {
        guard isFinished, editor.project.id == record.projectId else { return }
        if let session = editor.openRewrite, session.savedProposalScope == record.scope,
           session === reopened || (draftData != nil && session.draftProposalData == draftData) {
            guard isRestoredProposal(session) else { return }
            if session === retainedReview {
                session.forgetSavedProposal()
                editor.suspendFinishedReview(session)
            } else {
                session.closeReappliedFinish(paid: record.wholeClip != nil || record.patchTakes > 0)
            }
        }
        if let url = draftURL(in: editor), let draftData, (try? Data(contentsOf: url)) == draftData {
            if let finishedDraftData {
                do {
                    try RewriteSavedProposalStore.write(finishedDraftData, to: url)
                } catch {
                    Task { [log = editor.app.log] in await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rewrite finish draft save failed")) }
                }
            } else {
                RewriteSavedProposalStore.remove(url)
            }
        }
        editor.refreshSavedRewriteDrafts()
    }

    private func isRestoredProposal(_ session: RewriteSession) -> Bool {
        let takeSelections = session.takePlan?.finishSelections
        if session === reopened {
            let current = session.ownProposal
            return reopenedRevision == session.revision && reopenedProposal?.id == current?.id
                && reopenedProposal?.changes == current?.changes && reopenedProposal?.threads == current?.threads
                && reopenedTakeSelections == takeSelections
        }
        guard takeSelections == nil || reopenedTakeSelections == takeSelections,
              let draftData, session.draftProposalData == draftData, var current = session.finishProposalSnapshot() else { return false }
        current.savedAt = record.savedAt
        return current == record
    }

    private func draftURL(in editor: EditorModel) -> URL? {
        RewriteSavedProposalStore.url(paidRoot: editor.rewritePaidRoot, projectId: record.projectId, scope: record.scope, draft: true)
    }
}

extension EditorModel {
    func withRewriteFinish<Result>(_ finish: RewriteFinishUndo?, _ edit: () throws -> Result) rethrows -> Result {
        let previous = pendingRewriteFinish
        pendingRewriteFinish = finish
        defer { pendingRewriteFinish = previous }
        return try edit()
    }

    func suspendFinishedReview(_ session: RewriteSession) {
        guard openRewrite === session else { return }
        cancelRewriteOpen()
        session.suspendFinishedReview()
        openRewrite = nil
        transcriptRevision += 1
    }
}
