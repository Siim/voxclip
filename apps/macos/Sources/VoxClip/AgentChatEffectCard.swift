import SwiftUI
import VoxClipCore

extension AgentChatViewModel {
    func effectCards(for turn: AgentTurn) -> [AgentEffectCard] {
        _ = editor.projectRevision
        return AgentEffectCard.cards(for: turn, in: editor.project)
    }
}

@MainActor struct AgentChatEffectCardView: View {
    let card: AgentEffectCard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(card.title, systemImage: icon).font(.callout.weight(.semibold))
                Spacer(minLength: 4)
                Text(card.state.rawValue.capitalized).font(.caption)
            }
            Text(range).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text(detail).font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var range: String { "\(timeLabel(card.start))–\(timeLabel(card.end))" }

    private func timeLabel(_ seconds: Double) -> String {
        String(format: "%d:%04.1f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }

    private var detail: String {
        if card.state == .undone { return "Removed from this turn. Use Edit › Redo to bring it back." }
        if let effect = card.effect {
            if effect.kind.isTracked {
                switch effect.tracking ?? .none {
                case .face: return "Tracks the face across \(range)"
                case .saliency: return "Tracks the moving subject across \(range)"
                case .none: return "Holds the box still across \(range)"
                }
            }
            if let text = effect.text, let position = effect.position { return "\(text) · \(ProjectEffectControls.positionName(position))" }
            if let sound = effect.sound { return "\(sound.title) · \(sound.source == .bundled ? "Bundled sound" : "Sound")" }
        }
        return card.motion == nil ? "Overlays the selected range" : "Pushes in on the selected range"
    }

    private var icon: String {
        switch card.effect?.kind {
        case .blur, .pixelate: "square.dashed"
        case .sticker: "face.smiling"
        case .sound: "waveform"
        case .title, .lowerThird: "textformat"
        default: "plus.magnifyingglass"
        }
    }
}
