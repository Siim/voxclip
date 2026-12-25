import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia

@MainActor struct ContextDemoPanel: View {
    @Bindable var session: ContextDemoSession
    let model: EditorModel
    @State private var choosingFolder = false
    @State private var choosingPicture = false

    var body: some View {
        panelContent
        .background(DesignValues.color("bg.window"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Context demonstration")
        .accessibilityIdentifier("voxclip.demo")
        .modifier(EditorPaneFocus(model: model, pane: .panel))
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { session.chooseProject(url) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // A picture dropped on the panel becomes the Image file starting point (spec/context-demo.md, "Your own picture").
            guard let url = urls.first, urls.count == 1, url.isFileURL, !session.busy,
                  let type = UTType(filenameExtension: url.pathExtension),
                  ContextDemoSession.pictureTypes.contains(where: { type.conforms(to: $0) }) else { return false }
            session.choosePicture(url)
            return true
        }
        .onChange(of: model.projectRevision) { _, _ in session.followEditor() }
        .onChange(of: model.selectedWordIDs) { _, _ in session.followEditor() }
        .onChange(of: model.selectedPauseIDs) { _, _ in session.followEditor() }
        .onChange(of: model.mediaResolved) { _, _ in session.followEditor() }
        .onChange(of: model.mediaUnreadable) { _, _ in session.followEditor() }
        .onChange(of: model.exporting) { _, _ in session.followEditor() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            session.becameActive()
        }
        .onExitCommand {
            if session.busy { session.cancel() } else { model.closeContextDemoJob() }
        }
        .onDisappear { if session.busy { session.cancel() } }
    }

    static let pageScriptsID = "voxclip.demo.pageScripts"
    static let pageScriptsHintID = "voxclip.demo.pageScripts.hint"

    private var panelContent: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Demonstrate the real thing").font(VCType.body.font(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 4)
                        Button("Close", systemImage: "xmark") { model.closeContextDemoJob() }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                            .accessibilityIdentifier("voxclip.demo.close")
                    }
                    Text("Record a webpage or one app window, or add your own picture, beside your narration. Your source voice continues underneath. Nothing is recorded or run until you review and start.")
                        .foregroundStyle(DesignValues.color("text.secondary"))
                    if !session.busy {
                        IllustrativeCutawaySection(model: model)
                        sourceFields
                    }
                    if let request = session.request {
                        ContextDemoReviewView(request: request, allowsPageScripts: session.allowsPageScripts)
                    }
                    if session.busy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(session.phase == .recording ? "Recording the reviewed window…"
                            : session.usesPicture ? "Preparing your picture…" : "Preparing a local capture review…")
                        }.accessibilityElement(children: .combine)
                    }
                    if let asset = session.selectedAsset, let url = session.previewURL {
                        ContextDemoResultPreview(url: url, trim: TimeRange(start: session.trimStart, end: session.trimEnd),
                                                 picture: session.showsPicture)
                            .id(asset.id)
                        ContextDemoTrimFields(session: session, asset: asset)
                    }
                    if let document = session.document {
                        let generated = Set(document.assets.filter(IllustrativeCutawayAssets.isGenerated).map(\.id))
                        let recordings = document.placements.filter { !generated.contains($0.assetId) }
                        if !recordings.isEmpty {
                            ContextDemoPlacementList(placements: recordings, selected: session.selectedPlacementID,
                                select: { session.selectPlacement($0) })
                        }
                    }
                    if let message = session.message, !message.isEmpty {
                        Text(message).foregroundStyle(DesignValues.color("text.secondary"))
                            .accessibilityIdentifier("voxclip.demo.message")
                    }
                }
                .font(VCType.callout.font())
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .columnLayoutEvidence("demo.scroll")
            .onChange(of: session.chatFills, initial: true) { _, _ in
                // Opened from the chat with a web address: the page JavaScript control and its chart line are in view.
                guard session.suggestsPageScripts else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(Self.pageScriptsHintID, anchor: .bottom)
                }
            }
            }
            footer
        }
    }

    private var sourceFields: some View {
        VStack(alignment: .leading, spacing: VCTokens.spacingGroupGap) {
            Picker("Starting point", selection: Binding(get: { session.startingPoint }, set: { session.chooseStartingPoint($0) })) {
                Text("Webpage URL").tag(ContextDemoSession.StartingPoint.webPage)
                Text("Image file").tag(ContextDemoSession.StartingPoint.picture)
                Text("Code project folder").tag(ContextDemoSession.StartingPoint.codeProject)
                Text("Running app window").tag(ContextDemoSession.StartingPoint.desktopApp)
            }
            .accessibilityIdentifier("voxclip.demo.targetKind")
            if session.usesPicture {
                Button(session.pictureName == nil ? "Choose Image…" : "Choose Another Image…") { choosingPicture = true }
                    .disabled(!session.canChoosePicture)
                    .accessibilityIdentifier("voxclip.demo.choosePicture")
                    .fileImporter(isPresented: $choosingPicture, allowedContentTypes: ContextDemoSession.pictureTypes,
                                  allowsMultipleSelection: false) { result in
                        if case .success(let urls) = result, let url = urls.first { session.choosePicture(url) }
                    }
                if let name = session.pictureName { Text(name).textSelection(.enabled) }
                Text("PNG, JPEG or HEIF, or drop a picture on this panel. The whole picture shows over your narration.")
                    .foregroundStyle(DesignValues.color("text.secondary"))
            }
            if !session.usesPicture, session.targetKind == .webPage {
                TextField("https://example.com", text: Binding(get: { session.urlText }, set: { session.setURL($0) }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Demonstration webpage URL")
                    .accessibilityIdentifier("voxclip.demo.url")
                ContextDemoWebActionSetupView(session: session)
            }
            // Only on Code project folder: a folder chosen earlier never shows beside Image file.
            if session.startingPoint == .codeProject {
                Button(session.projectURL == nil ? "Choose Project Folder…" : "Change Project Folder…") { choosingFolder = true }
                    .accessibilityIdentifier("voxclip.demo.chooseProject")
                    .columnLayoutEvidence("demo.project")
                if let url = session.projectURL { Text(url.path).textSelection(.enabled) }
                if session.projectURL != nil {
                    ContextDemoProjectSetupView(launch: session.projectLaunch, usePreviewURL: { session.useProjectPreviewURL($0) })
                }
            }
            if !session.usesPicture, session.targetKind != .webPage {
                windowPicker
                ContextDemoDesktopReviewView(session: session)
            }
            Stepper(value: Binding(get: { session.captureSeconds }, set: { session.setCaptureSeconds($0) }), in: 1...30, step: 1) {
                Text(session.usesPicture ? "Show for \(Int(session.captureSeconds)) seconds" : "Capture up to \(Int(session.captureSeconds)) seconds")
            }
            .accessibilityIdentifier("voxclip.demo.duration")
            if let range = session.chatRange {
                let clock = ContextDemoChatLink.clock
                Text(range.end.map { "From the chat: \(clock(range.start))–\(clock($0))." } ?? "From the chat: starts at \(clock(range.start)).")
                    .foregroundStyle(DesignValues.color("text.secondary"))
                    .accessibilityIdentifier("voxclip.demo.chatRange")
                if let problem = session.chatProblem {
                    // Never a silent fallback: the creator chooses the playhead instead.
                    Text(problem)
                        .foregroundStyle(DesignValues.color("text.secondary"))
                        .columnLayoutEvidence("demo.chatProblem", text: problem)
                    Button("Use the playhead") { session.useThePlayhead() }
                        .disabled(session.busy)
                        .accessibilityIdentifier("voxclip.demo.usePlayhead")
                }
            }
        }
    }

    private var windowPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !session.windows.isEmpty {
                Picker("Capture window", selection: Binding(get: { session.selectedWindowID ?? 0 }, set: {
                    session.chooseWindow($0 == 0 ? nil : $0)
                })) {
                    Text("Choose an exact window").tag(UInt32(0))
                    ForEach(session.windows) { window in
                        Text("\(window.applicationName) — \(window.windowTitle) (\(window.id))").tag(window.id)
                    }
                }
                .accessibilityIdentifier("voxclip.demo.window")
            }
            if session.loadingWindows {
                Text("Reading available app windows…")
            }
            Button("Refresh App Windows", action: session.refreshWindows)
                .disabled(!session.canRefreshWindows)
                .accessibilityIdentifier("voxclip.demo.refreshWindows")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reason = session.unavailableReason {
                Text(reason).foregroundStyle(DesignValues.color("text.secondary"))
                    .accessibilityIdentifier("voxclip.demo.unavailable")
            } else if let reason = session.placementReason {
                Text(reason).foregroundStyle(DesignValues.color("text.secondary"))
                    .accessibilityIdentifier("voxclip.demo.invalidPlacement")
            } else if !session.busy, !session.canReview, session.request == nil, session.selectedAsset == nil, let reason = session.inputReason {
                Text(reason).foregroundStyle(DesignValues.color("text.secondary"))
            }
            if !session.waitingForDesktopInspection, let notice = session.permissionNotice {
                ContextDemoPermissionRow(notice: notice)
            }
            VStack(alignment: .leading, spacing: 8) {
                if session.busy {
                    HStack(spacing: 8) {
                    Button("Cancel", action: session.cancel).keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("voxclip.demo.cancel")
                    if session.phase == .recording {
                        Button("Finish Recording", action: session.finishRecording)
                            .accessibilityIdentifier("voxclip.demo.finish")
                    }
                    }
                } else {
                    HStack(spacing: 8) {
                    if session.selectedPlacementID != nil {
                        Menu("Demonstration") {
                            Button("Record Replacement…", action: session.replaceSelected)
                            Button("Remove from Narration", role: .destructive) { session.removeSelected() }
                        }
                        .accessibilityIdentifier("voxclip.demo.placementActions")
                    }
                    if session.selectedAsset != nil {
                        Button("New Capture", action: session.newCapture)
                            .accessibilityIdentifier("voxclip.demo.newCapture")
                    }
                    }
                    if session.phase == .ready {
                        Button("Start Recording", action: session.start).buttonStyle(.borderedProminent)
                            .disabled(!session.canStart)
                            .accessibilityIdentifier("voxclip.demo.start")
                    } else if session.canApply {
                        Button(session.recordedAsset == nil ? (session.showsPicture ? "Apply Changes" : "Apply Trim")
                               : session.selectedPlacementID == nil ? "Place Beside Narration" : "Replace Demonstration") {
                            session.apply()
                        }.buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: [.command])
                            .accessibilityIdentifier("voxclip.demo.apply")
                    } else if session.showsReview {
                        Button("Review Capture", action: session.review)
                            .disabled(!session.canReview)
                            .accessibilityIdentifier("voxclip.demo.review")
                    }
                }
            }
        }
        .font(VCType.callout.font())
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(DesignValues.color("line.default")).frame(height: 1) }
    }
}

struct ContextDemoPermissionRow: View {
    let notice: ContextDemoSession.PermissionNotice
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(notice.reason).foregroundStyle(DesignValues.color("text.secondary"))
            Button(notice.title) { openURL(notice.url) }
                .accessibilityIdentifier("voxclip.demo.permission.\(notice.permission.rawValue).settings")
        }
    }
}

private struct ContextDemoReviewView: View {
    let request: ContextDemoCaptureRequest
    let allowsPageScripts: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review actual capture and actions").font(VCType.body.font(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(request.target.displayName).textSelection(.enabled)
            Text(request.target.locator).foregroundStyle(DesignValues.color("text.secondary")).textSelection(.enabled)
            if request.target.kind == .webPage {
                Text(ContextDemoBrowserSession.pageScriptNotice(allowsPageScripts: allowsPageScripts))
                    .foregroundStyle(DesignValues.color("text.secondary"))
            }
            ForEach(request.actions) { action in
                Label(action.summary, systemImage: "checklist")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Local video only · up to 30 fps · no capture audio · review before placement")
                .foregroundStyle(DesignValues.color("text.tertiary"))
        }
        .accessibilityIdentifier("voxclip.demo.captureReview")
    }
}

@MainActor private struct ContextDemoTrimFields: View {
    @Bindable var session: ContextDemoSession
    let asset: ContextDemoAsset
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ContextDemoOwnPicture.isPicture(asset.target) {
                // The creator's own picture: one still, so only how long it shows and where.
                Text("Review and place your picture").font(VCType.body.font(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("\(asset.pixelWidth) × \(asset.pixelHeight) · shown whole")
                field("Length (seconds)", value: session.trimEnd) { session.setTrim(start: 0, end: $0, editedStart: session.editedStart) }
            } else {
                Text("Review and trim recorded result").font(VCType.body.font(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("\(asset.pixelWidth) × \(asset.pixelHeight) · \(asset.durationSeconds.formatted(.number.precision(.fractionLength(2)))) seconds · capture audio muted")
                field("Capture in (seconds)", value: session.trimStart) { session.setTrim(start: $0, end: session.trimEnd, editedStart: session.editedStart) }
                field("Capture out (seconds)", value: session.trimEnd) { session.setTrim(start: session.trimStart, end: $0, editedStart: session.editedStart) }
            }
            field("Narration position (edited seconds)", value: session.editedStart) { session.setTrim(start: session.trimStart, end: session.trimEnd, editedStart: $0) }
            Text("Trim changes are a draft until Apply and snap to the narration sample grid. Placement never cuts or replaces your source narration. Undo restores the entire change.")
                .foregroundStyle(DesignValues.color("text.secondary"))
        }
    }
    private func field(_ title: String, value: Double, set: @escaping @MainActor @Sendable (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextField(title, value: Binding(get: { value }, set: { set($0) }), format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder).accessibilityLabel(title)
        }
    }
}

private struct ContextDemoPlacementList: View {
    let placements: [ContextDemoPlacement]
    let selected: String?
    let select: @MainActor @Sendable (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Placed demonstrations").font(VCType.body.font(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(placements) { placement in
                Button { select(placement.id) } label: {
                    Label("\(placement.editedStartSeconds.formatted(.number.precision(.fractionLength(2))))–\(placement.editedEndSeconds.formatted(.number.precision(.fractionLength(2)))) seconds",
                        systemImage: placement.id == selected ? "checkmark.circle.fill" : "play.rectangle")
                }
                .accessibilityLabel("Preview and trim demonstration at \(placement.editedStartSeconds.formatted()) edited seconds")
            }
        }
    }
}

@MainActor private struct ContextDemoResultPreview: View {
    let url: URL
    let trim: TimeRange
    var picture = false
    @State private var player = AVPlayer()
    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(16 / 9, contentMode: .fit)
            .accessibilityLabel(picture ? "Your picture" : "Recorded demonstration preview, capture audio muted")
            .onAppear {
                player.isMuted = true
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                updateTrim()
            }
            .onChange(of: trim) { _, _ in player.pause(); updateTrim() }
            .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }
    private func updateTrim() {
        guard trim.start.isFinite, trim.end.isFinite, trim.start >= 0, trim.end > trim.start else { return }
        let start = CMTime(seconds: trim.start, preferredTimescale: 48_000)
        player.currentItem?.reversePlaybackEndTime = start
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: trim.end, preferredTimescale: 48_000)
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
    }
}
