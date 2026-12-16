import SwiftUI
import VoxClipCore

@MainActor struct FindClipsForm: View {
    @Bindable var model: EditorModel
    @State private var status: ConnectorStatus?
    @FocusState private var noteFocused: Bool

    private var canRun: Bool {
        !model.words.isEmpty && model.findConnector != nil && !model.finding
    }

    var body: some View {
        let connector = model.findConnector
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Find clips in this take").font(.headline)
                Spacer()
                Button("Close") { model.showFindClips = false }
            }
            if let connector {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Connector").foregroundStyle(DesignValues.color("text.secondary"))
                        Text("\(connector.label) ·")
                        Text("●").foregroundStyle(DesignValues.color(status == .ready ? "status.success" : "status.warning")).accessibilityHidden(true)
                        Text(Self.statusText(status))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("clipConnectorStatus")
                    Spacer(minLength: 8)
                    Button("Change…") { model.showFindClips = false; openVoxClipSettings(pane: "ai") }.buttonStyle(.borderless).foregroundStyle(DesignValues.accentText)
                    if status != nil && status != .ready {
                        Button("Retry") { Task { status = await model.app.connectorStatus(connector) } }
                    }
                }
                .font(.callout)
            } else {
                HStack {
                    Text("Choose a connector in AI settings.")
                    Spacer()
                    Button("Choose…") { model.showFindClips = false; openVoxClipSettings(pane: "ai") }
                }.font(.callout)
            }
            TextField("Anything specific? (optional)", text: $model.instruction, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...4)
                .focused($noteFocused)
                .onAppear { noteFocused = true }
                .onSubmit { run() }
                .onChange(of: model.instruction) { _, value in
                    if value.utf16.count > EditorModel.findClipsNoteLimit { model.instruction = EditorModel.normalizedFindClipsNote(value) }
                }
            Text(Self.footnote(connector, serverHost: connector.flatMap { model.app.localServerHost($0) }))
                .font(.caption).foregroundStyle(DesignValues.color("text.secondary"))
            if model.hasThinTranscript {
                Text(ClaudeModeBlocker.thinTranscript.reason)
                    .font(.caption).foregroundStyle(DesignValues.color("text.secondary"))
                    .fixedSize(horizontal: false, vertical: true)
                if !model.transcription.spotTargets().isEmpty {
                    Button(model.transcription.spotActionTitle()) { model.transcription.retrySpots() }
                        .buttonStyle(.borderedProminent).disabled(!model.transcription.canTranscribeSpots)
                }
                Button(ClaudeModeBlocker.thinTranscript.action) {
                    model.showFindClips = false
                    model.openRetranscription()
                }
                Button("Continue anyway") { run(allowThinTranscript: true) }.disabled(!canRun)
            }
            HStack {
                Spacer()
                Button("Find Clips") { run() }.disabled(!canRun || model.hasThinTranscript).accessibilityIdentifier("findClipsAction")
            }
        }
        .padding(16)
        .task(id: "\(model.app.string("llm.connector")):\(model.app.connectorReadinessRevision)") {
            status = nil
            let id = model.app.string("llm.connector"), revision = model.app.connectorReadinessRevision
            guard let provider = model.findConnector else { return }
            let found = await model.app.connectorStatus(provider)
            guard !Task.isCancelled, revision == model.app.connectorReadinessRevision, id == model.app.string("llm.connector") else { return }
            status = found
        }
    }

    private func run(allowThinTranscript: Bool = false) {
        guard canRun, allowThinTranscript || !model.hasThinTranscript else { return }
        if allowThinTranscript { model.continueFindClipsDespiteThinTranscript() }
        else {
            model.showFindClips = false
            model.findClips()
        }
    }

    /// The connector line's status (design §6.2).
    static func statusText(_ status: ConnectorStatus?) -> String {
        switch status {
        case .ready: "Ready"
        case .needsKey: "Key missing"
        case .notRunning: "Not running"
        case .cliMissing: "Not found"
        case .cliSignedOut: "Not signed in"
        case .cliTooOld: "Too old"
        case .noModels: "No model loaded"
        case .unavailable: "Unavailable"
        case nil, .cancelled: "Checking…"
        }
    }

    static func footnote(_ connector: ProviderChoice?, serverHost: String?) -> String {
        if let serverHost { return "Sends transcript text with word numbers to \(serverHost). No audio or video." }
        return connector?.group == "local" ? "Runs on this Mac. Nothing leaves it." : "Sends transcript text with word numbers. No audio or video."
    }
}
