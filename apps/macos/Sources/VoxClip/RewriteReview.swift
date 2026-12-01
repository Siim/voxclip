import Foundation
import VoxClipCore

struct RewriteHunkReview: Sendable {
    let hunk: VoiceLabDiffHunk
    let window: VoiceLabWindow?
    let patchText: String?
    let meter: VoiceLabFitMeterResult?
    let refusal: String?
    var timing: VoiceLabPhraseTiming? = nil
}
/// A proposal's voice review (impl-plan V13): the patch budget over its changes, each voice change placed in the take
/// with its fit, and their summary. Free changes need no review. Placing a change reads the whole take, so a run and an
/// edit outside the scope build it off the main actor (impl-plan §3.1).
struct RewriteReview: Sendable {
    /// What a review reads: the session's take, project, render scope, envelope and prices, as one value.
    struct Inputs: Sendable {
        let transcript: [TimedWord]
        let project: Project
        let scope: VoiceLabOutputScope
        let envelope: AudioEnvelope?
        let prices: VoiceLabPriceCatalog?
        let synthesisModel: String?
        /// The chosen voice's calibration across projects (ADR-R43), if it has one.
        var voiceCalibration: VoiceLabVoiceCalibration? = nil
        /// The ratios an estimate's multiplier reads: the voice's calibration, then this project's own samples.
        var rateSamples: [VoiceLabRateSample] {
            VoiceLabRateCalibration.samples(project: project, model: synthesisModel ?? "", voice: voiceCalibration)
        }
    }
    let hunks: [VoiceLabDiffHunk]
    let budget: VoiceLabPatchBudgetResult
    let voiceHunks: [RewriteHunkReview]
    let summary: VoiceLabDiffSummaryResult?

    /// Takes are made from each voice change's window and patch text, so takes made for `other` fit this review too.
    func makesTheSameTakes(as other: RewriteReview, including ordinals: [Int]? = nil) -> Bool {
        func selected(_ review: RewriteReview) -> [RewriteHunkReview?] {
            guard let ordinals else { return review.voiceHunks.map(Optional.some) }
            let voiceOrdinals = review.hunks.enumerated().compactMap { index, hunk in hunk.kind == .voice ? index + 1 : nil }
            let byOrdinal = Dictionary(uniqueKeysWithValues: zip(voiceOrdinals, review.voiceHunks))
            return ordinals.map { byOrdinal[$0] }
        }
        return selected(self).elementsEqual(selected(other)) { before, after in
            before?.window == after?.window && before?.patchText == after?.patchText && before?.hunk.audioTags == after?.hunk.audioTags
        }
    }

    static func build(_ hunks: [VoiceLabDiffHunk], _ inputs: Inputs) throws -> RewriteReview {
        let budget = VoiceLabPatchBudget.evaluate(hunks: hunks, transcript: inputs.transcript)
        let voice = hunks.filter { (hunk: VoiceLabDiffHunk) -> Bool in hunk.kind == .voice }
        let texts = Dictionary(inputs.transcript.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        var reviews: [RewriteHunkReview] = []
        var requestTexts: [String?] = []
        for hunk in voice {
            do {
                guard let envelope = inputs.envelope else { throw RewriteSessionError.noSourceAudio }
                guard let first = hunk.sourceWordIds.first, let last = hunk.sourceWordIds.last else { throw VoiceLabGeometryError.insertionUnsupported }
                let window = try VoiceLabWindowPlanner.place(project: inputs.project, scope: inputs.scope, envelope: envelope, firstWordId: first, lastWordId: last)
                let silence = try VoiceLabWindowPlanner.lendableSilence(project: inputs.project, scope: inputs.scope, window: window)
                let newWords: String = hunk.newTokens.joined(separator: " ")
                let patchWords: [String] = window.leftBridgeWordIds.map { texts[$0] ?? "" } + [newWords] + window.rightBridgeWordIds.map { texts[$0] ?? "" }
                let patch: String = patchWords.joined(separator: " ")
                let annotations = VoiceLabAudioTags.shifted(hunk.audioTags,
                    by: window.leftBridgeWordIds.compactMap { texts[$0] }.flatMap { EditingPrimitives.splitWords($0) }.count)
                let rate = try VoiceLabLengthBudget.rate(transcript: inputs.transcript).charactersPerSecond
                let meter = try VoiceLabFitMeter.measure(text: patch, window: window, incomingSilence: silence.incoming,
                    outgoingSilence: silence.outgoing, rate: rate, newWords: newWords, multipleHunks: voice.count > 1,
                    durationAllowance: VoiceLabAudioTags.allowance(annotations, text: patch, modelID: inputs.synthesisModel ?? ""))
                let spoken = timingTranscript(inputs)
                let speakingRate = try VoiceLabPhraseTiming.speakingRate(transcript: spoken)
                let timing = try VoiceLabPaceMatching.measure(text: patch, rate: speakingRate, window: window,
                    incomingSilence: silence.incoming, outgoingSilence: silence.outgoing,
                    sourceSampleRate: inputs.project.media.source.audio?.sampleRate ?? 48_000,
                    supportsPace: inputs.synthesisModel != "eleven_v4", hardJoinSmoothing: true,
                    audioTags: VoiceLabAudioTags.shifted(hunk.audioTags, by: window.leftBridgeWordIds.compactMap { texts[$0] }.flatMap { EditingPrimitives.splitWords($0) }.count),
                    modelID: inputs.synthesisModel ?? "", sourceItems: spoken, sourceEnvelope: inputs.envelope,
                    rateMultiplier: VoiceLabWordingFit.multiplier(inputs.rateSamples))
                reviews.append(RewriteHunkReview(hunk: hunk, window: window, patchText: patch, meter: meter, refusal: nil, timing: timing))
                requestTexts.append(VoiceLabAudioTags.requestText(words: patch, tags: annotations, modelID: inputs.synthesisModel ?? ""))
            } catch {
                reviews.append(RewriteHunkReview(hunk: hunk, window: nil, patchText: nil, meter: nil, refusal: RewriteSession.refusal(error)))
                requestTexts.append(nil)
            }
        }
        let complete: Bool = reviews.allSatisfy { $0.meter != nil }
        let summary = complete ? try VoiceLabDiffSummary.make(hunks: hunks, meters: reviews.compactMap(\.meter),
            catalog: inputs.prices, model: inputs.synthesisModel, patchTexts: requestTexts) : nil
        return RewriteReview(hunks: hunks, budget: budget, voiceHunks: reviews, summary: summary)
    }

    static func timingTranscript(_ inputs: Inputs) -> [TimedWord] {
        let cut = Set(inputs.project.edits.cutWordIds)
        guard case .clip(let id) = inputs.scope,
              let clip = inputs.project.edits.clips.first(where: { $0.id == id }),
              let first = inputs.transcript.firstIndex(where: { $0.id == clip.startWordId }),
              let last = inputs.transcript.firstIndex(where: { $0.id == clip.endWordId }), first <= last else {
            return inputs.transcript.filter { !cut.contains($0.id) }
        }
        return inputs.transcript[first...last].filter { !cut.contains($0.id) }
    }
}
