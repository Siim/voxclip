import AppKit
import SwiftUI
import VoxClipCore

enum HomeFileAction: CaseIterable {
    case importVideo, openProject

    var title: String {
        switch self {
        case .importVideo: "Import video…"
        case .openProject: "Open project…"
        }
    }

    func perform(using choose: (_ projectsOnly: Bool, _ moviesOnly: Bool) -> Void) {
        switch self {
        case .importVideo: choose(false, true)
        case .openProject: choose(true, false)
        }
    }
}

/// First run (no projects) on Home (design.md §7, issue #151, mockup frame 07).
@MainActor struct HomeStartView: View {
    struct Step: Equatable {
        let number: String
        let title: String
        let detail: String
    }

    let dropTargeted: Bool
    let connectorReady: Bool
    let choose: (HomeFileAction) -> Void

    static let eyebrow = "VoxClip Home"
    static let headline = "Drop a video. Get a post."
    static let promise = "Start with one take. You keep control of the cut."
    static let bringFootageEyebrow = "01 / Source video"
    static let bringFootageTitle = "Bring your footage."
    static let bringFootageDetail = "Drop a video or folder here, or choose a movie from your computer."
    static let formats = "MOV, MP4, M4V"
    static let stepsTitle = "From take to clip"
    static let steps: [Step] = [
        Step(number: "01", title: "Import a take", detail: "Start from the recording you already have."),
        Step(number: "02", title: "Review the cut", detail: "Play through the edit and adjust the parts you want."),
        Step(number: "03", title: "Export a clip", detail: "Choose a format and save your finished video."),
    ]
    static let claudeTitle = "Claude does it all"
    static let claudeDetail = "In Claude mode, Claude picks the structure and makes the first cut. Review it before you post."

    private var secondary: Color { DesignValues.color("text.secondary") }
    private var primary: Color { DesignValues.color("text.primary") }

    static func dropPrompt(targeted: Bool) -> (title: String, detail: String)? {
        targeted ? ("Drop your source video", "Import the take · MOV, MP4, M4V.") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            header
            bringFootageCard
            stepsStrip
            claudeBanner
            Label("Media and edits stay on this Mac", systemImage: "lock")
                .font(.system(size: 11))
                .foregroundStyle(secondary)
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 16) {
                headerText
                Spacer(minLength: 12)
                openProjectButton
            }
            VStack(alignment: .leading, spacing: 12) {
                headerText
                openProjectButton
            }
        }
    }

    private var headerText: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeEyebrow(text: Self.eyebrow)
            Text(Self.headline)
                .font(.system(size: 40, weight: .bold))
                .tracking(-1.4)
                .foregroundStyle(primary)
                .accessibilityAddTraits(.isHeader)
            Text(Self.promise)
                .font(.system(size: 13))
                .foregroundStyle(secondary)
        }
    }

    private var openProjectButton: some View {
        Button { choose(.openProject) } label: {
            Label(HomeFileAction.openProject.title, systemImage: "folder")
        }
        .buttonStyle(.bordered)
        .fixedSize()
    }

    private var bringFootageCard: some View {
        let strokeColor = dropTargeted ? DesignValues.accentText : DesignValues.color("line.edge")
        let borderStyle = dropTargeted ? StrokeStyle(lineWidth: 2, dash: [6, 4]) : StrokeStyle(lineWidth: 1)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                exampleStill
                    .frame(minWidth: 340, maxWidth: 520, minHeight: 276, maxHeight: 296)
                footageCopy
                    .frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 0) {
                exampleStill
                    .frame(height: 240)
                footageCopy
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DesignValues.color("bg.window"))
        .clipShape(.rect(cornerRadius: VCTokens.radiusLg))
        .overlay {
            RoundedRectangle(cornerRadius: VCTokens.radiusLg)
                .strokeBorder(strokeColor, style: borderStyle)
        }
        .accessibilityElement(children: .contain)
    }

    private var exampleStill: some View {
        ZStack {
            DesignValues.color("stage")
            exampleImage
                .accessibilityLabel("Photo of a fictional creator speaking to camera in a sunlit room")
            LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
                .accessibilityHidden(true)
            if let prompt = Self.dropPrompt(targeted: dropTargeted) {
                dropPromptOverlay(prompt)
            }
        }
        .clipped()
        .overlay(alignment: .bottomLeading) {
            MediaChip(text: "EXAMPLE FOOTAGE", icon: "film")
                .padding(12)
        }
    }

    @ViewBuilder private var exampleImage: some View {
        if let image = Self.resolvedExampleImage() {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        } else {
            Image("HomeSource")
                .resizable()
                .scaledToFill()
        }
    }

    private static func resolvedExampleImage() -> NSImage? {
        if let bundled = NSImage(named: "HomeSource") { return bundled }
        #if DEBUG
        if let shared = try? SharedResources.locate().root {
            let asset = shared.deletingLastPathComponent()
                .appendingPathComponent("apps/macos/Resources/HomeArt.xcassets/HomeSource.imageset/HomeSource@2x.png")
            if let loaded = NSImage(contentsOf: asset) { return loaded }
        }
        #endif
        return nil
    }

    private func dropPromptOverlay(_ prompt: (title: String, detail: String)) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(primary)
                Text(prompt.detail).font(.system(size: 11)).foregroundStyle(secondary)
            }
        } icon: {
            Image(systemName: "square.and.arrow.down").foregroundStyle(DesignValues.accentText)
        }
        .padding(12)
        .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(DesignValues.accentText, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        }
        .accessibilityElement(children: .combine)
    }

    private var footageCopy: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Self.bringFootageEyebrow)
                .textCase(.uppercase)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.55)
                .foregroundStyle(secondary)
            Text(Self.bringFootageTitle)
                .font(.system(size: 26, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(primary)
                .accessibilityAddTraits(.isHeader)
            Text(Self.bringFootageDetail)
                .font(.system(size: 13))
                .foregroundStyle(secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button { choose(.importVideo) } label: {
                Label(HomeFileAction.importVideo.title, systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .help("Import video (⌘O)")
            .padding(.top, 4)
            Text(Self.formats)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
        }
        .padding(28)
    }

    private var stepsStrip: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(Self.stepsTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(primary)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    ForEach(Self.steps, id: \.number) { step in
                        stepColumn(step).frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                    }
                }
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Self.steps, id: \.number) { step in
                        stepColumn(step).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func stepColumn(_ step: Step) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle()
                .fill(DesignValues.color("line.default"))
                .frame(height: 1)
                .padding(.bottom, 6)
            Text(step.number)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(DesignValues.color("tint.text"))
            Text(step.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(primary)
            Text(step.detail)
                .font(.system(size: 12))
                .foregroundStyle(secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var claudeBanner: some View {
        HStack(spacing: 10) {
            Label(Self.claudeTitle, systemImage: "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(primary)
                .fixedSize()
            Text(Self.claudeDetail)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Text(connectorReady ? "Connected" : "Connect to enable")
                .font(.system(size: 10))
                .foregroundStyle(secondary)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(DesignValues.color("bg.sunken"), in: .rect(cornerRadius: 4))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(DesignValues.color("line.edge"))
        }
    }
}

/// Shared uppercase eyebrow with accessible normal-case title ("VoxClip Home").
@MainActor struct HomeEyebrow: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "film")
                .font(.system(size: 11, weight: .semibold))
                .accessibilityHidden(true)
            Text(text)
                .textCase(.uppercase)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.55)
        }
        .foregroundStyle(DesignValues.color("text.secondary"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}
