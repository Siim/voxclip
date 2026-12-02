#if DEBUG
import AppKit
import ApplicationServices
import VoxClipCore

@MainActor enum DebugColumnBounds {
    struct Element: Codable {
        let label: String
        let identifier: String
        let role: String
        let frame: CGRect
        /// A radio button's AXValue. The gallery's Picker representation places its rows by
        /// style order, not over the tiles, so a choice's frame says nothing about its tile.
        let selected: Bool
    }
    struct Evidence: Codable {
        let editor: Bool
        let column: CGRect
        let content: CGRect
        let collapsed: Bool
        /// The right column is shown over the editor below 904 (impl-plan §3.5), and is checked there.
        var overlay = false
        let elements: [Element]
        let scrollAreas: [CGRect]
        let scrolled: [Element]
        /// Right-column descendants without a position or size, as "role label identifier".
        let unmeasured: [String]
        let failures: [String]
        let markers: [String: CGRect]
    }
    static func split(in view: NSView?) -> NSSplitView? {
        guard let view else { return nil }
        if let split = view as? NSSplitView, split.identifier?.rawValue == "voxclip.editor.split" { return split }
        return view.subviews.lazy.compactMap { split(in: $0) }.first
    }
    static func columnFrame(in window: NSWindow) -> CGRect? {
        guard let right = split(in: window.contentView)?.arrangedSubviews.last else { return nil }
        return screenFrame(right, window: window)
    }
    static func rightFrame(in window: NSWindow) -> CGRect? {
        guard let column = columnFrame(in: window) else { return nil }
        let application = AXUIElementCreateApplication(getpid())
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.flatMap { descendants($0, depth: 0) }.compactMap(element)
            .filter { $0.identifier == "voxclip.editor.right" }
            .min { abs($0.frame.minX - column.minX) + abs($0.frame.minY - column.minY) < abs($1.frame.minX - column.minX) + abs($1.frame.minY - column.minY) }?.frame
    }
    static func galleryChoice(in window: NSWindow, label: String) -> Element? {
        guard let column = columnFrame(in: window) else { return nil }
        let application = AXUIElementCreateApplication(getpid())
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.flatMap { descendants($0, depth: 0) }.compactMap(element)
            .first { $0.role == kAXRadioButtonRole && $0.label == label && $0.frame.minX >= column.minX && $0.frame.maxX <= column.maxX }
    }
    /// Also works in a never-shown window: AppKit reports the legacy scrollbar's
    /// accessibility frame 1 pt beyond its native view bounds on every edge.
    static func scrollerOverflow(in host: NSView) -> [String] {
        let bounds = host.accessibilityFrame().insetBy(dx: -0.5, dy: -0.5)
        return DebugRightColumn.scrollViews(in: host).flatMap { scroll in
            [scroll.verticalScroller, scroll.horizontalScroller].compactMap { scroller -> String? in
                guard let scroller, !scroller.isHiddenOrHasHiddenAncestor else { return nil }
                let frame = scroller.accessibilityFrame()
                guard frame.width > 0, frame.height > 0, !bounds.contains(frame) else { return nil }
                return "Native scrollbar accessibility frame leaves column: \(frame)"
            }
        }
    }
    static func assertBounds(window: NSWindow, name: String, directory: URL) throws {
        let editorWindow = window.sheetParent ?? window
        guard let contentView = editorWindow.contentView else { return }
        let content = screenFrame(contentView, window: editorWindow)
        guard let split = split(in: contentView), let right = split.arrangedSubviews.last else {
            // Home and other non-editor captures have no split. An editor without one would skip every check.
            let failures = containsTranscript(contentView) ? ["The editor is showing but its split view is missing"] : []
            let evidence = Evidence(editor: false, column: .zero, content: content, collapsed: false, elements: [], scrollAreas: [], scrolled: [], unmeasured: [], failures: failures, markers: [:])
            try JSONEncoder().encode(evidence).write(to: directory.appendingPathComponent("\(name)-bounds.json"), options: .atomic)
            guard failures.isEmpty else { throw VoxClipError.exportFailed("Right-column bounds failed in \(name): \(failures.joined(separator: "; "))") }
            return
        }
        // Below 904 the collapsed column may show over the editor: its bounds are checked there.
        let overlay = split.isSubviewCollapsed(right) ? DebugShell.view("voxclip.shell.rightOverlay", in: contentView).flatMap { $0.isHiddenOrHasHiddenAncestor ? nil : $0 } : nil
        let shown = overlay ?? right
        let column = screenFrame(shown, window: editorWindow)
        let collapsed = overlay == nil && split.isSubviewCollapsed(right)
        var failures: [String] = collapsed ? [] : scrollerOverflow(in: shown)
        var elements: [Element] = []
        var unmeasured: [String] = []
        var scrolled: [Element] = []
        let scrollAreas = collapsed ? [] : DebugRightColumn.scrollViews(in: shown).map { screenFrame($0, window: editorWindow) }
        for viewport in scrollAreas {
            if !column.insetBy(dx: -0.5, dy: -0.5).contains(viewport) { failures.append("Scroll viewport leaves column: \(viewport)") }
            if !content.insetBy(dx: -0.5, dy: -0.5).contains(viewport) { failures.append("Scroll viewport leaves window: \(viewport)") }
        }
        if !collapsed {
            let application = AXUIElementCreateApplication(getpid())
            let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
            let all = windows.flatMap { descendants($0, depth: 0) }
            try JSONEncoder().encode(all.compactMap(element)).write(to: directory.appendingPathComponent("\(name)-ax-tree.json"), options: .atomic)
            if let root = all.first(where: {
                guard (attribute($0, kAXIdentifierAttribute) as? String) == "voxclip.editor.right", let frame = element($0)?.frame else { return false }
                return abs(frame.minX - column.minX) <= 0.5 && abs(frame.width - column.width) <= 0.5
            }) {
                var seen: Set<AXUIElement> = []
                func visit(_ item: AXUIElement, viewport inheritedViewport: CGRect?, depth: Int) {
                    guard depth < 48, seen.insert(item).inserted else { return }
                    let role = attribute(item, kAXRoleAttribute) as? String ?? ""
                    let measured = element(item)
                    var viewport = inheritedViewport
                    if role == kAXScrollAreaRole, let frame = measured?.frame {
                        if !column.insetBy(dx: -0.5, dy: -0.5).contains(frame) || !content.insetBy(dx: -0.5, dy: -0.5).contains(frame) {
                            failures.append("Accessibility scroll viewport overflow: \(frame)")
                        }
                        viewport = frame
                    } else if measured?.identifier == "voxclip.captions.gallery", viewport == nil {
                        // The AX tree hides the gallery's scroll area: the native viewport stands in, held
                        // to the same strict bounds, and the gallery content is classified against it.
                        viewport = scrollAreas.first
                        if let frame = viewport {
                            if !column.insetBy(dx: -0.5, dy: -0.5).contains(frame) || !content.insetBy(dx: -0.5, dy: -0.5).contains(frame) {
                                failures.append("Native gallery scroll viewport overflow: \(frame)")
                            }
                        } else { failures.append("Gallery has no measurable native scroll viewport") }
                    }
                    if let measured {
                        elements.append(measured)
                        check(measured, viewport: role == kAXScrollAreaRole ? nil : viewport)
                    } else {
                    let label = [kAXDescriptionAttribute, kAXTitleAttribute].compactMap { attribute(item, $0) as? String }.first { !$0.isEmpty } ?? ""
                    let identifier = attribute(item, kAXIdentifierAttribute) as? String ?? ""
                    unmeasured.append("\(role) \(label) \(identifier)")
                    // A named control without a frame can't be bounds-checked, so it fails rather than being dropped.
                    if [kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXDisclosureTriangleRole, "AXSwitch"].contains(role), !(label + identifier).isEmpty {
                        failures.append("Unmeasurable control: \(role) \(label) \(identifier)")
                    }
                    }
                    let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
                    for child in children { visit(child, viewport: viewport, depth: depth + 1) }
                }
                func check(_ item: Element, viewport: CGRect?) {
                    let frame = item.frame
                    guard frame.width > 0 && frame.height > 0 else { return }
                    if let viewport {
                        for (name, bounds) in [("Column", column), ("Window", content)] {
                            if frame.minX < bounds.minX - 0.5 || frame.maxX > bounds.maxX + 0.5 { failures.append("\(name) horizontal overflow: \(item.label) \(item.identifier) \(frame)") }
                        }
                        if frame.minY < viewport.minY - 0.5 || frame.maxY > viewport.maxY + 0.5 { scrolled.append(item) }
                    } else {
                        if !column.insetBy(dx: -0.5, dy: -0.5).contains(frame) { failures.append("Column overflow: \(item.label) \(item.identifier) \(frame)") }
                        if !content.insetBy(dx: -0.5, dy: -0.5).contains(frame) { failures.append("Window overflow: \(item.label) \(item.identifier) \(frame)") }
                    }
                }
                visit(root, viewport: nil, depth: 0)
            } else { failures.append("Right-column accessibility root is missing") }
            let identifiers = Set(elements.map(\.identifier))
            // The viewer and the panel header with its switcher (impl-plan V4). Play and the time
            // are the timeline's, and the hover transport's only while the timeline is hidden.
            for required in ["voxclip.viewer.stage", "voxclip.panel.title", "voxclip.panel.job.captions"] where !identifiers.contains(required) { failures.append("Missing \(required)") }
            if elements.contains(where: { $0.identifier == "voxclip.panel.title" && $0.label == "Chat" }) {
                if !identifiers.contains("voxclip.chat.composer") { failures.append("Missing voxclip.chat.composer") }
            } else if !identifiers.contains("voxclip.director") {
                for required in ["voxclip.captions.switch", "voxclip.captions.properties", "voxclip.captions.gallery"] where !identifiers.contains(required) { failures.append("Missing \(required)") }
                if !elements.contains(where: { $0.role == kAXRadioButtonRole && $0.label.contains(": ") }) { failures.append("Missing caption gallery choices") }
                for (identifier, roles) in [
                    ("voxclip.captions.heading", [kAXStaticTextRole]),
                    ("voxclip.captions.switch", [kAXCheckBoxRole, "AXSwitch"]),
                    ("voxclip.captions.disclosure", [kAXDisclosureTriangleRole])
                ] {
                    let matches = elements.filter { $0.identifier == identifier }
                    if matches.count != 1 || !matches.allSatisfy({ roles.contains($0.role) }) {
                        failures.append("Incorrect Captions role for \(identifier): \(matches.map(\.role))")
                    }
                }
                if elements.filter({ $0.role == kAXDisclosureTriangleRole }).count != 1 { failures.append("Captions must have exactly one disclosure control") }
            }
        }
        let evidence = Evidence(editor: true, column: column, content: content, collapsed: collapsed, overlay: overlay != nil, elements: elements, scrollAreas: scrollAreas, scrolled: scrolled,
            unmeasured: unmeasured, failures: failures, markers: DebugRightColumn.markers(in: shown))
        try JSONEncoder().encode(evidence).write(to: directory.appendingPathComponent("\(name)-bounds.json"), options: .atomic)
        guard failures.isEmpty else { throw VoxClipError.exportFailed("Right-column bounds failed in \(name): \(failures.joined(separator: "; "))") }
    }
    /// Every measurable accessibility element of this process whose frame lies in
    /// `window`, in screen points from the top-left like `screenFrame`.
    static func elements(in window: NSWindow) -> [Element] {
        guard let content = window.contentView else { return [] }
        let bounds = screenFrame(content, window: window).insetBy(dx: -1, dy: -1)
        let application = AXUIElementCreateApplication(getpid())
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        return windows.flatMap { descendants($0, depth: 0) }.compactMap(element).filter { bounds.contains($0.frame) && $0.frame.width > 0 && $0.frame.height > 0 }
    }
    private static func containsTranscript(_ view: NSView) -> Bool {
        view is TranscriptNSTextView || view.subviews.contains { containsTranscript($0) }
    }
    static func screenFrame(_ view: NSView, window: NSWindow) -> CGRect {
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    private static func descendants(_ element: AXUIElement, depth: Int) -> [AXUIElement] {
        var seen: Set<AXUIElement> = []
        func visit(_ current: AXUIElement, level: Int) -> [AXUIElement] {
            guard level < 48, seen.insert(current).inserted else { return [] }
            let children = attribute(current, kAXChildrenAttribute) as? [AXUIElement] ?? []
            return [current] + children.flatMap { visit($0, level: level + 1) }
        }
        return visit(element, level: depth)
    }
    private static func element(_ element: AXUIElement) -> Element? {
        guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite else { return nil }
        let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute].compactMap { attribute(element, $0) as? String }.first { !$0.isEmpty } ?? ""
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        let selected = role == kAXRadioButtonRole && (attribute(element, kAXValueAttribute) as? NSNumber)?.intValue == 1
        return Element(label: label, identifier: attribute(element, kAXIdentifierAttribute) as? String ?? "",
            role: role, frame: CGRect(origin: point, size: dimensions), selected: selected)
    }
}
#endif
