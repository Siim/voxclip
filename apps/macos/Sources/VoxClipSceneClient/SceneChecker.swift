import Foundation

/// One problem the checker found, in words Claude can act on. Text from the page is always quoted (`PageText`).
public struct SceneCheckFinding: Sendable, Codable, Equatable {
    /// error: the page did it (seen at run time). warning: likely wrong. hint: a word found in the source; the run decides.
    public enum Severity: String, Sendable, Codable { case error, warning, hint }
    public var severity: Severity
    /// Stable identifier, for tests and for grouping: late, nondeterministic, forbidden.timer, unusedValue, textCut, ...
    public var code: String
    public var message: String
    public var frame: Int?
    /// The scene.json value an `unusedValue` finding is about, as its path ("colors.accent", "beats[0].text").
    public var path: String? = nil
}

public struct SceneCheckReport: Sendable, Codable {
    public var findings: [SceneCheckFinding] = []
    /// Frames whose checks all ran, in the order they finished.
    public var framesChecked: [Int] = []
    public var valuesChecked = 0
    public var valuesTotal = 0
    /// The biggest text shown at each checked frame, in pixels high (its font size times its scale), for the note on small
    /// type; text drawn on a canvas or in SVG isn't in it.
    public var biggestText: [Int: Double]?
    /// False when the check was stopped, or the scene failed before every planned step ran.
    public var complete = false
    public var stoppedBecause: String?
    public var seekMsMedian: Double?
    public var seekMsMax: Double?
    public var seconds: Double = 0
    /// Only a complete check without errors passes, and it passes only for what it checked (see `coverage`).
    public var passed: Bool { complete && !findings.contains { $0.severity == .error } }
    public func has(_ code: String) -> Bool { findings.contains { $0.code == code } }

    public var coverage: String {
        let frames = framesChecked.sorted().map(String.init).joined(separator: ", ")
        return "Checked frames \(frames.isEmpty ? "none" : frames); \(valuesChecked) of \(valuesTotal) values checked. Text drawn on a canvas or in SVG is not measured."
    }

    /// The report as plain text: the fixed notice, the verdict, errors first, one finding per line, then what was checked.
    public var text: String {
        var lines = [PageText.notice]
        if !complete { lines.append("The check did not finish\(stoppedBecause.map { ": " + $0 } ?? "."). It does not pass.") }
        else if passed { lines.append("The scene passes the check for what was checked (below).") }
        else { lines.append("The scene has problems to fix.") }
        let rank: (SceneCheckFinding.Severity) -> Int = { $0 == .error ? 0 : $0 == .warning ? 1 : 2 }
        for f in findings.sorted(by: { (rank($0.severity), $0.frame ?? -1) < (rank($1.severity), $1.frame ?? -1) }) {
            lines.append("\(f.severity == .error ? "Error" : f.severity == .warning ? "Warning" : "Hint"): \(f.message)")
        }
        lines.append(coverage)
        return lines.joined(separator: "\n")
    }
}

public struct SceneCheckOptions: Sendable {
    /// Frames spread over the scene, first and last included (1 to 32); up to 8 more come from the beats.
    public var sampleFrames = 8
    /// How many values in scene.json are changed one at a time (0 to 40).
    public var maxValues = 40
    /// Smallest readable text, as a share of the frame's short side (2.5 % is 27 px at 1080).
    public var minTextFraction = 0.025
    /// Pause before the second capture of a frame (0 to 2000 ms); a page that draws later than `seek` shows up as a difference.
    public var settleMs = 300
    /// The frames to check in place of the spread ones (an edit that changed only some beats); nil: spread them. At most
    /// `maxFrames` are checked.
    public var frames: [Int]?
    public static let maxFrames = 48
    public init() {}

    var valid: SceneCheckOptions {
        var o = self
        o.sampleFrames = max(1, min(32, sampleFrames))
        o.maxValues = max(0, min(40, maxValues))
        o.minTextFraction = minTextFraction.isFinite ? max(0, min(0.2, minTextFraction)) : 0.025
        o.settleMs = max(0, min(2000, settleMs))
        o.frames = frames.map { Array($0.prefix(Self.maxFrames)) }
        return o
    }
}

/// Opens a scene in an instrumented helper (every lock still on) and says what is wrong with it.
public enum SceneChecker {
    static let magenta = "#ff00ff"
    static func q(_ s: String) -> String { PageText.quote(s) }

    /// A file the page asked for as its path in the scene's folder: `scene://<random host>/logo.png` is "logo.png", since the
    /// host is new each time and means nothing to the page's author. Any other address stays as it was.
    static func folderPath(_ address: String) -> String {
        guard address.hasPrefix("scene://") else { return address }
        let rest = address.dropFirst("scene://".count)
        guard let slash = rest.firstIndex(of: "/") else { return "" }
        let path = String(rest[rest.index(after: slash)...])
        return path.removingPercentEncoding ?? path
    }

    public static func check(_ spec: SceneSpec, helper: URL, options: SceneCheckOptions = SceneCheckOptions(),
                             limits: SceneLimits = .standard) async -> SceneCheckReport {
        let t0 = ProcStats.now()
        var r = SceneCheckReport()
        await run(spec, helper: helper, options: options.valid, limits: limits, into: &r)
        r.findings = condense(r.findings)
        r.seconds = ProcStats.now() - t0
        return r
    }

    private static func run(_ spec: SceneSpec, helper: URL, options: SceneCheckOptions, limits: SceneLimits, into r: inout SceneCheckReport) async {
        func add(_ s: SceneCheckFinding.Severity, _ code: String, _ msg: String, frame: Int? = nil, path: String? = nil) {
            if !r.findings.contains(where: { $0.code == code && $0.message == msg }) {
                r.findings.append(SceneCheckFinding(severity: s, code: code, message: msg, frame: frame, path: path))
            }
        }
        func stop(_ why: String) { r.stoppedBecause = r.stoppedBecause ?? why }

        // 1. The folder (read once), the data (1 MB, before parsing) and the source text (hints only).
        let folder: SceneFolder
        let data: [String: Any]
        do {
            try SceneSession.validate(spec)
            folder = try await SceneSession.readFolder(spec, limits: limits.clamped)
            data = try JSONSerialization.jsonObject(with: Data(try SceneSession.data(spec, folder: folder).utf8)) as? [String: Any] ?? [:]
        } catch {
            add(.error, code(for: error), describe(error)); stop("the scene can't be opened"); return
        }
        for f in staticScan(folder) { add(f.severity, f.code, f.message) }
        if Task.isCancelled { stop("it was stopped"); return }

        // 2. Open with two views and the layers the caller asked for.
        var s = spec
        s.views = 2
        let session: SceneSession
        do { session = try await SceneSession.open(s, helper: helper, limits: limits, check: true, extraArguments: [], extraSlots: 4, folder: folder) }
        catch {
            if error is CancellationError { stop("it was stopped") } else { add(.error, code(for: error), describe(error)); stop("the page failed while it opened") }
            return
        }
        if let cpu = session.core.readyCPUUsed, cpu > seconds(limits.clamped.ready) / 2 {
            add(.warning, "slowReady", "ready and init(data) used \(Int((cpu * 10).rounded()) / 10) s of processor time; the limit is \(Int(seconds(limits.clamped.ready))) s.")
        }

        let W = spec.width, H = spec.height, layers = spec.layers
        let given = options.frames.map { Array(Set($0.filter { (0..<spec.frameCount).contains($0) })).sorted() }
        let frames = given.flatMap { $0.isEmpty ? nil : $0 } ?? sampleFrames(spec: spec, data: data, count: options.sampleFrames)
        var base: [Int: [UInt64]] = [:]     // per-layer fingerprints of view 0
        var seekMs: [Double] = []
        var drawn = Set<SceneLayer>(), opaque = Set<SceneLayer>()
        var flats: Set<UInt64> = []
        var phase = "measuring the layers"
        var trying: String?           // the path of the value being changed, while its pass runs
        var valuesStopped = false     // a changed value broke the page: the value check ended there
        func capture(_ n: Int, view: Int) async throws -> [UInt64] {
            try await session.render(frame: n, capture: .layers(layers), view: view, preview: false) { p in
                p.map { PixelOps.fingerprint($0, count: W * H * 4) }
            }.0
        }
        do {
            // 3. Layer roots, from the DOM at the first frame.
            let first = try parse(try await session.probe(view: 0, frame: frames[0]))
            let roots = (first.dom["roots"] as? [[String: Any]]) ?? []
            if roots.isEmpty, !first.truncated {
                add(.error, "noLayers", "No element has a data-layer attribute. Put the graphics in full-frame sibling elements, one per layer VoxClip asks for: \(layers.map { "<div data-layer=\"\($0.rawValue)\">" }.joined(separator: ", ")).")
            }
            for root in roots {
                let name = root["layer"] as? String ?? "", el = q(root["el"] as? String ?? "?")
                guard let layer = SceneLayer(rawValue: name) else {
                    add(.error, "badLayer", "\(el) has data-layer=\(q(name)); the layers are under, behind and front."); continue
                }
                if root["nested"] as? Bool == true {
                    add(.error, "nestedLayer", "\(el) (layer \(name)) is inside another layer. Layers must be siblings: hiding the outer one hides it too.")
                }
                if !layers.contains(layer), (root["kids"] as? Int ?? 0) > 0 {
                    add(.error, "unrequestedLayer", "\(el) draws into the \(name) layer, but VoxClip asked only for \(layers.map(\.rawValue).joined(separator: " and ")): it is never shown. Move its graphics into a layer VoxClip asks for.")
                }
                if root["isolation"] as? String != "isolate" { add(.warning, "isolation", "\(el) (layer \(name)) needs isolation:isolate so its blending stays inside the layer.") }
                if let note = layerSizeNote(root, el: el, name: name, width: W, height: H) { add(.warning, "layerSize", note) }
            }

            // 4. Each sample frame: drawn late? text? stray paint? transparent? what the page did.
            var named = Set<String>()   // each measured problem once, at the first frame it shows
            for n in frames {
                try Task.checkCancellation()
                phase = "checking frame \(n)"
                let ((a, b), t) = try await session.render(frame: n, capture: .flat(background: magenta, againAfterMs: options.settleMs), view: 0, preview: false) { p in
                    (PixelOps.fingerprint(p[0], count: W * H * 4), PixelOps.fingerprint(p[1], count: W * H * 4))
                }
                seekMs.append(t.seekMs)
                flats.insert(a)
                if a != b { add(.error, "late", "Frame \(n) changed after seek(\(n)) had resolved: the page draws late (a timer, an animation, or a promise it doesn't await). Finish drawing before seek resolves.", frame: n) }
                let probe = try parse(try await session.probe(view: 0, frame: n))
                if probe.truncated { add(.warning, "probeIncomplete", "At frame \(n) the page has too many elements to measure; its text and layers were not checked there.", frame: n) }
                for (f, subject) in measured(probe.dom, frame: n, width: W, height: H, minPx: options.minTextFraction * Double(min(W, H)))
                where named.insert(subject).inserted { add(f.severity, f.code, f.message, frame: f.frame) }
                if let biggest = Self.biggestText(probe.dom, width: W, height: H) { r.biggestText = (r.biggestText ?? [:]).merging([n: biggest]) { $1 } }
                let stats = try await session.render(frame: n, capture: .layers(layers), view: 0, preview: false) { p in
                    p.map { (alphaStats($0, count: W * H), PixelOps.fingerprint($0, count: W * H * 4)) }
                }.0
                base[n] = stats.map(\.1)
                for (l, st) in zip(layers, stats.map(\.0)) {
                    if st.visible > 0 { drawn.insert(l) }
                    if st.opaque > W * H * 98 / 100 { opaque.insert(l) }
                }
                let stray = try await session.render(frame: n, capture: .strays, view: 0, preview: false) { p in alphaStats(p[0], count: W * H) }.0
                if stray.visible > 0 {
                    add(.error, "outsideLayers", "At frame \(n), \(stray.visible) pixels are drawn outside every data-layer element (with all layers hidden, they still show). They would appear in every layer: move them into a layer.", frame: n)
                }
                if (probe.dom["running"] as? Int ?? 0) > 0 {
                    add(.error, "forbidden.cssAnimation", "At frame \(n), CSS animations or transitions are running. They follow the clock, not the frame number; compute every value from the frame in seek(frame).", frame: n)
                }
                if let c = probe.counters { mergeCounters(c) { add($0, $1, $2, frame: $3) } }
                for u in probe.refused { add(.error, "missingFile", "The page asked for \(q(Self.folderPath(u))), which is not a file in the scene folder.") }
                for d in probe.denied { add(.error, "navigation", "The page tried to leave or open something: \(q(d)).") }
                for v in (probe.dom["violations"] as? [String] ?? []) { add(.error, "blocked", "The page tried to load something that isn't allowed (\(q(v))). A scene can only use files in its own folder.") }
                r.framesChecked.append(n)
            }
            for l in opaque { add(.error, "opaque", "The \(l.rawValue) layer is opaque: it would cover the video. Keep html, body and the layer elements transparent; draw only the graphics.") }
            if drawn.isEmpty { add(.error, "empty", "No layer VoxClip asked for (\(layers.map(\.rawValue).joined(separator: ", "))) draws anything in any checked frame.") }
            if flats.count == 1 && frames.count > 1 {
                add(.warning, "static", "Every checked frame looks the same. If the scene should move, seek(frame) is not drawing the frame it is given.")
            }

            // 5. Same frame, other order, other view: every layer byte for byte.
            phase = "drawing frames again in another view"
            for n in frames.shuffled() + frames.reversed() {
                try Task.checkCancellation()
                if try await capture(n, view: 1) != base[n] {
                    add(.error, "nondeterministic", "Frame \(n) came out different when drawn again in another order or another view. The picture must depend only on the frame number and scene.json (no clock, no random, no state kept between frames).", frame: n)
                }
            }

            // 6. Does each value in scene.json change the picture? Only meaningful once frames repeat exactly.
            let walk = try valueLeaves(data, fps: spec.fps, frameCount: spec.frameCount, keep: options.maxValues, files: Set(folder.files.map(\.path)))
            r.valuesTotal = walk.total
            if r.has("nondeterministic") || r.has("late") {
                if walk.total > 0 { add(.warning, "valuesSkipped", "The values in scene.json were not checked: fix the frames that come out different first; until then VoxClip can't tell whether each value is used.") }
            } else {
                for leaf in walk.leaves {
                    try Task.checkCancellation()
                    guard let changed = mutated(data, leaf) else { continue }
                    phase = "changing \(q(leaf.path))"; trying = leaf.path
                    let json = String(decoding: try JSONSerialization.data(withJSONObject: changed), as: UTF8.self)
                    do { try await session.reload(view: 1, sceneJSON: json) } catch let e as SceneError {
                        add(.warning, "valueInconclusive", "With \(q(leaf.path)) changed from \(leaf.display) the page failed, so VoxClip could not tell whether the value is used: \(e.description) The value check stopped here.")
                        valuesStopped = true
                        break
                    }
                    let candidates = leaf.frames ?? frames
                    var differs = false
                    for n in candidates {
                        if base[n] == nil { base[n] = try await capture(n, view: 0) }
                        if try await capture(n, view: 1) != base[n] { differs = true; break }
                    }
                    r.valuesChecked += 1
                    trying = nil
                    if !differs {
                        add(.error, "unusedValue", "Changing \(q(leaf.path)) in scene.json (\(leaf.display)) made no difference in frames \(candidates.map(String.init).joined(separator: ", ")). If the page should use it, read it from init(data).", path: leaf.path)
                    }
                }
            }
            // A value whose reload failed stopped the value check: the check is not complete, and says where.
            if valuesStopped { stop("the page failed while \(phase)") } else { r.complete = true }
        } catch is CancellationError {
            stop("it was stopped")
        } catch {
            let d = describe(error)
            // While a changed value is drawn, the message keeps the value's path even when it starts with the frame.
            add(.error, code(for: error), trying.map { "With \(q($0)) changed: \(d)" } ?? (d.hasPrefix("At frame") ? d : "While \(phase): \(d)"))
            stop("the page failed while \(phase)")
        }
        await session.close()
        if !seekMs.isEmpty {
            let sorted = seekMs.sorted()
            r.seekMsMedian = sorted[sorted.count / 2]; r.seekMsMax = sorted.last
            if sorted[sorted.count / 2] > 200 {
                let m = sorted[sorted.count / 2]
                add(.warning, "slowSeek", "seek takes about \(num(m)) ms of clock time per frame on this Mac now; a 30 s clip at \(num(spec.fps)) fps would take \(num(m * spec.fps * 30 / 1000)) s just to seek.")
            }
        }
    }

    /// One line per problem: the same finding at several frames becomes one.
    static func condense(_ fs: [SceneCheckFinding]) -> [SceneCheckFinding] {
        let re = try! NSRegularExpression(pattern: "([Ff]rame |seek\\()\\d+")
        var order: [String] = [], groups: [String: (SceneCheckFinding, [Int])] = [:]
        for f in fs {
            let m = f.message
            let key = f.code + "|" + re.stringByReplacingMatches(in: m, range: NSRange(m.startIndex..., in: m), withTemplate: "$1#")
            if var g = groups[key] { if let n = f.frame, !g.1.contains(n) { g.1.append(n) }; groups[key] = g }
            else { groups[key] = (f, f.frame.map { [$0] } ?? []); order.append(key) }
        }
        var merged: [SceneCheckFinding] = order.map { k in
            var (f, frames) = groups[k]!
            if frames.count > 1 { f.message += " The same at frames \(frames.dropFirst().map(String.init).joined(separator: ", "))." }
            return f
        }
        // A hint confirmed at run time is said once, by the run-time finding, with where the source has it.
        for (i, f) in merged.enumerated() where f.severity == .hint {
            if let j = merged.indices.first(where: { merged[$0].code == f.code && merged[$0].severity != .hint }) {
                merged[j].message += " Source: \(f.message.components(separatedBy: " has ").first ?? "")."
                merged[i].code = "_drop"
            }
        }
        return merged.filter { $0.code != "_drop" }
    }

    static func code(for error: Error) -> String {
        guard let e = error as? SceneError else { return "failed" }
        switch e {
        case .readyTimeout: return "slowReady"
        case .seekTimeout: return "slowSeek"
        case .snapshotTimeout: return "slowPaint"
        case .stalled: return "stalled"
        case .busyBetweenFrames: return "busyBetweenFrames"
        case .sceneMemory: return "memory"
        case .contract: return "contract"
        case .pageError: return "pageError"
        case .invalidFolder: return "folder"
        case .invalidData: return "data"
        default: return "failed"
        }
    }

    static func describe(_ error: Error) -> String { (error as? SceneError)?.description ?? "\(error)" }

    // MARK: pieces (pure, unit-tested)

    struct Probe { var dom: [String: Any]; var counters: [String: Int]?; var refused: [String]; var denied: [String]; var truncated: Bool }

    static func parse(_ json: String) throws -> Probe {
        let o = (try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        let dom = ((o["dom"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]) ?? [:]
        let counters = (o["counters"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Int]
        return Probe(dom: dom, counters: counters, refused: o["refused"] as? [String] ?? [], denied: o["denied"] as? [String] ?? [],
                     truncated: o["truncated"] as? Bool ?? false)
    }

    static func mergeCounters(_ c: [String: Int], add: (SceneCheckFinding.Severity, String, String, Int?) -> Void) {
        func phases(_ k: String) -> String {
            let p = ["load", "ready", "init", "seek", "idle"].filter { (c["\(k)@\($0)"] ?? 0) > 0 }
            return p.isEmpty ? "" : " (during \(p.joined(separator: ", ")))"
        }
        if (c["raf"] ?? 0) > 0 { add(.error, "forbidden.raf", "The page calls requestAnimationFrame\(phases("raf")). Offscreen pages never get animation frames, so that drawing never happens. Draw inside seek(frame).", nil) }
        if (c["timer"] ?? 0) > 0 { add(.error, "forbidden.timer", "The page uses setTimeout, setInterval or requestIdleCallback\(phases("timer")). The frame must be finished when seek(frame) resolves, without timers.", nil) }
        if (c["clock"] ?? 0) > 0 { add(.error, "forbidden.clock", "The page reads the clock (Date or performance.now)\(phases("clock")). Compute time from the frame number: t = frame / fps.", nil) }
        if (c["random"] ?? 0) > 0 { add(.error, "forbidden.random", "The page calls Math.random\(phases("random")). Use a small seeded generator so every frame comes out the same each time.", nil) }
        if (c["network"] ?? 0) > 0 { add(.error, "forbidden.network", "The page fetches an address outside the scene folder\(phases("network")). Scenes get their data from init(data); only files in the scene folder can load.", nil) }
        if (c["storage"] ?? 0) > 0 { add(.error, "forbidden.storage", "The page writes cookies or storage\(phases("storage")). Nothing may be kept between frames, and storage is empty every time.", nil) }
        if (c["animate"] ?? 0) > 0 { add(.warning, "animate", "The page calls element.animate(). That is only safe if each animation is paused and its currentTime set from the frame in seek(frame).", nil) }
    }

    struct AlphaStats { var visible: Int; var opaque: Int }
    static func alphaStats(_ p: UnsafeRawPointer, count: Int) -> AlphaStats {
        let b = p.assumingMemoryBound(to: UInt8.self)
        var visible = 0, opaque = 0
        var i = 3
        while i < count * 4 { let a = b[i]; if a > 8 { visible += 1 }; if a == 255 { opaque += 1 }; i += 4 }
        return AlphaStats(visible: visible, opaque: opaque)
    }

    /// The one formatter for numbers that come from the page (sizes, positions, text heights): whole numbers, bounded to
    /// ±10⁹ before any conversion, "?" for what isn't finite. Never `Int(…)` on a page's value: 1e20 would trap.
    static func num(_ d: Double) -> String { d.isFinite ? String(Int(max(-1e9, min(1e9, d)).rounded())) : "?" }

    /// A layer root that doesn't cover the frame, in the page's own (bounded) numbers; nil when it does.
    static func layerSizeNote(_ root: [String: Any], el: String, name: String, width W: Int, height H: Int) -> String? {
        let w = root["w"] as? Double ?? 0, h = root["h"] as? Double ?? 0, x = root["x"] as? Double ?? 0, y = root["y"] as? Double ?? 0
        guard !(abs(w - Double(W)) <= 1 && abs(h - Double(H)) <= 1 && abs(x) <= 1 && abs(y) <= 1) else { return nil }
        return "\(el) (layer \(name)) is \(num(w))x\(num(h)) at \(num(x)),\(num(y)); a layer element should cover the whole \(W)x\(H) frame."
    }

    /// Findings from one probe: text size and edges, media, blend modes, fonts. No page text in a format string.
    /// The biggest text a frame shows inside the frame: its font size times its scale; nil when it shows none.
    static func biggestText(_ dom: [String: Any], width W: Int, height H: Int) -> Double? {
        (dom["texts"] as? [[String: Any]] ?? []).compactMap { t -> Double? in
            let x0 = t["x0"] as? Double ?? 0, y0 = t["y0"] as? Double ?? 0, x1 = t["x1"] as? Double ?? 0, y1 = t["y1"] as? Double ?? 0
            guard x1 > 0, y1 > 0, x0 < Double(W), y0 < Double(H), let px = t["px"] as? Double, px > 0 else { return nil }
            return px
        }.max()
    }

    static func geometry(_ dom: [String: Any], frame n: Int, width W: Int, height H: Int, minPx: Double) -> [SceneCheckFinding] {
        measured(dom, frame: n, width: W, height: H, minPx: minPx).map(\.finding)
    }

    /// The same findings, each with what it is about (the problem, the element, its words without digits), so a check
    /// names one problem once, at the first frame it shows, and a counting label isn't named again at every frame.
    static func measured(_ dom: [String: Any], frame n: Int, width W: Int, height H: Int,
                         minPx: Double) -> [(finding: SceneCheckFinding, subject: String)] {
        var out: [(finding: SceneCheckFinding, subject: String)] = []
        var about = ""
        func add(_ s: SceneCheckFinding.Severity, _ c: String, _ m: String) {
            out.append((SceneCheckFinding(severity: s, code: c, message: m, frame: n), c + "|" + about))
        }
        func i(_ d: Double) -> String { num(d) }
        let docW = dom["docW"] as? Double ?? 0, docH = dom["docH"] as? Double ?? 0
        if docW > Double(W) + 1 || docH > Double(H) + 1 {
            add(.warning, "overflow", "At frame \(n) the page is \(i(max(docW, Double(W))))x\(i(max(docH, Double(H)))), larger than the \(W)x\(H) frame; anything outside is never seen. Set overflow:hidden on html and body and keep content inside the frame.")
        }
        for t in dom["texts"] as? [[String: Any]] ?? [] {
            let text = q(t["text"] as? String ?? ""), x0 = t["x0"] as? Double ?? 0, y0 = t["y0"] as? Double ?? 0
            let x1 = t["x1"] as? Double ?? 0, y1 = t["y1"] as? Double ?? 0, px = t["px"] as? Double ?? 0
            let inside = x1 > 0 && y1 > 0 && x0 < Double(W) && y0 < Double(H)
            if !inside { continue }  // wholly outside the frame: not shown, not a cut
            about = (t["el"] as? String ?? "") + "|" + String((t["text"] as? String ?? "").filter { !$0.isNumber })
            if t["layer"] is NSNull || t["layer"] == nil {
                add(.error, "outsideLayers", "At frame \(n) text \(text) is not inside any data-layer element, so it would show in every layer.")
            }
            var edges: [String] = []
            if x0 < -1 { edges.append("left edge (starts at x=\(i(x0)))") }
            if x1 > Double(W) + 1 { edges.append("right edge (ends at x=\(i(x1)); the frame is \(W) wide)") }
            if y0 < -1 { edges.append("top edge (starts at y=\(i(y0)))") }
            if y1 > Double(H) + 1 { edges.append("bottom edge (ends at y=\(i(y1)); the frame is \(H) high)") }
            if !edges.isEmpty { add(.error, "textCut", "At frame \(n) text \(text) is cut off at the \(edges.joined(separator: " and ")).") }
            if t["clipped"] as? Bool == true { add(.error, "textClipped", "At frame \(n) text \(text) does not fit the box around it and is cut off.") }
            if px > 0 && px < minPx {
                add(.error, "textSmall", "At frame \(n) text \(text) is drawn \(i(px)) px high; under \(i(minPx)) px is hard to read on a phone.")
            }
        }
        for e in dom["outsideRoots"] as? [String] ?? [] { about = e; add(.warning, "outsideLayers", "At frame \(n), \(q(e)) is not inside any data-layer element; if it is visible it shows in every layer.") }
        for e in dom["media"] as? [String] ?? [] { about = e; add(.error, "forbidden.media", "The page contains \(q(e)). Scenes can't use video, audio, frames or plugins; VoxClip draws the video and plays the sound.") }
        for e in (dom["blend"] as? [String] ?? []).prefix(3) { about = e; add(.warning, "blend", "\(q(e)) uses mix-blend-mode or backdrop-filter, which can't blend with the video underneath; the result will differ from the page.") }
        for f in dom["fonts"] as? [String] ?? [] { about = f; add(.warning, "font", "The font \(q(f)) was not loaded at frame \(n). Wait for every font in ready (document.fonts.load).") }
        return out
    }

    // MARK: frames and values

    /// The first frame at or after `seconds`, in 0...last, or nil for a time that isn't a finite number in the movie's
    /// range. Doubles are clamped before any conversion to Int.
    static func frameAt(_ seconds: Double, fps: Double, last: Int) -> Int? {
        let f = (seconds * fps - 1e-6).rounded(.up)   // frame n shows time n / fps; the tolerance absorbs 0.1 * 30 = 3.0000000000000004
        guard !f.isNaN, f <= Double(last) else { return nil }
        return f <= 0 ? 0 : Int(f)
    }

    /// The frames a beat is visible in (n / fps in start ..< end): its first, about 0.1 s in, middle, about 0.1 s before its
    /// end, and last; nil if none.
    static func beatFrames(start s: Double, end e: Double, fps: Double, last: Int) -> [Int]? {
        guard s.isFinite, e.isFinite, e > s, let a = frameAt(s, fps: fps, last: last) else { return nil }
        let endFrame = (e * fps - 1e-6).rounded(.up) - 1     // the last frame whose time is before e
        guard !endFrame.isNaN, endFrame >= Double(a) else { return nil }
        let b = endFrame >= Double(last) ? last : Int(endFrame)
        // Also about 0.1 s inside each end, where a short movement (a landing, a leaving) still runs: its length counts.
        let inset = Int((0.1 * fps).rounded())
        return Array(Set([a, min(b, a + inset), a + (b - a) / 2, max(a, b - inset), b])).sorted()
    }

    /// Frames spread over the scene, plus up to 8 frames from the beats (their middles).
    static func sampleFrames(spec: SceneSpec, data: [String: Any], count: Int) -> [Int] {
        let last = spec.frameCount - 1
        var set = Set<Int>()
        let k = max(1, min(count, spec.frameCount))
        for i in 0..<k { set.insert(k == 1 ? 0 : Int((Double(i) * Double(last) / Double(k - 1)).rounded())) }
        var extra = 0
        for b in beats(data, limit: 64) where extra < 8 {
            if let f = beatFrames(start: b.start, end: b.end, fps: spec.fps, last: last), set.insert(f[f.count / 2]).inserted { extra += 1 }
        }
        return set.sorted()
    }

    struct Beat { var start: Double; var end: Double }
    /// Objects with numeric start and end, in seconds, walked with a work list (no recursion), at most `limit`.
    static func beats(_ root: Any, limit: Int) -> [Beat] {
        var out: [Beat] = [], stack: [Any] = [root], seen = 0
        while let v = stack.popLast(), out.count < limit, seen < 200_000 {
            seen += 1
            if let o = v as? [String: Any] {
                if let s = (o["start"] as? NSNumber)?.doubleValue, let e = (o["end"] as? NSNumber)?.doubleValue, s.isFinite, e.isFinite, e > s { out.append(Beat(start: s, end: e)) }
                stack.append(contentsOf: o.keys.sorted().reversed().map { o[$0]! })
            } else if let a = v as? [Any] { stack.append(contentsOf: a.reversed()) }
        }
        return out
    }

    struct Leaf { var path: String; var keys: [Any]; var display: String; var frames: [Int]? }
    struct Walk { var leaves: [Leaf]; var total: Int }
    /// Labels and anchors the checker never changes.
    static let skipKeys: Set<String> = ["id", "ids", "name", "names", "key", "note", "notes", "comment", "description", "version", "schema", "file", "src", "font"]
    static func skipped(_ k: String) -> Bool {
        let l = k.lowercased()
        return skipKeys.contains(l) || l.hasPrefix("_") || l.hasPrefix("$") || l.contains("word")
            || l.hasSuffix("_id") || k.hasSuffix("Id") || k.hasSuffix("Ids") || k.hasSuffix("ID")
    }

    /// Every value Claude could have written into the page instead of reading it (strings, numbers, booleans), breadth
    /// first, never changing ids, names, word anchors or file names. Counts them all and keeps the first `keep`.
    /// Each node holds only its parent's number and its own key or index, so no path is copied per node; the text of a
    /// path is made only for the values kept. Cancellation is checked inside the walk, also while one container is
    /// expanded.
    static func valueLeaves(_ root: [String: Any], fps: Double = 30, frameCount: Int = 1_000_000, keep: Int = 40, files: Set<String> = []) throws -> Walk {
        enum Step { case key(String), index(Int) }
        struct Node { var value: Any; var parent: Int; var step: Step?; var beat: (Double, Double)? }
        var nodes: [Node] = [Node(value: root, parent: -1, step: nil, beat: nil)]
        var head = 0, total = 0, work = 0
        var out: [Leaf] = []
        let last = frameCount - 1
        func tick() throws { work &+= 1; if work & 4095 == 0 { try Task.checkCancellation() } }
        /// The keys from the root through node `i` and then `step`, and their text (display only: at most 300 characters).
        func trail(_ i: Int, _ step: Step) -> (String, [Any]) {
            var steps: [Step] = [step]
            var j = i
            while j > 0, let s = nodes[j].step { steps.append(s); j = nodes[j].parent }
            var path = "", keys: [Any] = []
            for s in steps.reversed() {
                switch s {
                case .key(let k): keys.append(k); if path.count < 300 { path += path.isEmpty ? String(k.prefix(300)) : "." + k.prefix(300) }
                case .index(let n): keys.append(n); if path.count < 300 { path += "[\(n)]" }
                }
            }
            return (path.count > 300 ? String(path.prefix(300)) + "…" : path, keys)
        }
        /// A child of node `parent`: a container waits its turn (breadth first); a value is taken at once, so only
        /// containers are ever held.
        func visit(_ value: Any, _ parent: Int, _ step: Step, _ beat: (Double, Double)?) throws {
            try tick()
            if value is [String: Any] || value is [Any] { nodes.append(Node(value: value, parent: parent, step: step, beat: beat)); return }
            if value is NSNull { return }
            if let s = value as? String, isFileName(s, files: files) { return }
            if let n = value as? NSNumber, !n.doubleValue.isFinite { return }
            total += 1
            guard out.count < keep else { return }
            let display: String
            if let s = value as? String { display = q(s) } else { display = "\(value)" }
            let (path, keys) = trail(parent, step)
            out.append(Leaf(path: path, keys: keys, display: display, frames: beat.flatMap { beatFrames(start: $0.0, end: $0.1, fps: fps, last: last) }))
        }
        while head < nodes.count {
            try tick()
            let node = nodes[head], me = head
            head += 1
            if let o = node.value as? [String: Any] {
                var b = node.beat
                if let s = (o["start"] as? NSNumber)?.doubleValue, let e = (o["end"] as? NSNumber)?.doubleValue, s.isFinite, e.isFinite, e > s { b = (s, e) }
                for k in o.keys.sorted() where !skipped(k) { try visit(o[k]!, me, .key(k), b) }
            } else if let a = node.value as? [Any] {
                for (i, x) in a.enumerated() { try visit(x, me, .index(i), node.beat) }
            }
        }
        return Walk(leaves: out, total: total)
    }

    static func isFileName(_ s: String, files: Set<String>) -> Bool {
        if files.contains(s) || files.contains(String(s.drop { $0 == "." || $0 == "/" })) { return true }
        let ext = (s as NSString).pathExtension.lowercased()
        return !ext.isEmpty && SceneFolder.types[ext] != nil && !s.contains(" ")
    }

    /// The data with one value changed, within what the value can be, so that if the page uses it the picture changes.
    /// Numbers stay finite doubles.
    static func mutated(_ root: [String: Any], _ leaf: Leaf) -> [String: Any]? {
        func change(_ v: Any, key: Any?, parent: [String: Any]?) -> Any? {
            if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return !n.boolValue }
            if let n = v as? NSNumber {
                let x = n.doubleValue
                guard x.isFinite else { return nil }
                if let k = key as? String, let p = parent, let s = (p["start"] as? NSNumber)?.doubleValue, let e = (p["end"] as? NSNumber)?.doubleValue,
                   s.isFinite, e.isFinite, e > s {
                    if k == "start" { return NSNumber(value: s + 0.75 * (e - s)) }   // the beat's first frames now come before it starts
                    if k == "end" { return NSNumber(value: s + 0.25 * (e - s)) }     // ... its last frames after it ends
                }
                let share = x > 0 && x <= 1   // a share, an opacity, a scale: stays in 0...1
                let y = share ? (x > 0.5 ? x - 0.37 : x + 0.37) : x == 0 ? 37 : x * 1.5 + 7
                guard y.isFinite else { return nil }
                return NSNumber(value: !share && x == x.rounded() && abs(y) < 9e15 ? y.rounded() : y)
            }
            if let s = v as? String {
                if s.range(of: "^(#[0-9a-fA-F]{3,8}|rgba?\\(.*\\)|hsla?\\(.*\\))$", options: .regularExpression) != nil {
                    return s.lowercased() == "#13ff57" ? "#ff5713" : "#13ff57"
                }
                if s.isEmpty { return "X" }
                let r = String(s.reversed())
                return r == s ? s + "X" : r
            }
            return nil
        }
        func set(_ v: Any, _ keys: ArraySlice<Any>, parent: [String: Any]?) -> Any? {
            guard let k = keys.first else { return change(v, key: nil, parent: parent) }
            if var o = v as? [String: Any], let ks = k as? String, let child = o[ks] {
                if keys.count == 1 { guard let c = change(child, key: ks, parent: o) else { return nil }; o[ks] = c; return o }
                guard let c = set(child, keys.dropFirst(), parent: o) else { return nil }
                o[ks] = c; return o
            }
            if var a = v as? [Any], let i = k as? Int, i < a.count {
                guard let c = set(a[i], keys.dropFirst(), parent: nil) else { return nil }
                a[i] = c; return a
            }
            return nil
        }
        return set(root, leaf.keys[...], parent: nil) as? [String: Any]
    }

    /// Words the contract forbids, found in the page's own files: hints only. Comments are not skipped, so a page that
    /// explains why it avoids Math.random gets a hint, never an error; the run decides.
    static func staticScan(_ folder: SceneFolder) -> [SceneCheckFinding] {
        let rules: [(String, String, String)] = [
            ("requestAnimationFrame", "forbidden.raf", "requestAnimationFrame; offscreen pages never get animation frames. Draw inside seek(frame)."),
            ("\\b(setTimeout|setInterval|requestIdleCallback)\\s*\\(", "forbidden.timer", "a timer; the frame must be finished when seek(frame) resolves."),
            ("(Date\\.now|new Date\\s*\\(\\s*\\)|performance\\.now)", "forbidden.clock", "a clock read; compute time from the frame number (t = frame / fps)."),
            ("Math\\.random", "forbidden.random", "Math.random; use a seeded generator so frames come out the same every time."),
            ("(@keyframes|\\banimation\\s*:|\\banimation-name\\s*:)", "forbidden.cssAnimation", "a CSS animation, which follows the clock; compute every value from the frame."),
            ("<(video|audio|iframe|object|embed)\\b", "forbidden.media", "a video, audio, frame or plugin element; scenes draw graphics only."),
            ("(https?:)?//(?!www\\.w3\\.org)[a-z0-9.-]+\\.[a-z]{2,}/", "forbidden.network", "an address on the internet; only files in the scene folder can load."),
            ("(mix-blend-mode|backdrop-filter)", "blend", "mix-blend-mode or backdrop-filter, which can't blend with the video underneath."),
            ("\\b(localStorage|sessionStorage|indexedDB|document\\.cookie)\\b", "forbidden.storage", "storage; nothing may be kept between frames, and storage is empty every time."),
        ]
        var out: [SceneCheckFinding] = []
        for f in folder.files where ["text/html", "text/javascript", "text/css"].contains(f.mime) {
            let text = String(decoding: f.data, as: UTF8.self)
            for (pattern, code, what) in rules {
                guard !out.contains(where: { $0.code == code }), let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
                let line = text[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                out.append(SceneCheckFinding(severity: .hint, code: code, message: "\(q(f.path)) line \(line) has \(what)", frame: nil))
            }
        }
        return out
    }
}
