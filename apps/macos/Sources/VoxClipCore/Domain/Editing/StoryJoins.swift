import Foundation

public enum StoryJoins {
    public struct Picture: Sendable, Equatable {
        public let kind: JoinTransition
        public let seam: Int64
        public let halfLength: Int64
        public let requestedHalfLength: Int64
        public let outgoing: MediaInterval
        public let incoming: MediaInterval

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

    public static func resolve(_ clip: ClipRange, clock: ProjectClock, plan: EditPlan) -> [Picture] {
        guard let parts = clip.parts, parts.count > 1, parts.count - 1 == plan.partSeams.count,
              parts.dropFirst().contains(where: { $0.transition != nil && $0.transition != .cut }) else { return [] }
        var result: [Picture] = []
        var joinIndex = 0
        var offset: Int64 = 0
        for (outgoing, incoming) in zip(plan.kept, plan.kept.dropFirst()) {
            guard joinIndex < plan.partSeams.count else { break }
            offset += outgoing.count
            guard offset == plan.partSeams[joinIndex] else { continue }
            joinIndex += 1
            let part = parts[joinIndex]
            guard let kind = part.transition, kind != .cut,
                  let tail = clock.region(at: Int(outgoing.endSample - 1)), let head = clock.region(at: Int(incoming.startSample)) else { continue }
            let desired = Int64(((part.transitionSeconds ?? 0.4) * plan.sampleRate / 2).rounded(.down))
            let available = min(Int64(tail.endSample) - outgoing.endSample, incoming.startSample - Int64(head.offsetSamples),
                                outgoing.count, incoming.count)
            let half = min(desired, available)
            result.append(.init(kind: kind, seam: offset, halfLength: 2 * Double(half) / plan.sampleRate >= 0.1 ? half : 0,
                                requestedHalfLength: desired, outgoing: outgoing, incoming: incoming))
        }
        return result
    }
}
