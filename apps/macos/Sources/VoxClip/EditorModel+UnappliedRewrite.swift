import Foundation
import VoxClipCore

struct UnappliedRewriteNotice: Identifiable {
    let id: String
    let scope: RewriteScope
    let tabClipID: String?
    let text: String
    let bringBack: PanelAction
    let discard: PanelAction
}

extension EditorModel {
    var activeClipUnappliedRewrite: UnappliedRewriteNotice? {
        guard let id = project.edits.activeClipId else { return nil }
        return unappliedRewriteNotices.first { $0.scope == .clip(id) }
    }

    var unappliedRewriteNotices: [UnappliedRewriteNotice] {
        let openKey = openRewrite.flatMap { $0.isOpen ? $0.restoringDraftScope ?? $0.savedProposalScope : nil }
        let projectID = project.id
        return savedRewriteDraftScopes.compactMap { key in
            guard key != openKey, let (scope, tabClipID, label) = unappliedRewriteScope(key) else { return nil }
            return UnappliedRewriteNotice(id: key, scope: scope, tabClipID: tabClipID, text: "Claude's rewrite of \(label) wasn't applied.",
                bringBack: PanelAction(id: "bringBack", title: "Bring back") { [weak self] in
                    guard let self, project.id == projectID, unappliedRewriteNotices.contains(where: { $0.id == key }),
                          capabilities.edit, setScope(tabClipID) else { return }
                    runRewrite(scope: scope, instruction: "", restoringDraft: key)
                }, discard: PanelAction(id: "discard", title: "Discard") { [weak self] in
                    guard let self, project.id == projectID, unappliedRewriteNotices.contains(where: { $0.id == key }) else { return }
                    let recoveryURL = RewriteSavedProposalStore.url(paidRoot: rewritePaidRoot, projectId: projectID, scope: key)
                    if let recoveryURL, var recovery = RewriteSavedProposalStore.load(recoveryURL) {
                        recovery.changes = []
                        recovery.kept = []
                        recovery.pricedAnyway = []
                        do {
                            try RewriteSavedProposalStore.write(RewriteSavedProposalStore.encode(recovery), to: recoveryURL)
                        } catch {
                            Task { [log = app.log] in await log.write(LogEntry(level: .warn, category: "voice-lab", message: "rewrite draft discard failed")) }
                            return
                        }
                    }
                    RewriteSavedProposalStore.forgetDraft(paidRoot: rewritePaidRoot, projectId: projectID, scope: key)
                    refreshSavedRewriteDrafts()
                })
        }
    }

    private func unappliedRewriteScope(_ key: String) -> (RewriteScope, String?, String)? {
        if key == "full" { return (.fullTake, nil, "the full take") }
        if key.hasPrefix("clip:") {
            let clipID = String(key.dropFirst("clip:".count))
            guard let number = clipNumber(clipID) else { return nil }
            return (.clip(clipID), clipID, "clip \(number)")
        }
        guard key.hasPrefix("selection:") else { return nil }
        let fields = key.dropFirst("selection:".count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        let bounds = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let lower = Int(bounds[0]), let upper = Int(bounds[1]),
              lower >= 0, upper >= lower, upper < words.count else { return nil }
        let clipID = fields[1].isEmpty ? nil : String(fields[1])
        if let clipID, clipNumber(clipID) == nil { return nil }
        return (.selection(lower...upper), clipID, "these words")
    }

    var rewritePaidRoot: URL { app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true) }

    func refreshSavedRewriteDrafts() {
        let keys = RewriteSavedProposalStore.draftScopes(paidRoot: rewritePaidRoot, projectId: project.id)
        if savedRewriteDraftScopes != keys { savedRewriteDraftScopes = keys }
        announcedRewriteDraftScopes.formIntersection(keys)
        if let openRewrite, openRewrite.isOpen { announcedRewriteDraftScopes.remove(openRewrite.restoringDraftScope ?? openRewrite.savedProposalScope) }
    }

    func announceUnappliedRewrite(_ notice: UnappliedRewriteNotice) {
        if announcedRewriteDraftScopes.insert(notice.id).inserted { announce(notice.text) }
    }

    func bringBackRewriteMenuItem(for scope: RewriteScope) -> PanelAction? {
        guard case .clip = scope, let notice = unappliedRewriteNotices.first(where: { $0.scope == scope }) else { return nil }
        return PanelAction(id: "bringBackRewrite", title: "Bring back Claude's last rewrite (not applied)", perform: notice.bringBack.perform)
    }
}
