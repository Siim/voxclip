import SwiftUI
import VoxClipCore

func timelineFieldNumber(_ text: String) -> Double? {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "−", with: "-")
        .replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
    guard let number = Double(normalized), number.isFinite else { return nil }
    return number
}

struct TimelineDipDraft {
    var start: String
    var end: String
    var depth = "−12"

    init(length: Double) {
        start = String(format: "%.3f", length * 0.25)
        end = String(format: "%.3f", length * 0.75)
    }

    func values(for length: Double) -> (start: Double, end: Double, depth: Double)? {
        guard let start = timelineFieldNumber(start), let end = timelineFieldNumber(end),
              start >= 0, start < end, end <= length,
              let depth = timelineFieldNumber(depth), (-60..<0).contains(depth) else { return nil }
        return (start, end, depth)
    }

    func edit(on id: TimelineItemID, length: Double) -> TimelineEdit? {
        values(for: length).map { .dipGainOnItem(item: id, start: $0.start, end: $0.end, byDb: $0.depth) }
    }
}

@MainActor struct TimelineDipEditor: View {
    let length: Double
    let disabledReason: String?
    let apply: (TimelineDipDraft) -> Bool
    let close: () -> Void
    @State private var draft: TimelineDipDraft
    @FocusState private var focused: Field?
    private enum Field { case start, end, depth, apply }

    init(length: Double, disabledReason: String?, apply: @escaping (TimelineDipDraft) -> Bool, close: @escaping () -> Void) {
        self.length = length; self.disabledReason = disabledReason
        self.apply = apply; self.close = close
        _draft = State(initialValue: TimelineDipDraft(length: length))
    }

    var body: some View {
        ClipStyleFlowLayout(spacing: 6) {
            Text("Dip volume").fontWeight(.semibold)
            field("Start", .start, $draft.start, unit: "s")
            field("End", .end, $draft.end, unit: "s")
            field("Depth", .depth, $draft.depth, unit: "dB")
            HStack(spacing: 6) {
                Button("Apply") { if apply(draft) { close() } }
                    .accessibilityIdentifier("voxclip.timeline.dip.apply")
                    .focused($focused, equals: .apply)
                    .disabled(disabledReason != nil || !valid)
                Button("Cancel", action: close)
                    .accessibilityIdentifier("voxclip.timeline.dip.cancel")
                    .columnLayoutEvidence("timeline.dip.cancel")
            }
            if let disabledReason { Text(disabledReason).foregroundStyle(.secondary) }
            else if !valid { Text("Enter a range inside the item and a depth from −60 to below 0 dB.").foregroundStyle(.secondary) }
        }
        .controlSize(.small)
        .accessibilityElement(children: .contain).accessibilityLabel("Dip volume")
        .onAppear { focused = .start }
        .onExitCommand(perform: close)
    }

    private var valid: Bool { draft.values(for: length) != nil }

    private func field(_ label: String, _ field: Field, _ text: Binding<String>, unit: String) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: text).labelsHidden().monospacedDigit().frame(width: 65)
                .accessibilityLabel("Dip \(label.lowercased()) in \(unit == "s" ? "seconds from the start of the item" : "decibels")")
                .focused($focused, equals: field)
                .onSubmit {
                    switch field {
                    case .start: focused = .end
                    case .end: focused = .depth
                    case .depth, .apply: if valid { focused = .apply }
                    }
                }
            Text(unit).foregroundStyle(.secondary)
        }
    }
}
