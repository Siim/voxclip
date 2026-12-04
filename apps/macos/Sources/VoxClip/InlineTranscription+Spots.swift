import AppKit
import AVFoundation
import CryptoKit
import VoxClipCore
import VoxClipMedia

extension InlineTranscription {
    private struct SpotChanged: Error {}

    var paidSpots: Bool { model.project.transcript?.engine.id == .elevenlabs }
    var canTranscribeSpots: Bool { mediaReady && model.capabilities.ai && !model.capabilities.exporting && !isRunning }

    func spotActionTitle(ids: Set<String>? = nil) -> String {
        "Transcribe these spots again · " + spotPriceLabel(estimatedCost: spotEstimate(spotTargets(ids: ids)))
    }

    private func spotEstimate(_ spots: [TranscriptionSpot]) -> Double? {
        guard paidSpots, let shared = model.app.shared, let catalog = try? VoiceLabPriceCatalog.load(shared: shared),
              let cost = try? VoiceLabPricing.estimate(operation: .elevenLabsSpeechToText, model: ElevenLabsScribe.modelID,
                                                        units: spots.reduce(0) { $0 + $1.end - $1.start }, catalog: catalog),
              let amount = cost.usd else { return nil }
        return NSDecimalNumber(decimal: amount).doubleValue
    }

    func retrySpots(ids: Set<String>? = nil) {
        let spots = spotTargets(ids: ids)
        guard canTranscribeSpots, !spots.isEmpty, let transcript = model.project.transcript else { return }
        let baseline = model.project
        let sources = [baseline.media.source] + baseline.media.additionalSources
        let paths = Dictionary(model.verifiedRecordingFiles.map { ($0.key, $0.url) } +
            [(baseline.media.source.contentKey, model.sourceURL)], uniquingKeysWith: { first, _ in first })
        guard spots.allSatisfy({ $0.sourceKey.flatMap { paths[$0] } != nil }) else {
            spotNotice = "Locate the original recording before transcribing its spots. No audio was sent."
            model.announce(spotNotice ?? "")
            return
        }
        let paid = paidSpots
        let quote = spotEstimate(spots)
        guard !paid || (quote != nil && model.window != nil) else {
            spotNotice = "Price unavailable. No audio was sent."
            return
        }
        model.showFindClips = false
        spotNotice = nil
        spotRunActive = true
        model.workTask = Task {
            defer { spotRunActive = false; model.workTask = nil }
            if paid {
                guard let window = model.window else { return }
                let prompt = NSAlert()
                prompt.messageText = "Transcribe these spots again?"
                prompt.informativeText = "Only these unclear spots and a little surrounding audio are sent to ElevenLabs. Estimated cost: \(spotPriceLabel(estimatedCost: quote))."
                prompt.addButton(withTitle: "Upload and Transcribe"); prompt.addButton(withTitle: "Cancel")
                guard await prompt.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
            }
            guard !Task.isCancelled, baseline == model.project, mediaReady else { return }
            model.progress = "Transcribing unclear spots…"
            defer { model.progress = nil }
            do {
                let plan = TranscriptionPlan(engine: transcript.engine.id, model: transcript.engine.modelId,
                    language: transcript.language.flatMap { $0 == "auto" || $0.isEmpty ? nil : .forced($0) } ?? .auto)
                let engine = await adapter(for: plan)
                try Task.checkCancellation()
                guard baseline == model.project, mediaReady else { return }
                let service = TranscriptionService(locations: model.app.locations)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: folder) }
                let day = Date()
                try await transcribeSpots(ids: Set(spots.map(\.id)), paidApproved: paid) { spot in
                    guard let key = spot.sourceKey, let source = sources.first(where: { $0.contentKey == key }),
                          let url = paths[key] else { throw CancellationError() }
                    let lease = await model.app.cacheKeys.lease(source.contentKey)
                    defer { lease.release() }
                    let audio = try await CacheStore(locations: model.app.locations).extractAudio(
                        sourceURL: url, contentKey: source.contentKey, durationSeconds: source.durationSeconds, using: AVAudioExtractor()) { _ in }
                    guard mediaReady, isCurrentSpot(spot) else { return [] }
                    let path = folder.appendingPathComponent("spot.wav")
                    defer { try? FileManager.default.removeItem(at: path) }
                    let (slice, offset) = try await Self.sliceAudio(audio.audio, spot: spot, output: path)
                    let input = "\(source.contentKey)-spot-\(offset)-\(slice.sampleCount)"
                    let cacheKey = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
                    let evidence = TranscriptionEvidence()
                    let request = TranscriptionRequest(plan: plan, audio: slice, contentKey: cacheKey)
                    let cost = quote.map { $0 * (spot.end - spot.start) / spots.reduce(0) { $0 + $1.end - $1.start } }
                    do {
                        let result = try await service.transcribeResult(request, using: engine, envelope: nil, evidence: evidence,
                            validate: { try await self.validateSpot(spot) })
                        if let cost, evidence.snapshot.uploadStarted, !evidence.snapshot.fromCache {
                            _ = await model.app.transcriptionSpend.record(cost, uncertain: false, at: day)
                        }
                        return result.transcript.words.map { word in
                            var sourceWord = word
                            sourceWord.start += offset; sourceWord.end += offset
                            sourceWord.rawStart = word.rawStart.map { $0 + offset }; sourceWord.rawEnd = word.rawEnd.map { $0 + offset }
                            return sourceWord
                        }
                    } catch {
                        if let cost, evidence.snapshot.uploadStarted, !evidence.snapshot.fromCache {
                            _ = await model.app.transcriptionSpend.record(cost, uncertain: true, at: day)
                        }
                        if error is SpotChanged { return [] }
                        throw error
                    }
                }
                model.announce(spotNotice ?? "")
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                spotNotice = await model.app.safeError(error, context: .transcribe)
                model.announce(spotNotice ?? "Couldn’t transcribe these spots. Your media and edits are safe.")
            }
        }
    }

    private func validateSpot(_ spot: TranscriptionSpot) throws {
        try Task.checkCancellation()
        guard mediaReady, isCurrentSpot(spot) else { throw SpotChanged() }
    }

    private nonisolated static func sliceAudio(_ audio: ExtractedAudio, spot: TranscriptionSpot, output: URL) async throws -> (ExtractedAudio, Double) {
        let input = try AVAudioFile(forReading: audio.wav16k)
        let format = input.processingFormat
        let rate = format.sampleRate
        let start = min(input.length, AVAudioFramePosition((spot.start * rate).rounded(.down)))
        let end = min(input.length, AVAudioFramePosition((spot.end * rate).rounded(.up)))
        guard end > start, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else {
            throw VoxClipError.transcriptionFailed("This spot has no audio.")
        }
        input.framePosition = start
        let writer = try AVAudioFile(forWriting: output, settings: input.fileFormat.settings,
                                     commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        while input.framePosition < end {
            try Task.checkCancellation()
            try input.read(into: buffer, frameCount: AVAudioFrameCount(min(end - input.framePosition, 16_000)))
            guard buffer.frameLength > 0 else { throw VoxClipError.transcriptionFailed("Couldn’t read this spot’s audio.") }
            try writer.write(from: buffer)
        }
        return (ExtractedAudio(wav16k: output, sampleCount: end - start, durationSeconds: Double(end - start) / rate,
                               audioTrackIndex: audio.audioTrackIndex), Double(start) / rate)
    }

    func spotPriceLabel(estimatedCost: Double?) -> String {
        guard paidSpots else { return "Free on this Mac" }
        return estimatedCost.map { $0 < 0.01 ? Self.money($0) : "≈ " + Self.money($0) } ?? "Price unavailable"
    }

    func spotTargets(ids: Set<String>? = nil) -> [TranscriptionSpot] {
        TranscriptionSpot.targets(in: model.project, ids: ids)
    }

    private func isCurrentSpot(_ spot: TranscriptionSpot) -> Bool {
        spotTargets(ids: [spot.id]).contains(where: spot.matchesMarker)
    }

    @discardableResult
    func transcribeSpots(ids: Set<String>?, paidApproved: Bool,
                         recognize: (TranscriptionSpot) async throws -> [TimedWord]) async throws -> Int {
        guard model.capabilities.edit, !paidSpots || paidApproved else { return 0 }
        let spots = spotTargets(ids: ids)
        guard !spots.isEmpty else { return 0 }
        var recovered: [String: [TimedWord]] = [:]
        for spot in spots {
            try Task.checkCancellation()
            guard model.capabilities.edit else { return 0 }
            guard isCurrentSpot(spot) else { continue }
            recovered[spot.id] = try await recognize(spot)
        }
        try Task.checkCancellation()
        guard model.capabilities.edit else { return 0 }
        let current = Dictionary(uniqueKeysWithValues: spotTargets(ids: ids).map { ($0.id, $0) })
        let unchanged = Set(spots.filter { spot in current[spot.id].map(spot.matchesMarker) == true }.map(\.id))
        let applicable = recovered.filter { unchanged.contains($0.key) }
        let merged = try TranscriptionSpot.merge(applicable, into: model.project)
        var count = 0
        if merged != model.project, model.replace(merged, name: "Transcribe these spots again") != nil {
            let remaining = Set(spotTargets(ids: ids).map(\.id))
            count = applicable.keys.filter { !remaining.contains($0) }.count
        }
        let applied = count > 0 ? "Recovered words in \(count) unclear \(count == 1 ? "spot" : "spots")." : nil
        let changed = unchanged.count < spots.count ? "Some results weren’t applied because the transcript changed." : nil
        let notices = [applied, changed].compactMap { $0 }
        spotNotice = !notices.isEmpty ? notices.joined(separator: " ") : recovered.values.contains { !$0.isEmpty }
            ? "Recovered words couldn’t be applied to the unclear spots." : "No more words found."
        return count
    }
}
