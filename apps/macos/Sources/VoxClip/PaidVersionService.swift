import Foundation
import Observation
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class PaidVersionService {
    struct Action {
        let title: String
        let reason: String?
        var topUp: Decimal?
    }

    private unowned let chat: AgentChatViewModel
    private(set) var generatingOfferID: String?
    var voice: VoiceTakeService
    var music: MusicBedService?
    var prerequisites: (AgentTurn.Offer) -> String?

    init(chat: AgentChatViewModel) {
        self.chat = chat
        voice = .live(editor: chat.editor)
        music = .live(editor: chat.editor)
        prerequisites = { [weak chat] offer in
            guard let chat else { return "This project can't be edited." }
            if offer.kind == .revoice {
                guard chat.editor.app.voiceLabRewriteEnabled else { return VoiceTakeServiceError.voiceLabDisabled.errorDescription }
                guard chat.hasMusicKey == true else { return VoiceTakeServiceError.missingKey.errorDescription }
                guard chat.editor.app.bool("voiceLab.providerConsent.elevenlabs") else { return "Allow ElevenLabs in Voice Lab before generating a take." }
                guard chat.paidVersions.voice.hasVerifiedVoice(chat.editor.project) == true else {
                    return VoiceTakeServiceError.noVerifiedVoice.errorDescription
                }
            } else if chat.hasMusicKey != true { return MusicBedServiceError.missingKey.errorDescription }
            return nil
        }
    }

    private func offer(_ id: String) -> AgentTurn.Offer? {
        chat.turns.lazy.compactMap { $0.offers.first { $0.id == id } }.first
    }

    func suffix(for alternate: AgentChange.Alternate) -> String? {
        guard let id = alternate.offerId, let item = offer(id) else { return nil }
        return alternate.hasBoundPatch ? "Ready" : price(item)
    }

    private func price(_ offer: AgentTurn.Offer) -> String {
        (offer.kind == .revoice ? "about $" : "$") + offer.quoteUSD
    }

    func action(for id: String) -> Action? {
        guard let row = chat.reviewRows.first(where: { $0.change.alternates?.contains { $0.offerId == id && !$0.hasBoundPatch } == true }),
              let item = offer(id), item.kind == .revoice || item.kind == .generateMusic else { return nil }
        if generatingOfferID == id { return Action(title: "Generating…", reason: "") }
        let editor = chat.editor
        var reason = chat.publishReason(to: "generate this version", over: row.cursor)
        if !editor.capabilities.edit { reason = "This project can't be edited." }
        if generatingOfferID != nil { reason = "Wait for the other version to finish." }
        if item.state == .bought {
            let isVoice = item.kind == .revoice
            let available = item.assetId.map { asset in
                isVoice ? voice.hasRecoverableAsset(asset, editor.project) :
                    MusicBedService.hasStoredTrack(assetID: asset, projectID: editor.project.id, dataRoot: editor.app.locations.root)
            } ?? false
            return Action(title: isVoice ? "Place paid take" : "Place paid track",
                          reason: reason ?? (available ? nil : "Already paid. The saved audio isn't available to place."))
        }
        let title = "Generate to hear · " + price(item)
        if item.state != .offered { reason = AgentTurns.withdrawnTake }
        if item.kind == .generateMusic && music == nil { reason = MusicBedServiceError.pricingUnavailable.errorDescription }
        if let reason = reason ?? chat.receiptRoomReason ?? prerequisites(item) { return Action(title: title, reason: reason) }
        if let extra = chat.topUp(for: item), let left = chat.capLeft, let cap = chat.spendCap {
            return Action(title: title, reason: "\(EditorModel.makeItDollars(left)) is left of this video's \(EditorModel.makeItDollars(cap)) cap.", topUp: extra)
        }
        return Action(title: title, reason: nil)
    }

    func generateVersion(offerID id: String, topUp: Decimal? = nil) async {
        guard generatingOfferID == nil, let action = action(for: id), action.topUp == topUp,
              action.reason == nil || topUp != nil else { return }
        let chat = chat
        let editor = chat.editor
        generatingOfferID = id
        defer { generatingOfferID = nil; chat.authorizeVersion(id, extra: nil) }
        do {
            let target = try AgentTurns.alternateBasis(editor.project, offerId: id)
            let item = target.offer
            let basis = target.basis
            guard let clip = item.target, let brief = item.brief else { throw AgentTurns.Refusal.unavailable(AgentTurns.withdrawnTake) }
            let placed: Project
            if item.state == .bought, let asset = item.assetId {
                if item.kind == .revoice { placed = try await voice.recover(asset, basis).placed }
                else {
                    placed = try await MusicBedService.placeStoredTrack(assetID: asset, in: basis, clipID: clip,
                                                                       musicShape: item.musicShape, dataRoot: editor.app.locations.root).placed
                }
            } else {
                chat.authorizeVersion(id, extra: topUp)
                guard item.state == .offered, let maximum = Decimal(string: item.quoteUSD, locale: Locale(identifier: "en_US_POSIX")),
                      let purchase = chat.reservePurchase(id, amount: maximum) else {
                    throw AgentTurns.Refusal.unavailable(chat.openOfferReason ?? "Check this video's spending cap.")
                }
                defer { purchase.release() }
                var receipt: AgentTurn.Event?
                var total: Decimal = 0
                let charge: @MainActor (Decimal) -> Void = { amount in
                    guard editor.project.id == basis.id else { return }
                    let extra = purchase.capture(amount)
                    total += amount
                    if let previous = receipt {
                        var project = editor.project
                        guard var thread = project.agentThread, let turn = thread.turns.firstIndex(where: { $0.id == target.turnId }),
                              let index = thread.turns[turn].events.lastIndex(of: previous) else { return }
                        thread.turns[turn].events[index].undoName = "$" + NSDecimalNumber(decimal: total).stringValue
                        receipt = thread.turns[turn].events[index]
                        project.agentThread = thread
                        chat.saveVersion(project, name: "Record chat purchase")
                    } else {
                        chat.recordPurchase(offerID: id, assetID: nil, title: item.label, usd: total, usedExtra: extra)
                        receipt = chat.turns.first { $0.id == target.turnId }?.events.last { $0.kind == .bought && $0.target == item.label }
                    }
                }
                let persist: @MainActor (String) -> Void = { asset in
                    guard receipt != nil, editor.project.id == basis.id else { return }
                    chat.attachPurchase(offerID: id, assetID: asset)
                }
                if item.kind == .revoice {
                    let envelope = AudioEnvelope(sampleRate: Double(basis.media.source.audio?.sampleRate ?? 48_000), levels: editor.waveform?.fine ?? [])
                    placed = try await voice.generateInline(basis: basis, clipID: clip, wordIDs: item.words ?? [], replacementText: brief,
                                                            envelope: envelope, approvedMaxUSD: maximum, onAcceptedCharge: charge, onPersistedAsset: persist).placed
                } else if let music {
                    placed = try await music.generateInline(basis: basis, clipID: clip, brief: brief, musicShape: item.musicShape,
                                                            approvedMaxUSD: maximum, onAcceptedCharge: charge, onPersistedAsset: persist).placed
                } else { throw MusicBedServiceError.pricingUnavailable }
            }
            try Task.checkCancellation()
            let cursor = ProposalCursor(turnID: target.turnId, changeID: target.changeId)
            let publishing = chat.publishReason(to: "place this version", over: cursor) != nil
            guard editor.project.id == basis.id, editor.capabilities.edit else { throw AgentTurns.Refusal.unavailable("This project can't be edited.") }
            let bound = try AgentTurns.bindAlternateByOffer(editor.project, basis: basis, placed: placed, offerId: id,
                                                            publishingTurnID: publishing ? target.turnId : nil, pinned: chat.pinnedTurnIDs)
            guard chat.saveVersion(bound, name: "Place paid version"), let row = chat.openChange,
                  row.cursor == cursor, let active = chat.activeAlternate(for: row), active.offerId == id, active.hasBoundPatch else { return }
            if editor.changePreviewReason(for: cursor) == nil {
                editor.playChangePreview(cursor, change: row.change, alternateID: active.id, forceAfter: true)
            }
            editor.announce("Version \(active.id) is ready.")
        } catch VoiceTakeServiceError.priceChanged(let amount), MusicBedServiceError.priceChanged(let amount) {
            var project = editor.project
            guard var thread = project.agentThread, let turn = thread.turns.firstIndex(where: { $0.offers.contains { $0.id == id } }),
                  let index = thread.turns[turn].offers.firstIndex(where: { $0.id == id && $0.state == .offered }) else { return }
            let price = EditorModel.makeItDollars(amount)
            thread.turns[turn].offers[index].quoteUSD = String(price.dropFirst())
            project.agentThread = thread
            chat.saveVersion(project, name: "Update version price")
            chat.postNotice("Price updated to \(price). Click Generate to hear again.")
        } catch is CancellationError { return }
        catch AgentTurns.Refusal.unavailable(let reason) { chat.postNotice(reason) }
        catch let error as VoiceTakeServiceError { chat.postNotice(error.localizedDescription) }
        catch let error as MusicBedServiceError { chat.postNotice(error.localizedDescription) }
        catch { chat.postNotice("Couldn't place this version. Any paid audio is kept.") }
    }
}
