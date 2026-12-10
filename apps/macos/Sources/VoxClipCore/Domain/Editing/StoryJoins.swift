import Foundation

public enum StoryJoins {
    private static func part(at index: Int, in parts: [ClipPart], plan: EditPlan) -> ClipPart? {
        if plan.joinPartIDs.isEmpty, parts.count - 1 == plan.partSeams.count { return parts[index + 1] }
        guard plan.joinPartIDs.indices.contains(index), let id = plan.joinPartIDs[index] else { return nil }
        return parts.first { $0.id == id }
    }

    public struct Audio: Sendable, Equatable {
        public let seam: Int64
        public let offset: Int64
        public let requestedOffset: Int64
        public let handle: MediaInterval

        public var start: Int64 { seam + min(0, offset) }
        public var end: Int64 { seam + max(0, offset) }

        public func gains(at sample: Int64, rate: Double) -> (base: Float, handle: Float) {
            guard start <= sample, sample < end else { return (1, 0) }
            let fade = min(abs(offset), max(1, Int64(rate * 0.01)))
            let distance = offset < 0 ? sample - start : end - 1 - sample
            let angle = min(1, max(0, (Double(distance) + 0.5) / Double(fade))) * .pi / 2
            return (Float(cos(angle)), Float(sin(angle)))
        }

        func warning(rate: Double) -> String? {
            guard offset != requestedOffset else { return nil }
            let time = Int64(Double(seam) / rate)
            let seconds = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(abs(offset)) / rate)
            let position = String(format: "%lld:%02lld", time / 60, time % 60)
            return "Not enough quiet audio for a \(requestedOffset < 0 ? "J" : "L") cut at \(position); used \(seconds) s"
        }
    }

    public static func audio(_ clip: ClipRange, clock: ProjectClock, plan: EditPlan, edits: ProjectEdits) -> [Audio] {
        guard let parts = clip.parts,
              parts.dropFirst().contains(where: { ($0.audioOffsetSeconds ?? 0) != 0 }) else { return [] }
        let rate = plan.sampleRate
        let words = clock.words
        let cut = Set(edits.cutWordIds)
        let seats = zip(words, words.dropFirst()).compactMap { previous, next -> (sample: Int64, cutFollows: Bool)? in
            guard cut.contains(previous.id) != cut.contains(next.id), let local = edits.cutEdges[next.id],
                  let region = clock.region(of: next.id), clock.region(of: previous.id) == region else { return nil }
            return (Int64(region.offsetSamples) + Int64(EditingPrimitives.jsRound(local * rate)), cut.contains(next.id))
        }
        var result: [Audio] = []
        var joinIndex = 0
        var seam: Int64 = 0
        for (outgoing, incoming) in zip(plan.kept, plan.kept.dropFirst()) {
            guard joinIndex < plan.partSeams.count else { break }
            seam += outgoing.count
            guard seam == plan.partSeams[joinIndex] else { continue }
            let part = part(at: joinIndex, in: parts, plan: plan)
            joinIndex += 1
            let desired = Int64(((part?.audioOffsetSeconds ?? 0) * rate).rounded(.towardZero))
            guard desired != 0, let tail = clock.region(at: Int(outgoing.endSample - 1)),
                  let head = clock.region(at: Int(incoming.startSample)) else { continue }
            let earlier = desired < 0
            let available = earlier
                ? min(quiet(outgoing.endSample, towardEarlier: true, limit: outgoing.startSample, words: words, seats: seats, rate: rate),
                      quiet(incoming.startSample, towardEarlier: true, limit: Int64(head.offsetSamples), words: words, seats: seats, rate: rate))
                : min(quiet(outgoing.endSample, towardEarlier: false, limit: Int64(tail.endSample), words: words, seats: seats, rate: rate),
                      quiet(incoming.startSample, towardEarlier: false, limit: incoming.endSample, words: words, seats: seats, rate: rate))
            let length = min(abs(desired), available, (earlier ? outgoing.count : incoming.count) / 2)
            let edge = earlier ? incoming.startSample : outgoing.endSample
            result.append(.init(seam: seam, offset: earlier ? -length : length, requestedOffset: desired,
                                handle: .init(startSample: earlier ? edge - length : edge, endSample: earlier ? edge : edge + length)))
        }
        return result
    }

    private static func quiet(_ edge: Int64, towardEarlier: Bool, limit: Int64, words: [TimedWord], seats: [(sample: Int64, cutFollows: Bool)], rate: Double) -> Int64 {
        var boundary = limit
        for word in words {
            let start = Int64((word.start * rate).rounded(.down))
            let end = Int64((word.end * rate).rounded(.up))
            if towardEarlier, start < edge { boundary = max(boundary, min(edge, end)) }
            if !towardEarlier, end > edge { boundary = min(boundary, max(edge, start)) }
        }
        for (seat, cutFollows) in seats {
            if seat == edge && towardEarlier != cutFollows { return 0 }
            if towardEarlier, seat < edge { boundary = max(boundary, seat) }
            if !towardEarlier, seat > edge { boundary = min(boundary, seat) }
        }
        return abs(edge - boundary)
    }

    public struct Picture: Sendable, Equatable {
        public let kind: JoinTransition
        public let seam: Int64
        public let halfLength: Int64
        public let requestedHalfLength: Int64
        public let outgoing: MediaInterval
        public let incoming: MediaInterval

        func fitting(halfLength: Int64, rate: Double) -> Self {
            let half = min(self.halfLength, halfLength)
            return .init(kind: kind, seam: seam, halfLength: 2 * Double(half) / rate >= 0.1 ? half : 0,
                         requestedHalfLength: requestedHalfLength, outgoing: outgoing, incoming: incoming)
        }

        public func fittingPictureBounds(outgoingBounds: MediaInterval?, incomingBounds: MediaInterval?, rate: Double) -> Self {
            var available = halfLength
            if let outgoingBounds {
                available = min(available, outgoing.endSample - outgoingBounds.startSample, outgoingBounds.endSample - outgoing.endSample)
            }
            if let incomingBounds {
                available = min(available, incoming.startSample - incomingBounds.startSample, incomingBounds.endSample - incoming.startSample)
            }
            return fitting(halfLength: max(0, available), rate: rate)
        }

        func warning(rate: Double) -> String? {
            guard halfLength < requestedHalfLength else { return nil }
            let time = Int64(Double(seam) / rate)
            let name = switch kind {
            case .dipBlack: "dip to black"
            case .dipWhite: "dip to white"
            default: kind.rawValue
            }
            let secondWithinMinute = time % 60
            let seconds = (2 * Double(halfLength) / rate).formatted(.number.precision(.fractionLength(0...3)).locale(Locale(identifier: "en_US_POSIX")))
            return "Not enough footage for a \(name) at \(time / 60):\(secondWithinMinute < 10 ? "0" : "")\(secondWithinMinute); used \(seconds) s"
        }
    }

    public static func resolve(_ clip: ClipRange, clock: ProjectClock, plan: EditPlan, pictureBounds: [String: MediaInterval] = [:]) -> [Picture] {
        let fitted = pictureCandidates(clip, clock: clock, plan: plan).map { join in
            let tail = clock.region(at: Int(join.outgoing.endSample - 1)).flatMap { pictureBounds[$0.key] }
            let head = clock.region(at: Int(join.incoming.startSample)).flatMap { pictureBounds[$0.key] }
            return join.fittingPictureBounds(outgoingBounds: tail, incomingBounds: head, rate: plan.sampleRate)
        }
        return nonOverlapping(fitted, rate: plan.sampleRate)
    }

    static func pictureCandidates(_ clip: ClipRange, clock: ProjectClock, plan: EditPlan) -> [Picture] {
        guard let parts = clip.parts,
              parts.dropFirst().contains(where: { $0.transition != nil && $0.transition != .cut }) else { return [] }
        var result: [Picture] = []
        var joinIndex = 0
        var offset: Int64 = 0
        for (outgoing, incoming) in zip(plan.kept, plan.kept.dropFirst()) {
            guard joinIndex < plan.partSeams.count else { break }
            offset += outgoing.count
            guard offset == plan.partSeams[joinIndex] else { continue }
            let part = part(at: joinIndex, in: parts, plan: plan)
            joinIndex += 1
            guard let kind = part?.transition, kind != .cut,
                  let tail = clock.region(at: Int(outgoing.endSample - 1)), let head = clock.region(at: Int(incoming.startSample)) else { continue }
            let desired = Int64(((part?.transitionSeconds ?? 0.4) * plan.sampleRate / 2).rounded(.down))
            let available = min(Int64(tail.endSample) - outgoing.endSample, incoming.startSample - Int64(head.offsetSamples),
                                outgoing.count, incoming.count)
            let half = min(desired, available)
            result.append(.init(kind: kind, seam: offset, halfLength: 2 * Double(half) / plan.sampleRate >= 0.1 ? half : 0,
                                requestedHalfLength: desired, outgoing: outgoing, incoming: incoming))
        }
        return result
    }

    package static func nonOverlapping(_ candidates: [Picture], rate: Double) -> [Picture] {
        var result = candidates
        let drawing = result.indices.filter { result[$0].halfLength > 0 }
        for (leftIndex, rightIndex) in zip(drawing, drawing.dropFirst()) {
            let left = result[leftIndex], right = result[rightIndex]
            let gap = right.seam - left.seam
            guard left.halfLength + right.halfLength > gap else { continue }
            let leftHalf = min(left.halfLength, max(gap / 2, gap - right.halfLength))
            result[leftIndex] = left.fitting(halfLength: leftHalf, rate: rate)
            result[rightIndex] = right.fitting(halfLength: gap - leftHalf, rate: rate)
        }
        return result
    }
}
