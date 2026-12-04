import Foundation

/// One clip's complete "Make it postable" plan (ai.md §16): every decision Claude made, already checked against the
/// transcript, the caption styles and the bundled fonts (`ClipAutopilotValidator`). Word indices are transcript item
/// positions, as the clip finder's are (ai.md §11.2); every range is inclusive. Building, mapping and pricing a plan sends
/// nothing and changes no project.
public struct ClipAutopilotPlan: Codable, Sendable, Equatable {
    /// `version` of this contract. A reader accepts `readableVersions` and upgrades an older plan to this one: version 1
    /// has no corrections, the original look, no speed change, no stated reasons, no length and no flags; versions 1 and 2
    /// have no tone; versions 1 to 3 have no frame choices; versions 1 to 4 have the whole look (amount 100), no Fix and no
    /// alternatives, and only the four base looks.
    public static let currentVersion = 5
    public static let readableVersions: ClosedRange<Int> = 1...5

    public enum CutKind: String, Codable, Sendable, CaseIterable { case filler, stumble, `repeat`, falseStart, tangent, other }

    /// Words to remove, `startWord...endWord`.
    public struct Cut: Codable, Sendable, Equatable {
        public var startWord: Int
        public var endWord: Int
        public var kind: CutKind
        public var reason: String
        public init(startWord: Int, endWord: Int, kind: CutKind, reason: String) {
            self.startWord = startWord; self.endWord = endWord; self.kind = kind; self.reason = reason
        }
    }

    /// A detected pause to tighten to the project's kept length: the editor's pause after `afterWord`.
    public struct PauseCut: Codable, Sendable, Equatable {
        public var afterWord: Int
        public var reason: String
        public init(afterWord: Int, reason: String) { self.afterWord = afterWord; self.reason = reason }
    }

    /// A misheard word spelled right in the transcript and captions (`EditCommand.correct`); the audio is unchanged.
    /// `heard` is the word as the transcript showed it, `text` its replacement.
    public struct Correction: Codable, Sendable, Equatable {
        public var word: Int
        public var heard: String
        public var text: String
        public var reason: String
        public init(word: Int, heard: String, text: String, reason: String) {
            self.word = word; self.heard = heard; self.text = text; self.reason = reason
        }
    }

    /// New words for `startWord...endWord`, re-voiced with the creator's voice. `text` is the whole phrase as spoken: it
    /// begins with the range's first word and ends with its last, the bridge words (voice-lab.md §8.4).
    public struct Rewrite: Codable, Sendable, Equatable {
        public var startWord: Int
        public var endWord: Int
        public var text: String
        public var reason: String
        public init(startWord: Int, endWord: Int, text: String, reason: String) {
            self.startWord = startWord; self.endWord = endWord; self.text = text; self.reason = reason
        }
    }

    public enum CaptionCase: String, Codable, Sendable, CaseIterable {
        case upper, lower, asSaid
        /// The caption style's `text.transform` (captions.md §2.4).
        public var transform: String {
            switch self { case .upper: "uppercase"; case .lower: "lowercase"; case .asSaid: "none" }
        }
    }

    public struct Font: Codable, Sendable, Hashable {
        public var family: String
        public var weight: Int
        public init(family: String, weight: Int) { self.family = family; self.weight = weight }
    }

    public struct Captions: Codable, Sendable, Equatable {
        /// A built-in style id from shared/caption-styles, never `off`.
        public var styleId: String
        public var font: Font
        public var textCase: CaptionCase
        public var wordsPerCaption: Int
        /// Why this style suits the clip; empty in a version 1 plan.
        public var reason: String
        public init(styleId: String, font: Font, textCase: CaptionCase, wordsPerCaption: Int, reason: String = "") {
            self.styleId = styleId; self.font = font; self.textCase = textCase; self.wordsPerCaption = wordsPerCaption; self.reason = reason
        }
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(styleId: try values.decode(String.self, forKey: .styleId), font: try values.decode(Font.self, forKey: .font),
                      textCase: try values.decode(CaptionCase.self, forKey: .textCase), wordsPerCaption: try values.decode(Int.self, forKey: .wordsPerCaption),
                      reason: try values.decodeIfPresent(String.self, forKey: .reason) ?? "")
        }
        private enum CodingKeys: String, CodingKey { case styleId, font, textCase = "case", wordsPerCaption, reason }
    }

    /// A look of shared/looks/clip-looks.json by its ID (looks spec §9.1); the validator keeps only the looks the pickers
    /// offer. The four base looks are looks of the library under their `ClipLook` IDs.
    public struct LookPresetID: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(stringLiteral value: String) { rawValue = value }
        public init(_ look: ClipLook) { rawValue = look.rawValue }
        public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
        public var description: String { rawValue }
        public static let original = Self(ClipLook.original), muted = Self(ClipLook.muted), warm = Self(ClipLook.warm), bw = Self(ClipLook.bw)
    }

    /// The clip's look (ai.md §16.2, looks spec §9.1): a look of the library at `amount` (40…100 from the planner; As filmed
    /// is always 100), with the measured Fix when `fix`, up to two `alternatives` the review offers first, and why. A version
    /// 4 plan reads with the whole look, no Fix and no alternatives, and the whole look with no Fix writes what version 4 wrote.
    public struct Look: Codable, Sendable, Equatable {
        public var id: LookPresetID
        public var amount: Int
        public var fix: Bool
        public var alternatives: [LookPresetID]
        public var reason: String
        public init(id: LookPresetID, amount: Int = 100, fix: Bool = false, alternatives: [LookPresetID] = [], reason: String = "") {
            self.id = id; self.amount = amount; self.fix = fix; self.alternatives = alternatives; self.reason = reason
        }
        public static let original = Look(id: .original)

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(id: try values.decode(LookPresetID.self, forKey: .id), amount: try values.decodeIfPresent(Int.self, forKey: .amount) ?? 100,
                      fix: try values.decodeIfPresent(Bool.self, forKey: .fix) ?? false,
                      alternatives: try values.decodeIfPresent([LookPresetID].self, forKey: .alternatives) ?? [],
                      reason: try values.decodeIfPresent(String.self, forKey: .reason) ?? "")
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            if amount != 100 { try values.encode(amount, forKey: .amount) }
            if fix { try values.encode(fix, forKey: .fix) }
            if !alternatives.isEmpty { try values.encode(alternatives, forKey: .alternatives) }
            try values.encode(reason, forKey: .reason)
        }

        /// The look as a clip proposal carries it (`clip-proposal`, `harness-timeline`): its ID, amount and reason. The Fix and
        /// the alternatives belong to Make it postable's review, which measures the picture.
        public var proposed: Look { Look(id: id, amount: amount, reason: reason) }

        private enum CodingKeys: String, CodingKey { case id, amount, fix, alternatives, reason }
    }

    /// The whole clip played at `rate` (between the prompt file's `minSpeed` and `maxSpeed`, never 1); applied with
    /// `ClipControlsProject` (design.md §6.9).
    public struct Speed: Codable, Sendable, Equatable {
        public var rate: Double
        public var reason: String
        public init(rate: Double, reason: String) { self.rate = rate; self.reason = reason }
    }

    /// One background track to generate with Eleven Music; `underVoiceDb` is how far the music sits under the voice.
    public struct Music: Codable, Sendable, Equatable {
        public var title: String
        public var mood: String
        /// Instrumental only: the validator appends the prompt file's suffix when the prompt does not say so.
        public var prompt: String
        public var reason: String
        public var underVoiceDb: Double
        public var fadeIn: Double? = nil
        public var fadeOut: Double? = nil
        public var duckDb: Double? = nil
        public var segments: [ClipPlanMusicShape.Segment]? = nil
        public var timelineShape: ClipPlanMusicShape? {
            guard fadeIn != nil || fadeOut != nil || duckDb != nil || segments?.isEmpty == false else { return nil }
            return .init(fadeIn: fadeIn, fadeOut: fadeOut, duckDb: duckDb, segments: segments)
        }
        mutating func setShape(_ shape: ClipPlanMusicShape?) {
            fadeIn = shape?.fadeIn; fadeOut = shape?.fadeOut; duckDb = shape?.duckDb
            segments = shape?.segments.flatMap { $0.isEmpty ? nil : $0 }
        }
        public init(title: String, mood: String, prompt: String, reason: String, underVoiceDb: Double) {
            self.title = title; self.mood = mood; self.prompt = prompt; self.reason = reason; self.underVoiceDb = underVoiceDb
        }
    }

    /// A motion cue from the start of `word` to the end of `untilWord`. Older plans with no direction hold `scale`.
    public struct Zoom: Codable, Sendable, Equatable {
        public enum Direction: String, Codable, Sendable, CaseIterable { case zoomIn, zoomOut }

        static let minimumDirectionalSeconds = 0.6
        static let maximumDirectionalSeconds = 6.0
        static let minimumDirectionalScale = 1.05
        static let maximumDirectionalScale = 1.2
        static let minimumStartSpacing = 5.0

        public var word: Int
        public var untilWord: Int
        public var scale: Double
        public var reason: String
        public var direction: Direction?
        public init(word: Int, untilWord: Int, scale: Double, reason: String, direction: Direction? = nil) {
            self.word = word; self.untilWord = untilWord; self.scale = scale; self.reason = reason; self.direction = direction
        }

        func sourceRange(in words: [TimedWord], within span: ClosedRange<Int>) -> Range<Double>? {
            guard span.contains(word), span.contains(untilWord), word <= untilWord,
                  words.indices.contains(word), words.indices.contains(untilWord),
                  words[word].kind == .word, words[untilWord].kind == .word else { return nil }
            let start = words[word].start, end = words[untilWord].end
            let minimum = direction == nil ? MotionCue.minimumDuration : Self.minimumDirectionalSeconds
            guard start.isFinite, end.isFinite, start >= 0,
                  end - start + 1e-9 >= minimum, end - start <= Self.maximumDirectionalSeconds + 1e-9 else { return nil }
            return start..<end
        }

        var hasDirectionalSettings: Bool {
            (Self.minimumDirectionalScale...Self.maximumDirectionalScale).contains(scale) && !AIText.trim(reason).isEmpty
        }
    }

    public enum Verdict: String, Codable, Sendable, CaseIterable {
        case postFirst, post, casualPost, holdBack
        /// The verdict a score implies, used when the reply's verdict is unreadable.
        public static func implied(by score: Int) -> Verdict {
            score >= 9 ? .postFirst : score >= 7 ? .post : score >= 5 ? .casualPost : .holdBack
        }
    }

    /// Something Claude was unsure of, with the answer the plan already follows.
    public struct Question: Codable, Sendable, Equatable {
        public var question: String
        public var answer: String
        public var options: [String]
        public init(question: String, answer: String, options: [String]) { self.question = question; self.answer = answer; self.options = options }
    }

    /// What the validator changed or left out of the reply, so a review can say so and tests can pin it.
    public struct Repair: Codable, Sendable, Equatable {
        public enum Action: String, Codable, Sendable { case dropped, repaired }
        /// The reply field, with its item index where it has one, such as `rewrites[1]`.
        public var field: String
        public var action: Action
        public var detail: String
        public init(field: String, action: Action, detail: String) { self.field = field; self.action = action; self.detail = detail }
    }

    /// The tone the plan's words were written in (version 3; design.md §6.7 "✦ Claude wrote it as {title}"): a catalogue
    /// or saved tone the creator fixed, or the one Claude chose under Auto. Nil when the creator's own tone was kept.
    public struct Tone: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        /// What the tone changed, in a few words: "Hook first, two lines tightened".
        public var summary: String
        public init(id: String, title: String, summary: String = "") { self.id = id; self.title = title; self.summary = summary }
    }

    /// What the reply chose among the frames the request listed (version 4, ai.md §19.6): which detected screens to blur
    /// and which candidate is the cover. Ids name `ClipAutopilotFrames` candidates; the validator keeps only listed ones.
    public struct FrameChoices: Codable, Sendable, Equatable {
        public struct Blur: Codable, Sendable, Equatable {
            /// A blur candidate's id, `B1`….
            public var id: String
            /// True to blur the screen; false leaves it sharp.
            public var blur: Bool
            public var reason: String
            public init(id: String, blur: Bool, reason: String) { self.id = id; self.blur = blur; self.reason = reason }
        }
        public struct Cover: Codable, Sendable, Equatable {
            /// A cover candidate's id, `C1`…`C3`.
            public var id: String
            public var reason: String
            /// True when the reply named no listed candidate and the local best (`C1`) was taken.
            public var fallback: Bool
            public var title: String?
            public init(id: String, reason: String, fallback: Bool = false, title: String? = nil) {
                self.id = id; self.reason = reason; self.fallback = fallback; self.title = title
            }
        }
        /// One decision per blur candidate the reply named, in candidate order.
        public var blur: [Blur]
        /// Nil when the request listed no cover candidate.
        public var cover: Cover?
        public init(blur: [Blur] = [], cover: Cover? = nil) { self.blur = blur; self.cover = cover }
    }

    /// Something the review should show next to the plan; the plan itself is kept as it is (ai.md §16.5).
    public struct Flag: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            /// Longer than the target (`maxTargetSeconds`, 45 s) with no `lengthReason`.
            case longWithoutReason
            /// Longer than `maxReasonedSeconds` (60 s), with or without a reason.
            case overLength
        }
        public var kind: Kind
        public var detail: String
        public init(kind: Kind, detail: String) { self.kind = kind; self.detail = detail }
    }

    public var version: Int
    public var startWord: Int
    public var endWord: Int
    public var title: String
    /// On-screen text for the first 2 s.
    public var hook: String
    public var cuts: [Cut]
    public var pauseCuts: [PauseCut]
    /// Applied before every other edit, so rewrites and captions read the corrected words.
    public var corrections: [Correction]
    public var rewrites: [Rewrite]
    public var captions: Captions
    public var look: Look
    /// Nil plays the clip at its own speed.
    public var speed: Speed?
    /// Up to three suggestions; `musicPick` indexes the one to use, nil when there is none.
    public var music: [Music]
    public var musicPick: Int?
    public var zooms: [Zoom]
    public var effects: [ClipPlanEffect]?
    /// Short X/LinkedIn post text.
    public var postText: String
    /// 1...10.
    public var score: Int
    public var verdict: Verdict
    public var scoreReason: String
    /// Why the clip runs past the target length; empty when it does not.
    public var lengthReason: String
    /// The clip's length once the plan's cuts, pause cuts and speed apply, measured when the plan was checked
    /// (`ClipAutopilotMapping.finalSeconds`). Zero in a version 1 plan.
    public var seconds: Double
    public var questions: [Question]
    public var repairs: [Repair]
    var hasDimFace = false
    public var listenThrough: ClipListenThroughVerdict?
    var seriesLookUnavailable: Bool?
    package var lookWasUnavailable: Bool {
        look.id == .original && (seriesLookUnavailable ?? repairs.contains { $0.field == "lookUnavailable" })
    }
    public var flags: [Flag]
    /// The tone its words were written in; nil keeps the creator's own (version 3).
    public var tone: Tone?
    /// The frame choices (version 4); nil when the request carried no frames.
    public var frames: FrameChoices?
    public var orderedParts: [ClipProposal.Part]?
    public var shape: ClipProposal.NewClip.Kind?
    public var missingFromTake: String?
    public var coverTitle: String?
    public var savedMusicTrackId: String?
    public var parts: [ClipProposal.Part] { orderedParts ?? [.init(startWord: startWord, endWord: endWord)] }
    public var kind: ClipProposal.NewClip.Kind { shape ?? (parts.count > 1 ? .story : .stretch) }

    public init(version: Int = ClipAutopilotPlan.currentVersion, startWord: Int, endWord: Int, title: String, hook: String,
                cuts: [Cut] = [], pauseCuts: [PauseCut] = [], corrections: [Correction] = [], rewrites: [Rewrite] = [], captions: Captions,
                look: Look = .original, speed: Speed? = nil, music: [Music] = [], musicPick: Int? = nil, zooms: [Zoom] = [], postText: String,
                score: Int, verdict: Verdict, scoreReason: String = "", lengthReason: String = "", seconds: Double = 0,
                questions: [Question] = [], repairs: [Repair] = [], flags: [Flag] = [], tone: Tone? = nil, frames: FrameChoices? = nil,
                effects: [ClipPlanEffect]? = nil) {
        self.version = version; self.startWord = startWord; self.endWord = endWord; self.title = title; self.hook = hook
        self.cuts = cuts; self.pauseCuts = pauseCuts; self.corrections = corrections; self.rewrites = rewrites; self.captions = captions
        self.look = look; self.speed = speed; self.music = music; self.musicPick = musicPick; self.zooms = zooms; self.postText = postText
        self.score = score; self.verdict = verdict; self.scoreReason = scoreReason; self.lengthReason = lengthReason; self.seconds = seconds
        self.questions = questions; self.repairs = repairs; self.flags = flags; self.tone = tone; self.frames = frames; self.effects = effects
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        guard Self.readableVersions.contains(version) else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unknown plan version")
        }
        self.init(startWord: try values.decode(Int.self, forKey: .startWord), endWord: try values.decode(Int.self, forKey: .endWord),
                  title: try values.decode(String.self, forKey: .title), hook: try values.decode(String.self, forKey: .hook),
                  cuts: try values.decode([Cut].self, forKey: .cuts), pauseCuts: try values.decode([PauseCut].self, forKey: .pauseCuts),
                  corrections: try values.decodeIfPresent([Correction].self, forKey: .corrections) ?? [],
                  rewrites: try values.decode([Rewrite].self, forKey: .rewrites), captions: try values.decode(Captions.self, forKey: .captions),
                  look: try values.decodeIfPresent(Look.self, forKey: .look) ?? .original,
                  speed: try values.decodeIfPresent(Speed.self, forKey: .speed),
                  music: try values.decode([Music].self, forKey: .music), musicPick: try values.decodeIfPresent(Int.self, forKey: .musicPick),
                  zooms: try values.decode([Zoom].self, forKey: .zooms), postText: try values.decode(String.self, forKey: .postText),
                  score: try values.decode(Int.self, forKey: .score), verdict: try values.decode(Verdict.self, forKey: .verdict),
                  scoreReason: try values.decode(String.self, forKey: .scoreReason),
                  lengthReason: try values.decodeIfPresent(String.self, forKey: .lengthReason) ?? "",
                  seconds: try values.decodeIfPresent(Double.self, forKey: .seconds) ?? 0,
                  questions: try values.decode([Question].self, forKey: .questions),
                  repairs: try values.decodeIfPresent([Repair].self, forKey: .repairs) ?? [],
                  flags: try values.decodeIfPresent([Flag].self, forKey: .flags) ?? [],
                  tone: try values.decodeIfPresent(Tone.self, forKey: .tone),
                  frames: try values.decodeIfPresent(FrameChoices.self, forKey: .frames),
                  effects: try values.decodeIfPresent([ClipPlanEffect].self, forKey: .effects))
        orderedParts = try values.decodeIfPresent([ClipProposal.Part].self, forKey: .orderedParts)
        shape = try values.decodeIfPresent(ClipProposal.NewClip.Kind.self, forKey: .shape)
        missingFromTake = try values.decodeIfPresent(String.self, forKey: .missingFromTake)
        coverTitle = try values.decodeIfPresent(String.self, forKey: .coverTitle)
        savedMusicTrackId = try values.decodeIfPresent(String.self, forKey: .savedMusicTrackId)
    }

    private enum CodingKeys: String, CodingKey {
        case version, startWord, endWord, title, hook, cuts, pauseCuts, corrections, rewrites, captions, look, speed, music, musicPick, zooms,
             postText, score, verdict, scoreReason, lengthReason, seconds, questions, repairs, flags, tone, frames, effects,
             orderedParts = "parts", shape = "kind", missingFromTake = "not_in_take", coverTitle, savedMusicTrackId
    }

    /// The picked music, when there is one.
    public var pickedMusic: Music? { savedMusicTrackId == nil ? musicPick.flatMap { music.indices.contains($0) ? music[$0] : nil } : nil }

    public func canonicalProposal(clipID: String? = nil) -> ClipProposal {
        let target = clipID.map(ClipProposal.Target.init(clipId:)) ?? .init(new: .init(kind: kind, title: title))
        var proposal = ClipProposal(target: target, reason: scoreReason)
        proposal.parts = parts; proposal.cuts = cuts; proposal.pauseCuts = pauseCuts; proposal.corrections = corrections
        proposal.captionStyle = captions.styleId; proposal.font = captions.font; proposal.textCase = captions.textCase
        proposal.wordsPerCaption = captions.wordsPerCaption; proposal.look = look.proposed; proposal.speed = speed
        proposal.hook = hook; proposal.title = title; proposal.postText = postText; proposal.coverTitle = coverTitle ?? frames?.cover?.title
        proposal.music = savedMusicTrackId.map(ClipProposal.Music.init(trackId:)) ?? pickedMusic.map { music in
            var choice = ClipProposal.Music(brief: music.prompt)
            choice.fadeIn = music.fadeIn; choice.fadeOut = music.fadeOut
            choice.duckDb = music.duckDb; choice.segments = music.segments
            return choice
        }
        proposal.effects = effects; proposal.rewrites = rewrites
        return proposal
    }
}

/// A moment the first stage of a series picked (ai.md §16.3): a span worth a clip, with its score and the caption style
/// chosen for it across the series. The second stage plans each one at extra high effort.
public struct ClipAutopilotMoment: Codable, Sendable, Equatable {
    public var startWord: Int
    public var endWord: Int
    public var title: String
    /// The one idea and why it hooks, in a sentence; it briefs the second stage.
    public var idea: String
    public var score: Int
    public var verdict: ClipAutopilotPlan.Verdict
    public var scoreReason: String
    /// A built-in style id, never `off`; the creator's fixed style when there is one.
    public var captionStyle: String
    public var captionReason: String
    public var orderedParts: [ClipProposal.Part]?
    public var shape: ClipProposal.NewClip.Kind?
    public var missingFromTake: String?
    public var parts: [ClipProposal.Part] { orderedParts ?? [.init(startWord: startWord, endWord: endWord)] }
    public var kind: ClipProposal.NewClip.Kind { shape ?? (parts.count > 1 ? .story : .stretch) }
    private enum CodingKeys: String, CodingKey {
        case startWord, endWord, title, idea, score, verdict, scoreReason, captionStyle, captionReason
        case orderedParts = "parts", shape = "kind", missingFromTake = "not_in_take"
    }
    public init(startWord: Int, endWord: Int, title: String, idea: String, score: Int, verdict: ClipAutopilotPlan.Verdict,
                scoreReason: String = "", captionStyle: String, captionReason: String = "") {
        self.startWord = startWord; self.endWord = endWord; self.title = title; self.idea = idea; self.score = score
        self.verdict = verdict; self.scoreReason = scoreReason; self.captionStyle = captionStyle; self.captionReason = captionReason
    }
}

/// A whole video made into a series: its clips ranked best first, each with its own plan, never overlapping.
public struct ClipAutopilotSeries: Codable, Sendable, Equatable {
    public var version: Int
    public var plans: [ClipAutopilotPlan]
    /// The first stage's picks in its rank order; empty for a clip request.
    public var moments: [ClipAutopilotMoment]
    /// Moments and clips left out (overlap, length, an unreadable span, a plan that failed).
    public var repairs: [ClipAutopilotPlan.Repair]
    var inputIndices: [Int] = []

    /// The final plan for the same input index used by the streaming progress events.
    public func plan(atInputIndex index: Int) -> ClipAutopilotPlan? {
        inputIndices.firstIndex(of: index).flatMap { plans.indices.contains($0) ? plans[$0] : nil }
    }
    public init(version: Int = ClipAutopilotPlan.currentVersion, plans: [ClipAutopilotPlan], moments: [ClipAutopilotMoment] = [],
                repairs: [ClipAutopilotPlan.Repair] = []) {
        self.version = version; self.plans = plans; self.moments = moments; self.repairs = repairs
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        guard ClipAutopilotPlan.readableVersions.contains(version) else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unknown series version")
        }
        self.init(plans: try values.decode([ClipAutopilotPlan].self, forKey: .plans),
                  moments: try values.decodeIfPresent([ClipAutopilotMoment].self, forKey: .moments) ?? [],
                  repairs: try values.decodeIfPresent([ClipAutopilotPlan.Repair].self, forKey: .repairs) ?? [])
    }
    private enum CodingKeys: String, CodingKey { case version, plans, moments, repairs }
}
