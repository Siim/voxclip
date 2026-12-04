#if DEBUG
import AppKit
import SwiftUI
import VoxClipCore

@MainActor enum DebugSelectionBar {
    static func run(app: AppModel, fixture: Project, directory: URL) async throws -> [DebugUISuite.Result] {
        var results: [DebugUISuite.Result] = []
        let visible = CGRect(x: 0, y: 60, width: 700, height: 400)
        let size = CGSize(width: 360, height: 36)
        let cases: [(String, [CGRect], CGRect, CGFloat, Bool)] = [
            ("normal", [CGRect(x: 200, y: 200, width: 240, height: 32)], visible, 60, true),
            ("toolbar flip", [CGRect(x: 200, y: 65, width: 240, height: 32)], visible, 60, true),
            ("right clamp", [CGRect(x: 650, y: 200, width: 40, height: 32)], visible, 60, true),
            ("left clamp", [CGRect(x: 0, y: 200, width: 40, height: 32)], visible, 60, true),
            ("no safe position", [CGRect(x: 200, y: 60, width: 240, height: 400)], visible, 60, false)
        ]
        for (name, lines, viewport, inset, fits) in cases {
            let frame = selectionBarFrame(lineRects: lines, visibleRect: viewport, barSize: size, toolbarInset: inset)
            let safe = frame.isEmpty || viewport.contains(frame) && !lines.contains { $0.intersects(frame) }
            results.append(.init(name: "selection bar geometry: \(name)", passed: safe && frame.isEmpty != fits))
        }
        let model = EditorModel(document: VoxClipDocument(project: fixture, demo: true), app: app, preview: DemoPreviewEngine())
        defer { model.close() }
        results.append(.init(name: "new editor initializes transcript capabilities before keyboard input", passed: model.capabilities.edit))
        // The editor's transcript pane from makeScrollView, in an offscreen window that is never shown.
        let pane = try TranscriptPane(model: model, size: NSSize(width: 720, height: 500))
        defer { pane.close() }
        let text = pane.text, coordinator = pane.coordinator, textWindow = pane.window
        results.append(.init(name: "the selection bar checks run in the editor's transcript pane: text at the \(Int(TranscriptGutter.width)) pt gutter, no line padding, in its scroll view (x \(text.textContainerOrigin.x))",
                             passed: text.textContainerOrigin.x == TranscriptGutter.width && text.textContainer?.lineFragmentPadding == 0 && text.enclosingScrollView === pane.scroll))
        let words = Array(model.words.prefix(3))
        model.selectedWordIDs = Set(words.map(\.id))
        let escapeProject = model.project
        let escapeClip = ClipRange(id: "escape-scope", startWordId: words[0].id, endWordId: words[2].id)
        model.apply(.addClip(escapeClip), name: "Escape fixture")
        model.activate(escapeClip)
        text.selectedRanges = words.compactMap { text.map.span(id: $0.id).map { NSValue(range: $0.range) } }
        if let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) { text.keyDown(with: tab) }
        results.append(.init(name: "keyboard Tab reveals the selection bar without a pointer", passed: text.selectionBarVisible))
        let bar = text.selectionBarAuditView?.frame ?? .zero
        results.append(.init(name: "the selection bar sits in the pane's visible rect, clear of the selected words' lines (\(bar))",
                             passed: !bar.isEmpty && text.visibleRect.contains(bar) && !text.selectedLineRects().contains { $0.intersects(bar) }))
        text.hideSelectionBar(dismissed: true)
        if let tab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) { text.keyDown(with: tab) }
        results.append(.init(name: "Shift-Tab never re-enters the selection bar", passed: !text.selectionBarVisible))
        text.showSelectionBar(focus: true)
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53) { text.keyDown(with: escape) }
        results.append(.init(name: "keyboard Escape dismisses the bar before leaving the clip", passed: !text.selectionBarVisible && model.activeClip?.id == escapeClip.id))
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53) { text.keyDown(with: escape) }
        results.append(.init(name: "Escape with no bar returns to Full Take", passed: model.activeClip == nil))
        model.document.replaceProject(escapeProject); model.refresh(); coordinator.renderer.rebuild(model: model)
        let clipsBeforeFind = model.project.edits.clips
        if let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "K", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40) { text.keyDown(with: find) }
        let transcriptFindClips = await DebugRightColumn.findClipsFormVisible(for: model, in: app.shell)
        results.append(.init(name: "transcript Shift-Command-K opens Find Clips rather than making a clip", passed: transcriptFindClips && model.project.edits.clips == clipsBeforeFind))
        model.showFindClips = false
        let previousConnector = app.string("llm.connector")
        app.set("llm.connector", .string(""))
        model.requestFindClips()
        let inlineWithoutConnector = await DebugRightColumn.findClipsFormVisible(for: model, in: app.shell)
        results.append(.init(name: "Find Clips opens inline without a connector and preserves clips", passed: inlineWithoutConnector && !model.showAISetup && model.project.edits.clips == clipsBeforeFind))
        model.showFindClips = false
        app.set("llm.connector", .string(previousConnector))
        model.findVisible = true; text.showSelectionBar()
        results.append(.init(name: "Find suppresses the selection bar", passed: !text.selectionBarVisible))
        model.findVisible = false
        let original = model.project
        let selected = Set(words.map(\.id))
        text.selectedRanges = words.compactMap { text.map.span(id: $0.id).map { NSValue(range: $0.range) } }
        model.selectedWordIDs = selected
        model.cutSelection()
        model.cutSelection()
        results.append(.init(name: "the selection bar's named Cut always cuts an already-cut selection", passed: selected.isSubset(of: model.cutWordIDs)))
        let accessibleCut = text.accessibleCut()
        results.append(.init(name: "VoiceOver Cut never restores an already-cut selection", passed: accessibleCut && model.selectedWordIDs.isSubset(of: model.cutWordIDs)))
        if let delete = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: textWindow.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 51) { text.keyDown(with: delete) }
        results.append(.init(name: "only the Delete key toggles an already-cut selection to restored", passed: model.selectedWordIDs.isDisjoint(with: model.cutWordIDs)))
        model.cutSelection()
        _ = text.accessibleRestore()
        results.append(.init(name: "VoiceOver Restore remains a separate unconditional restore action", passed: model.selectedWordIDs.isDisjoint(with: model.cutWordIDs)))
        model.document.replaceProject(original)
        model.refresh()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            textWindow.appearance = NSAppearance(named: appearance)
            text.showSelectionBar()
            if let bitmap = text.bitmapImageRepForCachingDisplay(in: text.bounds) {
                text.cacheDisplay(in: text.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) { try data.write(to: directory.appendingPathComponent("selection-page-\(name).png")) }
            }
            for opaque in [false, true] {
                let view = NSHostingView(rootView: SelectionBar(model: model, forceOpaque: opaque, dismiss: {}))
                view.frame = CGRect(x: 0, y: 0, width: view.fittingSize.width, height: 36)
                let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = view
                window.appearance = NSAppearance(named: appearance)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(170))
                if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    if let data = bitmap.representation(using: .png, properties: [:]) {
                        try data.write(to: directory.appendingPathComponent("live-selection-bar-\(name)\(opaque ? "-opaque" : "").png"))
                        results.append(.init(name: "\(name) selection bar \(opaque ? "opaque" : "glass") capture", passed: bitmap.pixelsHigh > 0))
                    }
                }
                window.close()
            }
        }
        return results
    }
}
#endif
