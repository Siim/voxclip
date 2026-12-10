import Foundation

public struct ClipProposal: Codable, Sendable, Equatable {
    public struct Part: Codable, Sendable, Equatable {
        public var startWord: Int
        public var endWord: Int
        public var takeReason: String?
        public var transition: JoinTransition?
        public var transitionSeconds: Double?
        public var audioOffsetSeconds: Double?

        public init(startWord: Int, endWord: Int, takeReason: String? = nil, transition: JoinTransition? = nil,
                    transitionSeconds: Double? = nil, audioOffsetSeconds: Double? = nil) {
            self.startWord = startWord; self.endWord = endWord; self.takeReason = takeReason
            self.transition = transition; self.transitionSeconds = transitionSeconds; self.audioOffsetSeconds = audioOffsetSeconds
        }
    }

    public struct NewClip: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case stretch, story, showreel }
        public var kind: Kind
        public var title: String
        public init(kind: Kind, title: String) { self.kind = kind; self.title = title }
    }

    public struct Target: Codable, Sendable, Equatable {
        public let clipId: String?
        public let new: NewClip?
        public init(clipId: String) { self.clipId = clipId; new = nil }
        public init(new: NewClip) { clipId = nil; self.new = new }
    }

    public struct Music: Codable, Sendable, Equatable {
        public let trackId: String?
        public let brief: String?
        public var fadeIn: Double? = nil
        public var fadeOut: Double? = nil
        public var duckDb: Double? = nil
        public var segments: [ClipPlanMusicShape.Segment]? = nil
        var shape: ClipPlanMusicShape? {
            guard fadeIn != nil || fadeOut != nil || duckDb != nil || segments?.isEmpty == false else { return nil }
            return .init(fadeIn: fadeIn, fadeOut: fadeOut, duckDb: duckDb, segments: segments)
        }
        public init(trackId: String) { self.trackId = trackId; brief = nil }
        public init(brief: String) { trackId = nil; self.brief = brief }
    }

    public var target: Target
    public var reason: String
    public var parts: [Part]?
    public var cuts: [ClipAutopilotPlan.Cut]?
    public var pauseCuts: [ClipAutopilotPlan.PauseCut]?
    public var corrections: [ClipAutopilotPlan.Correction]?
    public var captionStyle: String?
    public var font: ClipAutopilotPlan.Font?
    public var textCase: ClipAutopilotPlan.CaptionCase?
    public var wordsPerCaption: Int?
    public var look: ClipAutopilotPlan.Look?
    public var speed: ClipAutopilotPlan.Speed?
    public var hook: String?
    public var title: String?
    public var postText: String?
    public var coverTitle: String?
    public var music: Music?
    public var effects: [ClipPlanEffect]?
    public var rewrites: [ClipAutopilotPlan.Rewrite]?

    public init(target: Target, reason: String) { self.target = target; self.reason = reason }

    private enum CodingKeys: String, CodingKey {
        case target, reason, parts, cuts, pauseCuts, corrections, captionStyle, font, textCase = "case", wordsPerCaption
        case look, speed, hook, title, postText, coverTitle, music, effects, rewrites
    }
}

extension ClipProposal.NewClip.Kind {
    package func cardLabel(parts: Int? = nil) -> String {
        let name = rawValue.capitalized
        guard let parts, parts > 1 else { return name }
        return "\(name) · \(parts) parts"
    }
}

extension ClipAutopilotPlan {
    public func canonicalProposal(clipID: String, in project: Project) -> ClipProposal {
        let existing = project.edits.clips.first { $0.id == clipID }
        var proposal = canonicalProposal(clipID: existing?.id)
        if existing?.parts != nil, orderedParts == nil { proposal.parts = nil }
        return proposal
    }
}
