import AppKit
import VoxClipCore

struct TranscriptAgentMark: Equatable {
    let agent: String
    var cut = false
    var parts: [Int] = []

    var accessibilityStates: [String] { parts.map { "part \($0)" } + ["pending, from \(agent)"] }

    @MainActor static func pill(_ number: Int, font: NSFont) -> NSAttributedString {
        let tint = DesignValues.nsColor("ai.tint")
        let label = NSAttributedString(string: "part \(number)", attributes: [
            .font: NSFont.systemFont(ofSize: max(9, font.pointSize * 0.63), weight: .semibold),
            .foregroundColor: tint
        ])
        let textSize = label.size()
        let size = CGSize(width: ceil(textSize.width) + 10, height: ceil(textSize.height) + 2)
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: size, flipped: false) { rect in
            tint.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            label.draw(at: CGPoint(x: 5, y: (rect.height - textSize.height) / 2))
            return true
        }
        attachment.bounds = CGRect(x: 0, y: (font.xHeight - size.height) / 2, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }
}

extension AgentChange {
    func changedIDs(at path: String) -> Set<String> {
        guard let entry = patch.first(where: { $0.path == path }) else { return [] }
        func strings(_ value: JSONValue) -> Set<String> {
            guard case .array(let array) = value else { return [] }
            return Set(array.compactMap { if case .string(let value) = $0 { return value }; return nil })
        }
        return strings(entry.before).symmetricDifference(strings(entry.after))
    }

    var changedCorrectionIDs: [String] {
        let prefix = "/edits/corrections/"
        return patch.filter { $0.path.hasPrefix(prefix) }.map {
            String($0.path.dropFirst(prefix.count))
                .replacingOccurrences(of: "~3", with: "]").replacingOccurrences(of: "~2", with: "[")
                .replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }
}

extension EditorModel {
    func transcriptAgentMarks() -> [String: TranscriptAgentMark] {
        let turns = (project.agentThread?.turns ?? []).filter { $0.state != .queued && $0.isPending }
        guard !turns.isEmpty else { return [:] }
        let project = project
        let words = words, index = wordIndex
        let cuts = cutWordIDs
        var marks: [String: TranscriptAgentMark] = [:]
        func mark(_ id: String, agent: String, cut: Bool = false, part: Int? = nil) {
            var value = marks[id] ?? TranscriptAgentMark(agent: agent)
            value.cut = cut || value.cut
            if let part, !value.parts.contains(part) { value.parts.append(part) }
            marks[id] = value
        }
        func markWords(_ first: String, _ last: String, agent: String) {
            guard let start = index[first], let end = index[last], start <= end else { return }
            for word in words[start...end] { mark(word.id, agent: agent) }
        }
        for turn in turns.reversed() {
            let agent = turn.displayAgent
            for change in turn.changes.reversed() where change.state == .applied {
                for id in change.changedIDs(at: "/edits/cutWordIds") {
                    mark(id, agent: agent, cut: cuts.contains(id))
                }
                for id in change.changedCorrectionIDs { mark(id, agent: agent) }
                for clip in project.edits.clips where change.touches("/edits/clips", id: clip.id) {
                    for (position, part) in (clip.parts ?? []).enumerated() where change.touchesPart(part, in: clip) {
                        markWords(part.startWordId, part.endWordId, agent: agent)
                        if activeClip == nil || activeClip?.id == clip.id { mark(part.startWordId, agent: agent, part: position + 1) }
                    }
                }
                for segment in project.voiceLab.segments where segment.enabled && change.touches("/voiceLab/segments", id: segment.id) {
                    markWords(segment.replace.firstWordId, segment.replace.lastWordId, agent: agent)
                }
            }
        }
        return marks
    }
}
