import Foundation

enum ProjectValidation {
    static func fail(_ reason: String, at path: String = "/") throws -> Never { throw VoxClipError.projectUnreadable("\(path): \(reason)") }

    static func object(_ value: JSONValue?, required: String, optional: String = "", at path: String? = nil) throws -> [String: JSONValue] {
        guard case .object(let object) = value else { try fail("expected object", at: path ?? "/") }
        let requiredKeys = required.split(separator: " ").map(String.init)
        for key in requiredKeys where object[key] == nil {
            let location = path.map { $0 == "/" ? key : "\($0)/\(key)" } ?? "/"
            try fail(path == nil ? "missing required field \(key)" : "missing required field", at: location)
        }
        let allowed = Set(requiredKeys).union(optional.split(separator: " ").map(String.init))
        guard Set(object.keys).isSubset(of: allowed) else { try fail("unknown field", at: path ?? "/") }
        return object
    }

    /// A map key names its entry only when it is a plain identifier, so a rejected key is never printed.
    static func isPathKey(_ key: String) -> Bool { key.range(of: #"\A[A-Za-z0-9._:-]{1,128}\z"#, options: .regularExpression) != nil }
    static func entry(_ parent: String, _ key: String) -> String { isPathKey(key) ? "\(parent)/\(key)" : parent }

    static func array(_ value: JSONValue?, at path: String = "/") throws -> [JSONValue] {
        guard case .array(let array) = value else { try fail("expected array", at: path) }
        return array
    }

    static func map(_ value: JSONValue?, at path: String) throws -> [String: JSONValue] {
        guard case .object(let object) = value else { try fail("expected object", at: path) }
        return object
    }

    static func validate(_ raw: JSONValue) throws {
        ProjectJSONCounters.count(\.rawValidations)
        try ProjectMigrations.checkVersion(raw)
        let fields = try map(raw, at: "/")
        let wireVersion = fields["schemaVersion"]
        // v9 (ADR-R59) adds recording notes, v10 (ADR-R60, ADR-R61) adds change-row clips and picture marks and v11
        // (ADR-R64) adds scenes and generated sounds to the v8 frame; nothing else changes shape.
        let isV11 = wireVersion == .number(11)
        let isV10 = isV11 || wireVersion == .number(10)
        let isV9 = isV10 || wireVersion == .number(9)
        let isV8 = isV9 || wireVersion == .number(8)
        let hasSpokenSources = wireVersion == .number(7) || (isV8 && (try? map(fields["media"], at: "media")["spokenSources"]) != nil)
        let isV6 = isV8 || hasSpokenSources || wireVersion == .number(6)
        let isV5 = isV6 || wireVersion == .number(5)
        let isV4 = isV5 || wireVersion == .number(4)
        let root = try object(raw, required: "format schemaVersion id createdAt modifiedAt savedBy media transcript edits captions export share ai voiceLab", optional: "title extensions clipStyle styleKit" + (isV4 ? " contextDemo motionCues music clipEffects clipControls captionTranslations" : "") + (isV8 ? " agentThread" : "") + (isV9 ? " notes" : "") + (isV11 ? " scenes" : ""), at: "/")
        if let kit = root["styleKit"] { _ = try StyleKit.read(JSONEncoder().encode(kit)) }
        if let thread = root["agentThread"] { try AgentThreadWire.validate(thread, agentFields: isV10) }
        if let notes = root["notes"] { try validateNotes(notes) }
        if let scenes = root["scenes"] { try ProjectScenes.validateWire(scenes) }
        if let clipStyle = root["clipStyle"] {
            let style = try object(clipStyle, required: "preset captions music maxLengthSec shapes rewording captionPicks", optional: "tone", at: "clipStyle")
            for (key, pick) in try map(style["captionPicks"], at: "clipStyle/captionPicks") {
                // Optional: the clip's caption overrides and "by": "user" for the creator's own choice (design.md §6.6).
                // Only a clip ID is named in the path, as on Windows; under any other key a field reports at the map.
                let named = matches(key, idPattern)
                let path = named ? entry("clipStyle/captionPicks", key) : "clipStyle/captionPicks"
                let field = { (name: String) -> String in named ? "\(path)/\(name)" : path }
                let fields = try object(pick, required: "styleId reason", optional: "overrides by", at: path)
                if let overrides = fields["overrides"] { _ = try map(overrides, at: field("overrides")) }
                if let by = fields["by"], by != .string("user") { try fail("invalid value", at: field("by")) }
                guard case .string(let styleId) = fields["styleId"], ClipStyle.isSlug(styleId), styleId != "auto" else {
                    try fail("invalid value", at: field("styleId"))
                }
                guard case .string(let reason) = fields["reason"] else { try fail("invalid value", at: field("reason")) }
                try text(reason, max: 120, at: field("reason"))
            }
        }
        if let title = root["title"], case .string = title {} else if root["title"] != nil { try fail("Invalid project title") }
        _ = try object(root["savedBy"], required: "app version platform", at: "savedBy")
        let media = try object(root["media"], required: hasSpokenSources ? "source spokenSources" : "source", optional: isV4 ? "additionalSources footage" : "", at: "media")
        let additional = try media["additionalSources"].map { try array($0, at: "media/additionalSources") } ?? []
        try require(media["additionalSources"] == nil || !additional.isEmpty, "Empty companion source list")
        var sourceKeys = Set<String>()
        for (index, raw) in ([media["source"] ?? .null] + additional).enumerated() {
            let path = index == 0 ? "media/source" : "media/additionalSources/\(index - 1)"
            let source = try object(raw, required: "absolutePath relativePath sizeBytes durationSeconds contentKey video audio", optional: isV4 ? "recordingHash" : "", at: path)
            if let hash = source["recordingHash"] { try require(hash.aiString.map { matches($0, hashPattern) } == true, "Invalid recording hash") }
            if let key = (source["recordingHash"] ?? source["contentKey"])?.aiString {
                try require(sourceKeys.insert(key).inserted, "Duplicate source recording")
            }
            if source["video"] != .null { _ = try object(source["video"], required: "width height frameRate rotationDegrees", at: "\(path)/video") }
            if source["audio"] != .null { _ = try object(source["audio"], required: "sampleRate channels", at: "\(path)/audio") }
        }
        if let footage = media["footage"] {
            let entries = try array(footage, at: "media/footage")
            guard !entries.isEmpty else { try fail("empty companion placement list", at: "media/footage") }
            for (index, raw) in entries.enumerated() {
                let path = "media/footage/\(index)"
                let fields = try object(raw, required: "id clipID kind start end footage", optional: isV6 ? "fadeInSeconds fadeOutSeconds" + (isV10 ? " region" : "") : "", at: path)
                if fields["region"] != nil { try validateRegion(fields["region"], at: "\(path)/region") }
                _ = try object(fields["footage"], required: "sourceKey start", at: "\(path)/footage")
                for key in ["fadeInSeconds", "fadeOutSeconds"] where fields[key] != nil {
                    guard case .number(let fade) = fields[key], (0...2).contains(fade) else { try fail("invalid value", at: "\(path)/\(key)") }
                }
            }
        }
        func transcriptWire(_ value: JSONValue?, at path: String) throws {
            let transcript = try object(value, required: "schemaVersion words language languageProbability durationSeconds engine verbatim refined pipelineVersion rawKey createdAt", at: path)
            _ = try object(transcript["engine"], required: "id modelId modelSha256 engineVersion locale", at: "\(path)/engine")
            for (index, word) in try array(transcript["words"], at: "\(path)/words").enumerated() {
                _ = try object(word, required: "id text kind start end rawStart rawEnd conf speaker timing", at: "\(path)/words/\(index)")
            }
        }
        if root["transcript"] != .null { try transcriptWire(root["transcript"], at: "transcript") }
        if hasSpokenSources {
            let spokenPath = "media/spokenSources"
            let spoken = try array(media["spokenSources"], at: spokenPath)
            guard (1...5).contains(spoken.count) else { try fail("expected one to five companion spoken recordings", at: spokenPath) }
            for (index, source) in spoken.enumerated() {
                let path = "\(spokenPath)/\(index)"
                let fields = try object(source, required: "sourceKey offsetSeconds wordIdPrefix transcript", optional: "gainDb label", at: path)
                if let label = fields["label"], label.aiString == nil { try fail("expected a string", at: "\(path)/label") }
                if let gain = fields["gainDb"] {
                    guard case .number = gain else { try fail("expected a number", at: "\(path)/gainDb") }
                }
                try transcriptWire(fields["transcript"], at: "\(path)/transcript")
            }
        }
        let edits = try object(root["edits"], required: "pauseThresholdSeconds pauseKeepSeconds cutWordIds cutPauseIds corrections clips activeClipId", optional: isV8 ? "cutEdges keptPauseIds" : "keptPauseIds", at: "edits")
        if let keeps = edits["keptPauseIds"] { _ = try array(keeps, at: "edits/keptPauseIds") }
        if let cutEdges = edits["cutEdges"] {
            for (id, seconds) in try map(cutEdges, at: "edits/cutEdges") {
                guard case .number(let value) = seconds, value.isFinite, value >= 0 else { try fail("expected seconds", at: "edits/cutEdges") }
                try text(id, pattern: idPattern, at: "edits/cutEdges")
            }
        }
        for (index, clip) in try array(edits["clips"], at: "edits/clips").enumerated() {
            let path = "edits/clips/\(index)"
            if !isV5, case .object(let fields) = clip, fields["parts"] != nil || fields["kind"] != nil {
                try fail("story clip needs schemaVersion 5", at: path)
            }
            let fields = try object(clip, required: "id startWordId endWordId title origin aiResultId aiClipIndex selected",
                                    optional: "leadInSeconds pacingPauseCuts listenThrough" + (isV5 ? " parts kind" : "") + (hasSpokenSources ? " displacedVersions" : ""), at: path)
            try validateListenThrough(fields["listenThrough"], at: "\(path)/listenThrough")
            if let pacing = fields["pacingPauseCuts"] {
                for (id, value) in try map(pacing, at: "\(path)/pacingPauseCuts") {
                    try text(id, pattern: "pause-after-" + idPattern, at: "\(path)/pacingPauseCuts")
                    guard case .bool = value else { try fail("expected a boolean", at: "\(path)/pacingPauseCuts/\(id)") }
                }
            }
            if let saved = fields["displacedVersions"] {
                for (index, range) in try array(saved, at: "\(path)/displacedVersions").enumerated() {
                    let rangePath = "\(path)/displacedVersions/\(index)"
                    let range = try object(range, required: "startWordId endWordId", at: rangePath)
                    for name in ["startWordId", "endWordId"] {
                        guard let word = range[name]?.aiString else { try fail("expected a word id", at: "\(rangePath)/\(name)") }
                        try text(word, pattern: idPattern, at: "\(rangePath)/\(name)")
                    }
                }
            }
            if let kind = fields["kind"] {
                guard fields["parts"] != nil && (kind == .string("story") || kind == .string("showreel")) else { try fail("invalid clip kind", at: "\(path)/kind") }
            }
            if let parts = fields["parts"] {
                for (partIndex, part) in try array(parts, at: "\(path)/parts").enumerated() {
                    let partPath = "\(path)/parts/\(partIndex)"
                    let joins = "reframe transition transitionSeconds audioOffsetSeconds"
                    let fields = try object(part, required: "id startWordId endWordId", optional: hasSpokenSources ? joins + " takeReason" : joins, at: partPath)
                    if let transition = fields["transition"] {
                        guard let raw = transition.aiString, let kind = JoinTransition(rawValue: raw), kind != .cut else {
                            try fail("invalid transition", at: "\(partPath)/transition")
                        }
                    }
                    for (key, minimum) in [("transitionSeconds", 0.2), ("audioOffsetSeconds", -1.0)] {
                        if let value = fields[key] {
                            guard case .number(let seconds) = value else { try fail("expected a number", at: "\(partPath)/\(key)") }
                            try number(seconds, min: minimum, max: 1, at: "\(partPath)/\(key)")
                        }
                    }
                    if let reframe = fields["reframe"] { _ = try object(reframe, required: "mode zoom centerX centerY", at: "\(partPath)/reframe") }
                    if let reason = fields["takeReason"] {
                        guard let value = reason.aiString else { try fail("expected a string", at: "\(partPath)/takeReason") }
                        try text(value, max: StoryClips.maxTakeReasonScalars)
                    }
                }
            }
            // An opening lead-in (ADR-R48) is schema v4 only: 0 < s ≤ 0.6.
            if let lead = fields["leadInSeconds"] {
                guard isV4, case .number(let seconds) = lead, seconds.isFinite, seconds > 0, seconds <= FrameSampling.openingSpan + 1e-9 else {
                    try fail("invalid clip lead-in", at: "\(path)/leadInSeconds")
                }
            }
        }
        let captions = try object(root["captions"], required: "styleId overrides position positionByAspect", at: "captions")
        _ = try map(captions["overrides"], at: "captions/overrides")
        if captions["position"] != .null { _ = try object(captions["position"], required: "x y", at: "captions/position") }
        for (aspect, position) in try map(captions["positionByAspect"], at: "captions/positionByAspect") {
            guard ["16:9", "9:16", "1:1"].contains(aspect) else { try fail("unknown field", at: "captions/positionByAspect") }
            _ = try object(position, required: "x y", at: "captions/positionByAspect/\(aspect)")
        }
        let export = try object(root["export"], required: "aspect quality srt folder", at: "export")
        guard export["aspect"]?.aiString.flatMap(AspectRatio.init(rawValue:)) != nil else { try fail("invalid value", at: "export/aspect") }
        _ = try object(root["share"], required: "captions", at: "share")
        let ai = try object(root["ai"], required: "results", at: "ai")
        for (index, rawResult) in try array(ai["results"], at: "ai/results").enumerated() {
            let path = "ai/results/\(index)"
            let result = try object(rawResult, required: "id createdAt provider model preset instructions language inputSha256 clips", at: path)
            for (clipIndex, clip) in try array(result["clips"], at: "\(path)/clips").enumerated() {
                let clipPath = "\(path)/clips/\(clipIndex)"
                let fields = try object(clip, required: "title reason score startWordId endWordId", optional: isV5 ? "parts notInTake listenThrough" : "listenThrough", at: clipPath)
                try validateListenThrough(fields["listenThrough"], at: "\(clipPath)/listenThrough")
                if let parts = fields["parts"] {
                    for (partIndex, part) in try array(parts, at: "\(clipPath)/parts").enumerated() {
                        _ = try object(part, required: "startWordId endWordId", at: "\(clipPath)/parts/\(partIndex)")
                    }
                }
                if let note = fields["notInTake"] {
                    guard case .string = note else { try fail("invalid value", at: "\(clipPath)/notInTake") }
                }
            }
        }
        let version = isV4 ? 4 : root["schemaVersion"] == .number(3) ? 3 : root["schemaVersion"] == .number(2) ? 2 : 1
        let voice = try object(root["voiceLab"], required: version >= 3 ? "segments assets cleanAudio voices videoAssets" : version == 2 ? "segments assets" : "segments",
                               optional: version >= 3 ? "speakingRateSamples wholeClipRevoices" : "speakingRateSamples", at: "voiceLab")
        if let rates = voice["speakingRateSamples"] {
            for (key, samples) in try map(rates, at: "voiceLab/speakingRateSamples") {
                let path = entry("voiceLab/speakingRateSamples", key)
                for (index, sample) in try array(samples, at: path).enumerated() { _ = try object(sample, required: "id ratio", at: "\(path)/\(index)") }
            }
        }
        // A whole-clip revoice (ADR-R46): every key present, `usd` and `match` may be null.
        if let revoices = voice["wholeClipRevoices"] {
            for (index, revoice) in try array(revoices, at: "voiceLab/wholeClipRevoices").enumerated() {
                let path = "voiceLab/wholeClipRevoices/\(index)"
                let item = try object(revoice, required: "id clipId segmentIds script consentRecordId videoRetime lipsyncModel usd match createdAt", at: path)
                if item["match"] != .null { _ = try object(item["match"], required: "take anchorBaseline realSpeech", at: "\(path)/match") }
            }
        }
        if version == 1, try !array(voice["segments"], at: "voiceLab/segments").isEmpty {
            try fail("Version 1 Voice Lab must be empty", at: "voiceLab/segments")
        }
        if version >= 2 {
            for (index, asset) in try array(voice["assets"], at: "voiceLab/assets").enumerated() {
                _ = try object(asset, required: "id kind file sha256 durationSeconds sampleRate createdAt", at: "voiceLab/assets/\(index)")
            }
            for (index, segment) in try array(voice["segments"], at: "voiceLab/segments").enumerated() {
                let path = "voiceLab/segments/\(index)"
                let item = try object(segment, required: "id kind enabled replace outDuration audio text words provenance qa candidates selectedCandidateIndex" + (version >= 3 ? " scope" : ""), optional: version >= 3 ? "groupId" : "", at: path)
                _ = try object(item["replace"], required: "start end firstWordId lastWordId", at: "\(path)/replace")
                _ = try object(item["audio"], required: "assetId trimStart trimEnd stretch gainDb", optional: "tiltDbPerOctave", at: "\(path)/audio")
                if item["text"] != .null {
                    let text = try object(item["text"], required: "original new", optional: "audioTags", at: "\(path)/text")
                    if let annotations = text["audioTags"] {
                        let tagsPath = "\(path)/text/audioTags"
                        for (tagIndex, annotation) in try array(annotations, at: tagsPath).enumerated() {
                            _ = try object(annotation, required: "beforeToken tag", at: "\(tagsPath)/\(tagIndex)")
                        }
                    }
                }
                if item["words"] != .null {
                    for (wordIndex, word) in try array(item["words"], at: "\(path)/words").enumerated() {
                        _ = try object(word, required: "text start end synthetic", at: "\(path)/words/\(wordIndex)")
                    }
                }
                let provenance = try object(item["provenance"], required: "provider endpoint model voiceId consentRecordId requestId seed createdAt" + (version >= 3 ? " region" : ""), optional: "pace", at: "\(path)/provenance")
                if let pace = provenance["pace"] {
                    guard case .number(let value) = pace, VoiceLabPace.isValid(value) else { try fail("invalid value", at: "\(path)/provenance/pace") }
                }
                _ = try object(item["qa"], required: "transcriptMatch lufsJumpLu peakDbfs speakerScore", at: "\(path)/qa")
                for (candidateIndex, candidate) in try array(item["candidates"], at: "\(path)/candidates").enumerated() {
                    let candidatePath = "\(path)/candidates/\(candidateIndex)"
                    let record = try object(candidate, required: "assetId score rejected", optional: version >= 3 ? "recipe" : "", at: candidatePath)
                    let recipePath = "\(candidatePath)/recipe"
                    if let recipe = record["recipe"] { try validateRenderRecipe(recipe, at: recipePath) }
                    else if version >= 3, record["rejected"] == .null { try fail("missing required field", at: recipePath) }
                }
            }
        }
        if version >= 3 {
            let clean = try object(voice["cleanAudio"], required: "mode assetId mix", at: "voiceLab/cleanAudio")
            try require(clean["mode"] == .string("off") || clean["mode"] == .string("on"), "Invalid clean-audio mode")
            for (index, value) in try array(voice["voices"], at: "voiceLab/voices").enumerated() {
                _ = try object(value, required: "id provider voiceId consentRecordId displayName status", at: "voiceLab/voices/\(index)")
            }
            for (index, value) in try array(voice["videoAssets"], at: "voiceLab/videoAssets").enumerated() {
                _ = try object(value, required: "id file sha256 durationSeconds frameRate width height", at: "voiceLab/videoAssets/\(index)")
            }
        }
        if let extensions = root["extensions"] { _ = try map(extensions, at: "extensions") }
        if let demo = root["contextDemo"] {
            let document: ContextDemoDocument
            // The demo decodes as its own document, so its error paths start inside `contextDemo`.
            do { document = try ContextDemoCodec.decode(ProjectJSON.encoder().encode(demo)) }
            catch let error as DecodingError { throw JSONProjectStore.decodingFailure(error, under: "contextDemo") }
            try require(root["id"] == .string(document.projectId) && media["source"]?[ai: "contentKey"] == .string(document.sourceContentKey), "Context demo source binding mismatch")
        }
        if let cues = root["motionCues"] { try validateMotionCues(cues, regions: isV10) }
        if let music = root["music"] { try MusicProject.validateWire(music, timelineEdits: isV6) }
        if let effects = root["clipEffects"] { try ClipEffects.validateWire(effects, timelineEdits: isV6, generatedSounds: isV11) }
        if let controls = root["clipControls"] { try ClipControlsProject.validateWire(controls) }
        if let translations = root["captionTranslations"] { try CaptionTranslations.validateWire(translations) }
        try validateDates(raw)
    }

    static func validateMotionCues(_ value: JSONValue, regions: Bool) throws {
        func scalar(_ value: JSONValue?) throws -> Double {
            guard case .number(let number) = value, number.isFinite else { try fail("Invalid motion number") }
            return number
        }
        for (cueIndex, value) in try array(value, at: "motionCues").enumerated() {
            let path = "motionCues/\(cueIndex)"
            let cue = try object(value, required: "id clipID sourceStart sourceEnd keyframes", optional: regions ? "region" : "", at: path)
            if cue["region"] != nil { try validateRegion(cue["region"], at: "\(path)/region") }
            guard case .string(let id) = cue["id"], !id.isEmpty,
                  case .string(let clipID) = cue["clipID"], !clipID.isEmpty else { try fail("Invalid motion identity") }
            let start = try scalar(cue["sourceStart"])
            let end = try scalar(cue["sourceEnd"])
            try require(start >= 0 && end - start + 1e-9 >= 0.1 && end - start <= 120 + 1e-9, "Invalid motion duration")
            let frames = try array(cue["keyframes"], at: "\(path)/keyframes")
            try require((2...8).contains(frames.count), "Invalid motion keyframe count")
            var previous = -Double.infinity
            for (index, value) in frames.enumerated() {
                let frame = try object(value, required: "progress scale anchorX anchorY", at: "\(path)/keyframes/\(index)")
                let progress = try scalar(frame["progress"])
                try number(progress, max: 1)
                try number(scalar(frame["scale"]), min: 1, max: 1.35)
                try number(scalar(frame["anchorX"]), max: 1)
                try number(scalar(frame["anchorY"]), max: 1)
                try require(progress > previous && (index != 0 || progress == 0) && (index != frames.count - 1 || progress == 1), "Noncanonical motion keyframes")
                previous = progress
            }
        }
    }

    /// The mark aim's region on a motion cue or footage placement: a normalized source box inside the frame.
    static func validateRegion(_ value: JSONValue?, at path: String) throws {
        let fields = try object(value, required: "x y width height", at: path)
        let numbers = try ["x", "y", "width", "height"].map { key -> Double in
            guard case .number(let number) = fields[key] else { try fail("invalid value", at: "\(path)/\(key)") }
            return number
        }
        try require(ClipEffect.Rect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]).isValid, "Invalid region")
    }

    static func validateRenderRecipe(_ value: JSONValue, at path: String) throws {
        let recipe = try object(value, required: "audio words outDuration seed chunks roomTone seams video qa provenance cost voiceSource voiceRefId consentVerifiedAt", optional: "edgeGain", at: path)
        _ = try object(recipe["audio"], required: "assetId trimStart trimEnd stretch gainDb", optional: "tiltDbPerOctave", at: "\(path)/audio")
        if recipe["words"] != .null {
            for (index, word) in try array(recipe["words"], at: "\(path)/words").enumerated() {
                _ = try object(word, required: "text start end synthetic", at: "\(path)/words/\(index)")
            }
        }
        for (index, value) in try array(recipe["chunks"], at: "\(path)/chunks").enumerated() {
            _ = try object(value, required: "sourceStartSample sourceEndSample requestId seed assetId assetSha256 assembledStartFrame assembledEndFrame", at: "\(path)/chunks/\(index)")
        }
        if recipe["roomTone"] != .null { _ = try object(recipe["roomTone"], required: "sourceStartSample sourceEndSample gainDb", optional: "endGainDb", at: "\(path)/roomTone") }
        let seams = try object(recipe["seams"], required: "in out", at: "\(path)/seams")
        for side in ["in", "out"] {
            let seamPath = "\(path)/seams/\(side)"
            let seam = try object(seams[side], required: "kind fadeSamples sourceHandleSamples assetHandleFrames", optional: "microPause", at: seamPath)
            if let pause = seam["microPause"] { _ = try object(pause, required: "wordStartSeconds wordEndSeconds", at: "\(seamPath)/microPause") }
        }
        if let value = recipe["edgeGain"] {
            let gains = try object(value, required: "", optional: "in out", at: "\(path)/edgeGain")
            for side in ["in", "out"] {
                if let value = gains[side] {
                    let gainPath = "\(path)/edgeGain/\(side)"
                    let gain = try object(value, required: "gainDb wordSeconds", at: gainPath)
                    _ = try object(gain["wordSeconds"], required: "wordStartSeconds wordEndSeconds", at: "\(gainPath)/wordSeconds")
                }
            }
        }
        let video = try object(recipe["video"], required: "mode sourceStartSample sourceEndSample outputSamples retimeFactor zoom faceX faceY assetId provider model requestId windowStartSample windowEndSample syncMode", optional: "cuts", at: "\(path)/video")
        if let cuts = video["cuts"] {
            for (index, cut) in try array(cuts, at: "\(path)/video/cuts").enumerated() {
                _ = try object(cut, required: "startSample endSample", at: "\(path)/video/cuts/\(index)")
            }
        }
        let qa = try object(recipe["qa"], required: "transcriptTokens transcriptExact transcriptMatch lufsJumpLu peakDbfs speakerScore speakerThreshold speakerModel speakerPassed", optional: "shortSpeech joinAdvisory outputSpeakerCheckSkipped", at: "\(path)/qa")
        if let skipped = qa["outputSpeakerCheckSkipped"], skipped != .bool(true) { try fail("invalid value", at: "\(path)/qa/outputSpeakerCheckSkipped") }
        if let value = qa["joinAdvisory"] {
            let advisoryPath = "\(path)/qa/joinAdvisory"
            let advisory = try object(value, required: "seams acceptedAt", at: advisoryPath)
            for (index, seam) in try array(advisory["seams"], at: "\(advisoryPath)/seams").enumerated() {
                _ = try object(seam, required: "side excessLu", at: "\(advisoryPath)/seams/\(index)")
            }
        }
        if let evidence = qa["shortSpeech"] {
            _ = try object(evidence, required: "mode recordId consentMethod voicedFrames takeCount", at: "\(path)/qa/shortSpeech")
        }
        let provenance = try object(recipe["provenance"], required: "provider endpoint model voiceId consentRecordId requestId seed createdAt region", optional: "pace", at: "\(path)/provenance")
        if let pace = provenance["pace"] {
            guard case .number(let value) = pace, VoiceLabPace.isValid(value) else { try fail("invalid value", at: "\(path)/provenance/pace") }
        }
        _ = try object(recipe["cost"], required: "quoteId usd", at: "\(path)/cost")
    }

    private static func validateNotes(_ value: JSONValue) throws {
        var ids = Set<String>()
        for (index, note) in try array(value, at: "notes").enumerated() {
            let path = "notes/\(index)"
            let fields = try object(note, required: "id recordingKey seconds text spoken createdAt", optional: "endSeconds", at: path)
            for key in ["id", "recordingKey", "text"] { try text(fields[key]?.aiString, min: 1, at: "\(path)/\(key)") }
            if let id = fields["id"]?.aiString, !ids.insert(id).inserted { try fail("duplicate note id", at: path) }
            guard case .number(let seconds) = fields["seconds"] else { try fail("expected number", at: "\(path)/seconds") }
            try number(seconds, at: "\(path)/seconds")
            if let end = fields["endSeconds"] {
                guard case .number(let time) = end else { try fail("expected number", at: "\(path)/endSeconds") }
                try number(time, min: seconds, at: "\(path)/endSeconds")
            }
            guard case .bool = fields["spoken"] else { try fail("expected boolean", at: "\(path)/spoken") }
            guard let createdAt = fields["createdAt"]?.aiString, UTCTimestamp.date(from: createdAt) != nil else {
                try fail("invalid UTC timestamp", at: "\(path)/createdAt")
            }
        }
    }

    static func validateDates(_ raw: JSONValue) throws {
        let root = try map(raw, at: "/")
        var dates = [(root["createdAt"], "createdAt"), (root["modifiedAt"], "modifiedAt")]
        if case .object(let transcript) = root["transcript"] { dates.append((transcript["createdAt"], "transcript/createdAt")) }
        if case .object(let ai) = root["ai"] {
            for (index, result) in try array(ai["results"], at: "ai/results").enumerated() {
                let path = "ai/results/\(index)"
                dates.append((try map(result, at: path)["createdAt"], "\(path)/createdAt"))
            }
        }
        for (value, path) in dates {
            guard case .string(let text) = value, UTCTimestamp.date(from: text) != nil else { try fail("invalid UTC timestamp", at: path) }
        }
    }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
    }
    static func require(_ condition: Bool, _ reason: String) throws { if !condition { try fail(reason) } }
    private static func validateListenThrough(_ value: JSONValue?, at path: String) throws {
        guard let value else { return }
        let fields = try object(value, required: "holdsTogether", optional: "reason notChecked", at: path)
        guard case .bool? = fields["holdsTogether"] else { try fail("expected a boolean", at: "\(path)/holdsTogether") }
        if let skipped = fields["notChecked"] {
            guard let reason = skipped.aiString, ClipListenThroughVerdict.NotChecked(rawValue: reason) != nil,
                  fields["holdsTogether"] == .bool(false), fields["reason"] == nil else {
                try fail("invalid unchecked verdict", at: "\(path)/notChecked")
            }
        }
        if let reason = fields["reason"] { try text(reason.aiString, min: 1, max: 486, at: "\(path)/reason") }
    }

    static func text(_ text: String?, min: Int = 0, max: Int = Int.max, pattern: String? = nil, at path: String? = nil) throws {
        guard let text else { return }
        guard text.unicodeScalars.count >= min && text.unicodeScalars.count <= max && (pattern.map { matches(text, $0) } ?? true) else {
            if let path { try fail("invalid value", at: path) }
            try fail("Invalid project text")
        }
    }
    static func number(_ number: Double, min: Double = 0, max: Double = .greatestFiniteMagnitude, at path: String? = nil) throws {
        guard number.isFinite && number >= min && number <= max else {
            if let path { try fail("invalid value", at: path) }
            try fail("Invalid project number")
        }
    }
    static let idPattern = EditingLimits.clipIDPattern
    static let hashPattern = "[0-9a-f]{64}"
    static let slugPattern = "[a-z0-9]+(?:-[a-z0-9]+)*"

    static func validateModel(_ project: Project) throws {
        try ProjectJSON.validate(project)
        try text(project.id, pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", at: "id")
        try text(project.title, max: 200, at: "title")
        try require(project.savedBy.app == "VoxClip", "Invalid writer")
        try text(project.savedBy.version, pattern: "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?", at: "savedBy/version")
        let sources = [project.media.source] + project.media.additionalSources
        for (index, source) in sources.enumerated() {
            let path = index == 0 ? "media/source" : "media/additionalSources/\(index - 1)"
            try text(source.absolutePath, min: 1, max: 4096, at: "\(path)/absolutePath")
            try text(source.relativePath, min: 1, max: 4096, at: "\(path)/relativePath")
            try require(source.relativePath?.contains("\\") != true && source.sizeBytes >= 0, "Invalid source reference")
            try text(source.contentKey, pattern: hashPattern, at: "\(path)/contentKey")
            try number(source.durationSeconds, at: "\(path)/durationSeconds")
            if let video = source.video {
                try require(video.width > 0 && video.height > 0 && [0, 90, 180, 270].contains(video.rotationDegrees), "Invalid video facts")
                try number(video.frameRate, min: .leastNonzeroMagnitude, at: "\(path)/video/frameRate")
            }
            if let audio = source.audio { try require(audio.sampleRate > 0 && audio.channels > 0, "Invalid audio facts") }
        }
        var media = ProjectMedia(source: project.media.source, additionalSources: project.media.additionalSources, spokenSources: project.media.spokenSources)
        var placementIDs = Set<String>()
        for (index, entry) in project.media.footage.enumerated() {
            let path = "media/footage/\(index)"
            try text(entry.id, pattern: idPattern, at: "\(path)/id")
            try text(entry.clipID, pattern: idPattern, at: "\(path)/clipID")
            try text(entry.footage.sourceKey, pattern: hashPattern, at: "\(path)/footage/sourceKey")
            try require(placementIDs.insert(entry.id).inserted && media.storeFootage(entry, allowShortSource: project.schemaVersion >= 6), "Invalid companion footage placement")
        }
        if let transcript = project.transcript { try validateTranscript(transcript) }
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try validateTranscript(source.transcript, at: "media/spokenSources/\(index)/transcript")
        }
        let edits = project.edits
        try number(edits.pauseThresholdSeconds, min: .leastNonzeroMagnitude, max: 10, at: "edits/pauseThresholdSeconds")
        try number(edits.pauseKeepSeconds, max: 1, at: "edits/pauseKeepSeconds")
        try require(Set(edits.cutWordIds).count == edits.cutWordIds.count && Set(edits.cutPauseIds).count == edits.cutPauseIds.count, "Duplicate cut ids")
        for (index, id) in edits.cutWordIds.enumerated() { try text(id, pattern: idPattern, at: "edits/cutWordIds/\(index)") }
        for (index, id) in edits.cutPauseIds.enumerated() { try text(id, pattern: "pause-after-" + idPattern, at: "edits/cutPauseIds/\(index)") }
        try require(Set(edits.keptPauseIds).count == edits.keptPauseIds.count, "Duplicate pause keep ids")
        for (index, id) in edits.keptPauseIds.enumerated() { try text(id, pattern: "pause-after-" + idPattern, at: "edits/keptPauseIds/\(index)") }
        for id in edits.cutEdges.keys { try text(id, pattern: idPattern, at: "edits/cutEdges") }
        for (id, correction) in edits.corrections {
            try text(id, pattern: idPattern, at: "edits/corrections")
            try validateWordText(correction, at: entry("edits/corrections", id))
        }
        try text(edits.activeClipId, pattern: idPattern, at: "edits/activeClipId")
        try require(Set(edits.clips.map(\.id)).count == edits.clips.count, "Duplicate clip ids")
        for (index, clip) in edits.clips.enumerated() {
            let path = "edits/clips/\(index)"
            try text(clip.id, pattern: idPattern, at: "\(path)/id")
            try text(clip.startWordId, pattern: idPattern, at: "\(path)/startWordId")
            try text(clip.endWordId, pattern: idPattern, at: "\(path)/endWordId")
            try text(clip.title, max: EditingLimits.maxClipTitleScalars, at: "\(path)/title")
            try text(clip.aiResultId, pattern: idPattern, at: "\(path)/aiResultId")
            if let index = clip.aiClipIndex { try require(index >= 0, "Invalid AI clip index") }
            if let lead = clip.leadInSeconds {
                try require(project.schemaVersion >= 4 && lead.isFinite && lead > 0 && lead <= FrameSampling.openingSpan + 1e-9, "Invalid clip lead-in")
            }
        }
        try text(project.captions.styleId, pattern: slugPattern, at: "captions/styleId")
        try project.styleKit?.validate()
        if let clipStyle = project.clipStyle {
            try clipStyle.validate()
            for id in clipStyle.captionPicks.keys { try text(id, pattern: idPattern, at: "clipStyle/captionPicks") }
        }
        // The wire check already limited the aspect keys to the three shapes, so they are safe in a path.
        let positions = project.captions.positionByAspect.map { ("captions/positionByAspect/\($0.key)", $0.value) }
            + [project.captions.position].compactMap { $0 }.map { ("captions/position", $0) }
        for (path, position) in positions {
            try number(position.x, max: 1, at: "\(path)/x"); try number(position.y, max: 1, at: "\(path)/y")
        }
        try text(project.export.folder, min: 1, max: 4096, at: "export/folder")
        for (id, caption) in project.share.captions {
            try text(id, pattern: "(?:full|" + idPattern + ")", at: "share/captions")
            try text(caption, max: 3000, at: entry("share/captions", id))
        }
        try require(Set(project.ai.results.map(\.id)).count == project.ai.results.count, "Duplicate AI result ids")
        for (index, result) in project.ai.results.enumerated() {
            let path = "ai/results/\(index)"
            try text(result.id, pattern: idPattern, at: "\(path)/id")
            try text(result.provider, pattern: slugPattern, at: "\(path)/provider")
            try text(result.model, min: 1, max: 128, at: "\(path)/model")
            try text(result.instructions, max: 500, at: "\(path)/instructions")
            try text(result.language, max: 35, at: "\(path)/language")
            try text(result.inputSha256, pattern: hashPattern, at: "\(path)/inputSha256")
            for (clipIndex, clip) in result.clips.enumerated() {
                let clipPath = "\(path)/clips/\(clipIndex)"
                try text(clip.title, min: 1, max: 120, at: "\(clipPath)/title")
                try text(clip.reason, max: 300, at: "\(clipPath)/reason")
                try number(Double(clip.score), min: 1, max: 10, at: "\(clipPath)/score")
                try text(clip.startWordId, pattern: idPattern, at: "\(clipPath)/startWordId")
                try text(clip.endWordId, pattern: idPattern, at: "\(clipPath)/endWordId")
            }
        }
        for key in project.extensions?.keys ?? Dictionary<String, JSONValue>().keys {
            try text(key, pattern: "[a-z0-9]+(?:\\.[a-z0-9-]+)+", at: "extensions")
        }
    }

    static func validateTranscript(_ transcript: Transcript, normalizeWordText: Bool = false, at path: String = "transcript") throws {
        try require(transcript.schemaVersion == 1 && transcript.pipelineVersion >= 1, "Invalid transcript version")
        try number(transcript.durationSeconds, at: "\(path)/durationSeconds")
        try text(transcript.language, pattern: "[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*", at: "\(path)/language")
        if let probability = transcript.languageProbability { try number(probability, max: 1, at: "\(path)/languageProbability") }
        try text(transcript.rawKey, pattern: hashPattern, at: "\(path)/rawKey")
        try text(transcript.engine.modelId, max: 128, at: "\(path)/engine/modelId")
        try text(transcript.engine.modelSha256, pattern: hashPattern, at: "\(path)/engine/modelSha256")
        try text(transcript.engine.engineVersion, min: 1, max: 128, at: "\(path)/engine/engineVersion")
        try text(transcript.engine.locale, max: 35, at: "\(path)/engine/locale")
        for (index, word) in transcript.words.enumerated() {
            let wordPath = "\(path)/words/\(index)"
            try text(word.id, pattern: idPattern, at: "\(wordPath)/id")
            try validateWordText(normalizeWordText ? EditingPrimitives.nfc(word.text) : word.text, at: "\(wordPath)/text")
            if let start = word.rawStart { try number(start, at: "\(wordPath)/rawStart") }
            if let end = word.rawEnd { try number(end, at: "\(wordPath)/rawEnd") }
            if let confidence = word.conf { try number(confidence, max: 1, at: "\(wordPath)/conf") }
            try text(word.speaker, max: 64, at: "\(wordPath)/speaker")
        }
    }

    static func validateWordText(_ value: String, at path: String) throws {
        try text(value, min: 1, max: EditingLimits.maxCorrectionScalars, at: path)
        guard EditingPrimitives.jsTrim(value) == value, Array(EditingPrimitives.nfc(value).unicodeScalars) == Array(value.unicodeScalars) else {
            try fail("invalid value", at: path)
        }
    }
}
