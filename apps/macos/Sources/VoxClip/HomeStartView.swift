import SwiftUI

enum HomeFileAction: CaseIterable {
    case importVideo, openProject

    var title: String {
        switch self {
        case .importVideo: "Import Video…"
        case .openProject: "Open Project…"
        }
    }

    func perform(using choose: (_ projectsOnly: Bool, _ moviesOnly: Bool) -> Void) {
        switch self {
        case .importVideo: choose(false, true)
        case .openProject: choose(true, false)
        }
    }
}

@MainActor struct HomeFileButtons: View {
    let choose: (HomeFileAction) -> Void
    var showsShortcut = false

    var body: some View {
        HStack(spacing: VCTokens.spacing4) {
            if showsShortcut { openButton }
            importButton
            if !showsShortcut { openButton }
        }
        .controlSize(showsShortcut ? .regular : .large).buttonBorderShape(showsShortcut ? .roundedRectangle : .capsule)
        .fixedSize()
    }

    private var importButton: some View {
        Button { choose(.importVideo) } label: {
            HStack(spacing: 6) {
                if showsShortcut { Image(systemName: "square.and.arrow.down").accessibilityHidden(true) }
                Text(HomeFileAction.importVideo.title)
                if showsShortcut {
                    Text("⌘O").font(.system(size: 10, design: .monospaced)).accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.borderedProminent).help("Import Video (⌘O)")
    }

    private var openButton: some View {
        Button(HomeFileAction.openProject.title) { choose(.openProject) }.buttonStyle(.bordered)
    }
}

@MainActor struct HomeStartView: View {
    let dropTargeted: Bool
    let connectorReady: Bool
    let choose: (HomeFileAction) -> Void

    static let headline = "Drop a video. Get a postable clip."
    static let promise = "Claude chooses the format. You keep control of the cut."
    static let formats = "Drop a video or folder · MOV, MP4, M4V"
    static let claudeTitle = "Claude does it all"
    static let claudeDetail = "In Claude mode, Claude picks the structure and makes the first cut. Review it before you post."
    private let stageHeight: CGFloat = 280
    private var secondary: Color { DesignValues.color("text.secondary") }

    static func dropPrompt(targeted: Bool) -> (title: String, detail: String)? {
        targeted ? ("Drop your source video", "Import the take · MOV, MP4, M4V.") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 16) {
                    intro.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    actions
                }
                VStack(alignment: .leading, spacing: 12) { intro; actions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    sourcePanel.frame(minWidth: 350, idealWidth: 490, maxWidth: .infinity)
                    arrow
                    clipPanel.frame(minWidth: 282, idealWidth: 350, maxWidth: 410)
                }
                VStack(spacing: 8) { sourcePanel; arrow.rotationEffect(.degrees(90)); clipPanel }
            }
            claudeBanner
        }
    }

    private var actions: some View { HomeFileButtons(choose: choose, showsShortcut: true) }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("VoxClip Home", systemImage: "film").font(.system(size: 11, weight: .semibold)).foregroundStyle(secondary)
            Text(Self.headline).font(.system(size: 50, weight: .bold)).tracking(-2.2)
                .accessibilityAddTraits(.isHeader)
            Text(Self.promise).font(.system(size: 13)).foregroundStyle(secondary)
        }
        .frame(minHeight: 94, alignment: .bottomLeading)
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").font(.system(size: 23, weight: .medium))
            .foregroundStyle(DesignValues.accentText).frame(width: 36, height: 30).accessibilityHidden(true)
    }

    private var sourcePanel: some View {
        panel("01 / Source video", example: "Example · Desk interview", title: "One full take", detail: Self.formats) {
            GeometryReader { geometry in
                let width = min(geometry.size.width, stageHeight * 16 / 9)
                let height = width * 9 / 16
                ZStack {
                    Color.black.opacity(0.9)
                    sourceFrame(width: width, height: height)
                    if let prompt = Self.dropPrompt(targeted: dropTargeted) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(prompt.title).font(.system(size: 13, weight: .semibold))
                                Text(prompt.detail).font(.system(size: 11)).foregroundStyle(secondary)
                            }
                        } icon: { Image(systemName: "square.and.arrow.down").foregroundStyle(DesignValues.accentText) }
                        .padding(12)
                        .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignValues.accentText, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(height: stageHeight)
            .clipShape(.rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(dropTargeted ? DesignValues.accentText : DesignValues.color("line.strong"), style: StrokeStyle(lineWidth: dropTargeted ? 2 : 1, dash: [6, 4])))
        }
    }

    private func sourceFrame(width: CGFloat, height: CGFloat) -> some View {
        Image("HomeSource").resizable().frame(width: width, height: height)
            .accessibilityLabel("Illustration of a fictional creator speaking into a microphone in a warmly lit studio")
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom).accessibilityHidden(true) }
            .overlay {
                let cropHeight = height * 0.88
                RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.7))
                    .frame(width: cropHeight * 9 / 16, height: cropHeight).accessibilityHidden(true)
            }
            .overlay(alignment: .topLeading) {
                Label("Drop your video here", systemImage: "square.and.arrow.down")
                    .font(.system(size: 10, weight: .medium)).padding(6)
                    .foregroundStyle(.white).background(.black.opacity(0.8), in: .rect(cornerRadius: 5)).padding(8)
            }
            .overlay(alignment: .bottomTrailing) { imageBadge("08:42").padding(8) }
    }

    private var clipPanel: some View {
        panel("02 / Postable clip", example: "Example · 0:38", title: "Ready to review", detail: "Face-following 9:16 crop · Bold captions") {
            HStack(spacing: 11) {
                portrait
                VStack(alignment: .leading, spacing: 5) {
                    Text("Claude chose a story").font(.system(size: 16, weight: .semibold))
                    Text("Different moments from the same take, cut into one clip.")
                        .font(.system(size: 11)).foregroundStyle(secondary)
                    VStack(spacing: 4) {
                        branch("✓ Story", selected: true)
                        branch("Showreel")
                        branch("Single stretch")
                    }
                    .padding(.top, 5)
                    .accessibilityElement(children: .contain).accessibilityLabel("Three formats Claude can choose")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 9)
            }
            .frame(height: stageHeight)
            .background(DesignValues.color("bg.surface"), in: .rect(cornerRadius: 8))
            .clipShape(.rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignValues.color("line.edge")))
        }
    }

    private var portrait: some View {
        Image("HomePortrait").resizable().frame(width: stageHeight * 9 / 16, height: stageHeight)
            .accessibilityLabel("Vertical crop of the same illustrated take")
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom).accessibilityHidden(true) }
            .overlay(alignment: .topLeading) { imageBadge("9:16").padding(8) }
            .overlay(alignment: .bottomTrailing) { imageBadge("0:38").padding(8) }
            .overlay(alignment: .bottom) {
                VStack(spacing: 2) {
                    Text("ASK A BETTER").foregroundStyle(.white).shadow(color: .black, radius: 3, y: 2)
                    Text("QUESTION").foregroundStyle(.black).padding(.horizontal, 4)
                        .background(Color(red: 0.96, green: 0.83, blue: 0.47), in: .rect(cornerRadius: 2))
                        .rotationEffect(.degrees(-2))
                }
                .font(.system(size: 24, weight: .black)).fontWidth(.condensed).lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 8).padding(.bottom, stageHeight * 0.16)
                .accessibilityElement(children: .ignore).accessibilityLabel("Caption: Ask a better question")
            }
    }

    private func imageBadge(_ title: String) -> some View {
        Text(title).font(.system(size: 10, design: .monospaced)).foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 4).background(.black.opacity(0.8), in: .rect(cornerRadius: 3))
    }

    private func branch(_ title: String, selected: Bool = false) -> some View {
        Text(title).font(.system(size: 10, design: .monospaced))
            .foregroundStyle(selected ? DesignValues.accentText : secondary)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignValues.color(selected ? "bg.sunken" : "bg.window"), in: .rect(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DesignValues.color(selected ? "line.strong" : "line.edge")))
    }

    private func panel<Stage: View>(_ name: String, example: String, title: String, detail: String, @ViewBuilder stage: () -> Stage) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(name).font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(example).font(.system(size: 10, design: .monospaced)).foregroundStyle(secondary)
            }
            stage()
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(secondary)
            }
        }
        .padding(13)
        .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: VCTokens.radiusSheet))
        .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusSheet).strokeBorder(DesignValues.color("line.edge")))
        .accessibilityElement(children: .contain)
    }

    private var claudeBanner: some View {
        HStack(spacing: 10) {
            Label(Self.claudeTitle, systemImage: "sparkles").font(.system(size: 12, weight: .semibold)).fixedSize()
            Spacer(minLength: 0)
            Text(Self.claudeDetail).font(.system(size: 11)).foregroundStyle(secondary)
            Spacer(minLength: 0)
            Text(connectorReady ? "Connected" : "Connect to enable")
                .font(.system(size: 10)).foregroundStyle(secondary).fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(DesignValues.color("bg.sunken"), in: .rect(cornerRadius: 4))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(minHeight: 48)
        .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignValues.color("line.edge")))
    }
}

@MainActor struct HomeStartTools: View {
    private let tools = [
        ("waveform", "Voice Lab · Beta", "Rewrite the words in your own voice"),
        ("captions.bubble", "Captions", "Add video to enable"),
        ("slider.horizontal.3", "Looks", "Add video to enable"),
        ("music.note", "Music", "Add video to enable"),
        ("viewfinder", "Face-following 9:16", "Add video to enable"),
        ("bubble.left", "Timeline agent chat", "Coming · not available yet"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Editor tools").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text("Add a video to unlock tools · timeline chat is coming")
                    .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 6)], spacing: 6) {
                ForEach(tools, id: \.0) { symbol, title, detail in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.system(size: 11, weight: .semibold))
                            Text(detail).font(.system(size: 10)).foregroundStyle(DesignValues.color("text.secondary"))
                        }
                    } icon: { Image(systemName: symbol).foregroundStyle(DesignValues.color("text.secondary")) }
                    .padding(8)
                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                    .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DesignValues.color("line.edge")))
                    .accessibilityElement(children: .combine)
                }
            }
            Label("Media and edits stay on this Mac", systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
        }
    }
}
