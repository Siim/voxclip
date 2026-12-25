import Foundation

/// What the chat's **Open Context Demo** link fills in (spec/agent-chat-proposals.md, "Open Context Demo"): a web address only
/// when the creator wrote it, and a time range the chat gives on the open clip's clock, which the panel uses on the full edited
/// narration.
public enum ContextDemoChatLink {
    /// The longest range a link may fill in: the panel's longest capture.
    public static let maximumSeconds: Double = 30

    /// The messages the creator wrote in this chat: the text of each request they typed or pasted in the composer
    /// (`writtenByCreator`), earlier turns' and this one's, and the steers they typed into this run. Text an answer button or a
    /// chip sent is the model's or the app's, even after it waited in the queue, and a request reloaded from the file or the
    /// saved queue can't be told apart, so neither counts (a taken steer is not saved, so earlier steers are gone too). Never
    /// the agent's summaries, questions or labels, a run entry such as Find Clips, the transcript, pages, skills or tool results.
    public static func creatorMessages(thread: AgentThread?, request: AgentTurn.Request, steers: [AgentTurn.Request]) -> [String] {
        ((thread?.turns ?? []).filter { $0.kind == .agent }.map(\.request) + [request] + steers).filter(\.writtenByCreator).map(\.text)
    }

    /// Whether `address` is one the creator wrote in one of `messages`: exactly one of `addresses(in:)`, scalar for scalar
    /// with no Unicode normalising, or one written without its scheme with https:// or http:// in front. An address from the
    /// transcript, a page, a skill or the model is not in the creator's messages, so it never counts.
    public static func isCreators(_ address: String, in messages: [String]) -> Bool {
        let given = Array(address.unicodeScalars)
        guard !given.isEmpty else { return false }
        return addresses(in: messages.joined(separator: "\n")).contains { written in
            let scalars = Array(written.unicodeScalars)
            if scalars == given { return true }
            return scheme(of: scalars) == nil && ["https://", "http://"].contains { Array($0.unicodeScalars) + scalars == given }
        }
    }

    /// The one answer to which addresses the creator wrote in `text`, in order and once each (scalar for scalar). Each word
    /// between Unicode white space is taken as written, then only the punctuation around it goes: leading `( [ { < " ' “ ‘ «`,
    /// trailing `. , ; : ! ? " ' ” ’ »`, and a trailing `) ] } >` only when the word has more of it than of its opening
    /// bracket, so a bracket that belongs to the address stays. What is left counts when it starts with https:// or http://
    /// (ASCII letters in any case) and names a host, or without a scheme when its host is an IPv4 address or dotted (two or
    /// more labels of letters, digits or hyphens, the last at least two long and not all digits). A plain word never counts.
    /// An IPv6 host needs the scheme: its leading `[` reads as punctuation.
    /// At most 2048 Unicode scalars. Shared vectors: `shared/fixtures/agent-chat/creator-addresses.json`.
    public static func addresses(in text: String) -> [String] {
        var seen = Set<[Unicode.Scalar]>()
        var found: [String] = []
        var word: [Unicode.Scalar] = []
        func take() {
            defer { word = [] }
            let token = trimmed(word)
            guard (1...2048).contains(token.count), isAddress(token), seen.insert(token).inserted else { return }
            found.append(String(String.UnicodeScalarView(token)))
        }
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace { take() } else { word.append(scalar) }
        }
        take()
        return found
    }

    private static let leading = Set("([{<\"'“‘«".unicodeScalars)
    private static let trailing = Set(".,;:!?\"'”’»".unicodeScalars)
    private static let closers: [Unicode.Scalar: Unicode.Scalar] = [")": "(", "]": "[", "}": "{", ">": "<"]

    private static func trimmed(_ word: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var token = word[...]
        while let first = token.first, leading.contains(first) { token = token.dropFirst() }
        while let last = token.last {
            if trailing.contains(last) { token = token.dropLast(); continue }
            guard let opener = closers[last], token.filter({ $0 == last }).count > token.filter({ $0 == opener }).count else { break }
            token = token.dropLast()
        }
        return Array(token)
    }

    /// The length of the token's https:// or http:// prefix, ASCII letters in any case, or nil.
    private static func scheme(of token: [Unicode.Scalar]) -> Int? {
        func lower(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
            (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
        }
        for prefix in ["https://", "http://"] {
            let expected = Array(prefix.unicodeScalars)
            if token.count >= expected.count, zip(token, expected).allSatisfy({ lower($0) == $1 }) { return expected.count }
        }
        return nil
    }

    private static func isAddress(_ token: [Unicode.Scalar]) -> Bool {
        let schemeLength = scheme(of: token)
        let rest = token.dropFirst(schemeLength ?? 0)
        let authority = rest.prefix { !"/?#".unicodeScalars.contains($0) }
        if schemeLength != nil {
            // With a scheme, any host: the address policy decides the rest.
            let host = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? []
            return !host.isEmpty && host.first != ":"
        }
        // Without one, never a sign-in, another scheme or a plain word.
        guard !authority.contains("@"), !containsSchemeMark(token) else { return false }
        var host = authority[...]
        if let colon = host.firstIndex(of: ":") {
            guard isPort(host[colon...]) else { return false }
            host = host[..<colon]
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return false }
        if labels.count == 4, labels.allSatisfy(isOctet) { return true }
        guard labels.allSatisfy(isLabel), let last = labels.last, last.count >= 2, !last.allSatisfy(isDigit) else { return false }
        return true
    }

    /// A host label: ASCII letters, digits and inner hyphens, or any non-ASCII scalar (an international name).
    private static func isLabel(_ label: ArraySlice<Unicode.Scalar>) -> Bool {
        guard label.first != "-", label.last != "-" else { return false }
        return label.allSatisfy { scalar in
            let value = scalar.value
            return isDigit(scalar) || (65...90).contains(value) || (97...122).contains(value) || value == 45 || value >= 0x80
        }
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { (48...57).contains(scalar.value) }
    private static func isOctet(_ label: ArraySlice<Unicode.Scalar>) -> Bool {
        label.count <= 3 && label.allSatisfy(isDigit) && label.reduce(0) { $0 * 10 + Int($1.value - 48) } <= 255
    }
    private static func isPort(_ text: ArraySlice<Unicode.Scalar>) -> Bool {
        text.isEmpty || (text.first == ":" && text.count >= 2 && text.dropFirst().allSatisfy(isDigit))
    }
    private static func containsSchemeMark(_ token: [Unicode.Scalar]) -> Bool {
        let mark = Array("://".unicodeScalars)
        return token.count >= mark.count && (0...(token.count - mark.count)).contains { Array(token[$0..<$0 + mark.count]) == mark }
    }

    /// Where a range from the chat goes on the full edited narration, or why it can't go anywhere.
    public enum Placement: Equatable, Sendable {
        /// The position, and the length for a range with an end (nil once the creator picked a duration).
        case usable(position: Double, length: Double?)
        /// One plain sentence with a way on.
        case unusable(String)
    }

    /// Why times from a request whose clock isn't known place nothing (review 3c, `AgentTurn.Link.unknownClockRange`).
    public static let unknownClock = "Which clip the chat's times are on isn't known for this request, so they can't be placed. Use the playhead."
    /// The reason for a clip that preview and export can't draw Context demo over.
    public static let unrenderable = "This clip plays parts out of order or with gaps, which Context demo can't draw over yet. Open Full Take to place it there."

    /// The one way from a range on a clip's clock (the full take's with no clip) to the full edited narration (review 2c). The
    /// clip must still be in the project, and preview and export must be able to draw Context demo over it
    /// (`RenderCallerInputs.contextDemoScope`), so its clock runs straight through the narration from where the clip starts.
    /// The clip ends where its last kept part ends: an end past it is cut there, and a start at or after it is a reason, as are
    /// an empty range and a removed clip. Never a silent fallback to the playhead. At most `maximumSeconds` long.
    public static func placement(project: Project, clipID: String?, start: Double, end: Double?) -> Placement {
        guard start.isFinite, start >= 0, end.map({ $0.isFinite && $0 > start }) ?? true else {
            return .unusable("The chat's time range is empty. Use the playhead.")
        }
        if let clipID, !project.edits.clips.contains(where: { $0.id == clipID }) {
            return .unusable("The clip this link was made for has been removed. Use the playhead.")
        }
        let scope: TimeRange, clip: RenderTimeline
        do { (scope, clip, _, _) = try RenderCallerInputs.contextDemoScope(project: project, clipID: clipID) }
        catch { return .unusable(clipID == nil ? "Context demo can't match this narration right now. Use the playhead." : unrenderable) }
        // The clip's own length, on its sample grid: the end of its last kept part.
        let duration = clip.duration
        guard (duration - start) * clip.sampleRate >= 1 else {
            return .unusable("\(clock(start)) is past the end of \(clipID == nil ? "Full Take" : "this clip"), which is \(clock(duration)) long. Use the playhead.")
        }
        return .usable(position: scope.start + start, length: end.map { min(min($0, duration) - start, maximumSeconds) })
    }

    /// m:ss, as the chat writes times.
    public static func clock(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }
}
