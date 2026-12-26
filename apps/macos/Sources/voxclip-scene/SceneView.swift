import AppKit
import Network
import WebKit
import VoxClipSceneClient

struct HelperError: Error {
    var failure: Failure
    /// The same error, with the phase it happened in if it has none yet.
    func during(_ phase: String) -> HelperError { var e = self; e.failure.phase = e.failure.phase ?? phase; return e }
}

/// Runs `body`, naming `phase` in any page error it throws.
@MainActor func phase<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
    do { return try await body() } catch let e as HelperError { throw e.during(name) }
}

/// Serves `scene://<host>/<path>` from the asset pack, by exact path. Nothing on disk is ever opened.
final class SceneSchemeHandler: NSObject, WKURLSchemeHandler {
    /// The keep-awake navigation's address. No scene file can have it (names starting with "." are never packed), so
    /// a page asking for it is refused like any missing file.
    static let holdPath = "/.voxclip-hold"
    let pack: AssetPackReader
    let host: String
    let csp: String?
    private(set) var refused: [String] = []

    init(pack: AssetPackReader, host: String, csp: String?) { self.pack = pack; self.host = host; self.csp = csp }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == "scene", url.host == host, task.request.httpMethod ?? "GET" == "GET",
              let (entry, bytes) = pack.lookup(urlPath: url.path) else {
            if refused.count < 200 { refused.append(String((task.request.url?.absoluteString ?? "?").prefix(160))) }
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        var headers = ["Content-Type": entry.mime, "Content-Length": "\(bytes.count)", "Cache-Control": "no-store",
                       "X-Content-Type-Options": "nosniff"]
        if let csp, entry.mime == "text/html" || entry.mime == "image/svg+xml" { headers["Content-Security-Policy"] = csp }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(resp)
        task.didReceive(Data(bytes))
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Allows exactly one navigation at a time (the scene URL, main frame), holds the host's keep-awake navigation
/// undecided, and denies every other navigation, window, panel, permission and download. Only the page's own
/// navigation ends `onFinish`.
final class Fence: NSObject, WKNavigationDelegate, WKUIDelegate {
    var allowURL: URL?
    /// Keep-awake navigations the host started that WebKit has not asked about yet, oldest first. Each has its own
    /// address (the hold path and a random query), so a page can't pass for one. Only the newest (`holdWanted`) is
    /// held; an older one, asked about after a newer start, a reload or close, is cancelled without a note.
    private var holdsAsked: [URL] = []
    private var holdWanted: URL?
    /// The keep-awake navigation's policy decision, held until the next job replaces it: WebKit counts the page as
    /// loading (and keeps its process at foreground priority for about 30 s) while it waits, and the page's own loads
    /// keep working. Allowing it instead and
    /// holding its response makes every later load of the page fail (doc/spec/scenes.md section 11).
    var heldDecision: (@MainActor @Sendable (WKNavigationActionPolicy) -> Void)?
    /// The page's load, and the host's hold navigation: their callbacks are told apart by identity.
    var page: WKNavigation?
    var hold: WKNavigation?
    var log: [String] = []
    var onFinish: ((Result<Void, Error>) -> Void)?
    var onTerminate: (() -> Void)?

    private func note(_ s: String) { if log.count < 200 { log.append(s) } }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if let u = action.request.url, let a = allowURL, u == a, action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload {
            allowURL = nil; decisionHandler(.allow); return
        }
        if let u = action.request.url, let i = holdsAsked.firstIndex(of: u) {
            holdsAsked.remove(at: i)
            if u == holdWanted, action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload {
                heldDecision?(.cancel)   // a decision handler is always called exactly once
                heldDecision = decisionHandler
            } else { decisionHandler(.cancel) }
            return
        }
        // Subframes: only about:blank (scripts can make those without a fetch; CSP forbids every other frame source).
        if action.targetFrame?.isMainFrame == false, action.request.url?.absoluteString == "about:blank" { decisionHandler(.allow); return }
        note("navigation denied: \(action.request.url?.absoluteString.prefix(120) ?? "?")")
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { end(navigation, .success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { end(navigation, .failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        end(navigation, .failure(error))
    }
    /// Ends the keep-awake navigation and starts a fresh one at `base` (the hold path on the scene's host) with a new query.
    func startHold(_ base: URL, in web: WKWebView) {
        release()
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        c.query = UUID().uuidString
        guard let u = c.url else { return }
        holdsAsked.append(u)
        if holdsAsked.count > 16 { holdsAsked.removeFirst() }   // ones WebKit dropped without asking
        holdWanted = u
        hold = web.load(URLRequest(url: u))
    }

    /// Whether the newest keep-awake navigation is still on (not ended by the page, a reload or close).
    var holding: Bool { hold != nil }

    /// Ends the keep-awake navigation (before each new one, a reload and on close).
    func release() {
        holdWanted = nil; hold = nil
        heldDecision?(.cancel); heldDecision = nil
    }

    /// The hold ending (window.stop, a page's own navigation attempt, our reload or close) is never a page error.
    private func end(_ n: WKNavigation?, _ r: Result<Void, Error>) {
        if let n, n === hold { hold = nil; return }
        guard let n, n === page else { return }
        page = nil
        onFinish?(r); onFinish = nil
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { note("web process ended"); onTerminate?() }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        note("window.open denied: \(action.request.url?.absoluteString.prefix(120) ?? "?")"); return nil
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable () -> Void) { note("alert swallowed"); completionHandler() }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) { note("confirm swallowed"); completionHandler(false) }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        note("prompt swallowed"); completionHandler(nil)
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        note("camera/microphone denied"); decisionHandler(.deny)
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) { note("open panel denied"); completionHandler(nil) }
    func webViewDidClose(_ webView: WKWebView) { note("window.close ignored") }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        note("download cancelled"); download.cancel { _ in }
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        note("download cancelled"); download.cancel { _ in }
    }
}

/// Which locks a test build may switch off. Release builds have no such switch: the set is always empty there.
/// `proxyPort` (test builds only) points the dead proxy at a test listener, to see what would have left the Mac.
struct Locks: Sendable {
    var disabled: Set<String> = []
    var proxyPort: UInt16?
    func on(_ name: String) -> Bool { !disabled.contains(name) }
    static let all = ["nonPersistentStore", "sceneFilesOnly", "csp", "blockAllRules", "deadProxy", "removeWebRTC", "denyNavigation",
                      "denyPermissions", "noUserGesture", "noWindow", "isolatedHostScripts"]
}

/// The helper's only line into the page: a reply-capable message handler that exists in the isolated world only. The
/// loop script there posts its last result and gets the next job as the reply. Nothing is ever evaluated from outside,
/// so the page never counts as clicked by the person (no user gesture, no clipboard, no pickers).
@MainActor final class JobChannel: NSObject, WKScriptMessageHandlerWithReply {
    let world: WKContentWorld
    private var reply: ((Any?, String?) -> Void)?
    private var result: CheckedContinuation<Any?, Error>?
    private var hello: CheckedContinuation<Void, Error>?
    private var running = false
    /// One hello per load by the host: `reset` arms it again. A second one comes from a document the page made itself.
    private var helloExpected = true
    /// Set when the page replaced its own document: the view is ended and every job fails with this.
    private(set) var replaced: HelperError?
    static let replacedError = HelperError(failure: Failure(kind: .pageError, message: "the page replaced its own document (document.open, document.write after loading, or a reload) while VoxClip was drawing it. A scene changes its document only through the DOM."))

    init(world: WKContentWorld) { self.world = world }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.world == world else { replyHandler(nil, "no"); return }
        let isHello = (message.body as? [String: Any])?["hello"] as? Bool == true
        // A second hello, during a job or between two, is a document the page made: it never ran ready or init.
        if replaced != nil || (isHello && !helloExpected) { replyHandler(nil, "gone"); endReplaced(); return }
        if isHello { helloExpected = false }
        reply?(nil, "gone")   // a reply handler is always called once
        reply = replyHandler
        if let r = result { result = nil; r.resume(returning: message.body) }
        else if let h = hello { hello = nil; h.resume() }
    }

    private func endReplaced() {
        let e = Self.replacedError
        replaced = e
        reply?(nil, "gone"); reply = nil
        if let r = result { result = nil; r.resume(throwing: e) }
        if let h = hello { hello = nil; h.resume(throwing: e) }
    }

    /// Hands one job to the loop and waits for its answer.
    func run(_ job: [String: Any]) async throws -> [String: Any] {
        if let e = replaced { throw e }
        guard !running else { throw HelperError(failure: Failure(kind: .internalError, message: "two jobs at once on one view")) }
        running = true
        defer { running = false }
        if reply == nil { try await withCheckedThrowingContinuation { hello = $0 } }
        guard let r = reply else { throw HelperError(failure: Failure(kind: .internalError, message: "the job loop is gone")) }
        reply = nil
        let body = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any?, Error>) in
            result = c
            r(job, nil)
        }
        guard let d = body as? [String: Any] else {
            throw HelperError(failure: Failure(kind: .internalError, message: "the job loop answered something unreadable"))
        }
        if d["ok"] as? Bool == true { return d }
        if let code = d["code"] as? String {
            throw HelperError(failure: Failure(kind: .contract, message: Self.sentence(code, element: d["el"] as? String)))
        }
        // Page text: quoted, never part of a sentence of ours.
        let line = (d["line"] as? Int).flatMap { $0 > 0 ? " on line \($0)" : nil } ?? ""
        throw HelperError(failure: Failure(kind: .pageError, message: "the page threw \(PageText.quote((d["error"] as? String) ?? ""))\(line)."))
    }

    /// Fixed sentences for what the page did wrong; the only page text in them is quoted.
    static func sentence(_ code: String, element: String?) -> String {
        switch code {
        case "noScene": return "window.scene is missing. Define window.scene = { ready, init(data, info), seek(frame) }."
        case "noSeek": return "window.scene.seek is not a function."
        case "noInit": return "window.scene.init is not a function. The page takes its data from init(data, info)."
        case "noReady": return "window.scene.ready is not a promise. Use a promise that resolves when the fonts and files the page always needs are ready."
        case "background": return "The page's CSS overrides the background VoxClip puts behind the page while it takes a picture (an html or :root background with !important). Remove it: html, body and the layers stay transparent."
        case "layerShows": return "The page's CSS keeps the layer \(PageText.quote(element ?? "")) visible while VoxClip draws another layer (visibility or opacity with !important). Remove it: VoxClip shows and hides the layer elements itself."
        default: return "The page changed VoxClip's data-vx attributes or vx: events. Leave them alone."
        }
    }

    /// The document is going away (reload or close): nobody answers the waiting job any more.
    func reset(_ why: String) {
        reply?(nil, "gone"); reply = nil
        if let r = result { result = nil; r.resume(throwing: HelperError(failure: Failure(kind: .pageError, message: why))) }
        helloExpected = true; replaced = nil
    }

    func close() {
        reset("the view closed")
        if let h = hello { hello = nil; h.resume(throwing: HelperError(failure: Failure(kind: .internalError, message: "the view closed"))) }
    }
}

/// One offscreen web view drawing one scene page. No window, ever.
@MainActor final class SceneView {
    let index: Int
    let web: WKWebView
    let fence = Fence()
    let handler: SceneSchemeHandler
    let size: CGSize
    let url: URL
    let holdURL: URL
    /// Test builds can switch it off (`--test-disable keepAwake`) to compare.
    let keepsAwake: Bool
    /// Test and experiment builds can switch the style check off to time it (`--test-disable styleCheck`); always on otherwise.
    let checksStyle: Bool
    /// Where this frame's picture time went (ms): show, check, raw, bitmap. Reset by the helper per frame.
    var parts: [String: Double] = [:]
    let check: Bool
    let info: [String: Any]
    let world = WKContentWorld.world(name: "voxclip")
    let channel: JobChannel
    private(set) var scale: CGFloat = 0
    var current: Int?
    var busy = false
    var onTerminate: (() -> Void)? { didSet { fence.onTerminate = onTerminate } }

    init(index: Int, open r: OpenRequest, pack: AssetPackReader, rules: WKContentRuleList?, locks: Locks) {
        self.index = index
        size = CGSize(width: r.width, height: r.height)
        check = r.check
        info = ["width": r.width, "height": r.height, "fps": r.fps, "frames": r.frameCount]
        var q = URLComponents()
        q.scheme = "scene"; q.host = r.host; q.path = "/index.html"
        q.queryItems = [URLQueryItem(name: "w", value: "\(r.width)"), URLQueryItem(name: "h", value: "\(r.height)"),
                        URLQueryItem(name: "fps", value: "\(r.fps)"), URLQueryItem(name: "frames", value: "\(r.frameCount)")]
        url = q.url!
        var hq = URLComponents(); hq.scheme = "scene"; hq.host = r.host; hq.path = SceneSchemeHandler.holdPath
        holdURL = hq.url!
        keepsAwake = locks.on("keepAwake")
        checksStyle = locks.on("styleCheck")
        handler = SceneSchemeHandler(pack: pack, host: r.host, csp: locks.on("csp") ? Scripts.csp : nil)
        channel = JobChannel(world: world)
        let c = WKWebViewConfiguration()
        if locks.on("nonPersistentStore") { c.websiteDataStore = .nonPersistent() }
        if locks.on("deadProxy") {
            // A clicked link opens a connection before the navigation is refused, so CSP and the rules come too late
            // (the break-out review). Every connection goes to a proxy that does not exist, with no way around it:
            // host names reach the proxy, never DNS. macOS skips proxies for 127.0.0.1, which carries no data out.
            var dead = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: locks.proxyPort ?? 9)!))
            dead.allowFailover = false
            c.websiteDataStore.proxyConfigurations = [dead]
        }
        c.setURLSchemeHandler(handler, forURLScheme: "scene")
        c.defaultWebpagePreferences.allowsContentJavaScript = true
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        c.preferences.inactiveSchedulingPolicy = .none
        c.preferences.isFraudulentWebsiteWarningEnabled = false
        c.preferences.isElementFullscreenEnabled = false
        c.preferences.isTextInteractionEnabled = false
        c.preferences.isSiteSpecificQuirksModeEnabled = false
        c.mediaTypesRequiringUserActionForPlayback = .all
        c.allowsAirPlayForMediaPlayback = false
        c.suppressesIncrementalRendering = true
        c.upgradeKnownHostsToHTTPS = false
        let ucc = c.userContentController
        if let rules, locks.on("blockAllRules") { ucc.add(rules) }
        if locks.on("removeWebRTC") {
            ucc.addUserScript(WKUserScript(source: Scripts.harden, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        ucc.addUserScript(WKUserScript(source: Scripts.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if r.check { ucc.addUserScript(WKUserScript(source: Scripts.instrument, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        let hostWorld: WKContentWorld = locks.on("isolatedHostScripts") ? world : .page
        ucc.addUserScript(WKUserScript(source: Scripts.violations, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: hostWorld))
        ucc.addUserScript(WKUserScript(source: Scripts.loop, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: hostWorld))
        ucc.addScriptMessageHandler(channel, contentWorld: hostWorld, name: "vx")
        web = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: c)
        web.navigationDelegate = fence
        web.uiDelegate = fence
        web.allowsBackForwardNavigationGestures = false
        web.allowsMagnification = false
        web.allowsLinkPreview = false
    }

    func load() async throws {
        fence.release()     // the keep-awake navigation first; its end is ignored by identity
        web.stopLoading()
        channel.reset("the page was loaded again")
        fence.allowURL = url
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            fence.onFinish = { c.resume(with: $0) }
            fence.page = web.load(URLRequest(url: url))
        }
        keepAwake()
    }

    /// A page in a view without a window naps: WebKit drops its process to background priority, and a reply to a
    /// script message does not wake it (doc/spec/scenes.md section 11). While WebKit thinks the page is loading, it keeps the process at
    /// foreground priority. So after the page has loaded, the host starts one more navigation, on the scene's own host,
    /// and doesn't decide its policy: it never starts, the page stays, `load` has fired, nothing is clicked, and the
    /// page's own loads keep working. WebKit keeps a loading page at foreground priority for only about 30 s per
    /// navigation (measured: 47 for 30 s, then 4 although the navigation still waits). So a job starts a fresh one
    /// when the page ended it (`window.stop()`, a navigation of its own) or when it is over 10 s old: every job has at
    /// least 20 s of the window, and an idle preview naps after it. No timer, so it can't run away.
    func keepAwake() {
        guard keepsAwake, fence.page == nil else { return }
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC)   // runs on in sleep: a hold from before sleep is replaced
        if web.isLoading, fence.holding, now &- holdStarted < 10_000_000_000 { return }
        holdStarted = now
        fence.startHold(holdURL, in: web)
    }
    private var holdStarted: UInt64 = 0

    /// Every job wakes the page first.
    private func job(_ j: [String: Any]) async throws -> [String: Any] {
        keepAwake()
        return try await channel.run(j)
    }

    /// The page's own `ready`, then `init(data, info)`, run by the page-world bridge.
    func readyInit(json: Any) async throws {
        _ = try await job(["kind": "page", "job": ["kind": "init", "data": json, "info": info]])
    }

    func seek(_ n: Int) async throws {
        current = nil
        _ = try await job(["kind": "page", "job": ["kind": "seek", "n": n]])
        current = n
    }

    /// The background behind the page and which layer roots show. `layer` nil: all; "": none. Fails with a contract
    /// error when the page's CSS keeps the background or a hidden layer from changing.
    func show(layer: String?, background: String) async throws {
        let t0 = now()
        defer { parts["show", default: 0] += (now() - t0) * 1000 }
        let d = try await job(["kind": "show", "css": Scripts.css(layer: layer, background: background),
                               "expect": Scripts.computed(background), "layer": layer ?? NSNull(), "check": checksStyle])
        if let c = d["checkMs"] as? Double, c.isFinite { parts["check", default: 0] += c }
    }


    /// The checker's measurements of the DOM as JSON, and whether they were cut short.
    func probe() async throws -> (String, Bool) {
        let d = try await job(["kind": "probe"])
        return ((d["value"] as? String) ?? "{}", d["truncated"] as? Bool == true)
    }

    func counters() async throws -> String {
        let d = try await job(["kind": "page", "job": ["kind": "counters"]])
        return (d["value"] as? String) ?? "null"
    }

    /// Burns processor time in this view's web process, so the client can tell its process apart.
    func burn(ms: Int) async throws { _ = try await job(["kind": "burn", "ms": ms]) }

    /// Exactly width x height pixels: `snapshotWidth` is in points, so divide by the backing scale found on first use.
    func snapshot() async throws -> CGImage {
        if scale == 0 {
            let probe = try await rawSnapshot(width: nil)
            scale = CGFloat(probe.width) / size.width
        }
        let img = try await rawSnapshot(width: size.width / scale)
        if let e = channel.replaced { throw e }   // the document changed while the picture was taken
        guard img.width == Int(size.width), img.height == Int(size.height) else {
            throw HelperError(failure: Failure(kind: .internalError, message: "snapshot was \(img.width)x\(img.height), wanted \(Int(size.width))x\(Int(size.height))"))
        }
        return img
    }

    private func rawSnapshot(width: CGFloat?) async throws -> CGImage {
        let cfg = WKSnapshotConfiguration()
        cfg.rect = CGRect(origin: .zero, size: size)
        if let width { cfg.snapshotWidth = NSNumber(value: Double(width)) }
        cfg.afterScreenUpdates = true
        let t0 = now()
        let image = try await web.takeSnapshot(configuration: cfg)
        let t1 = now()
        defer { parts["raw", default: 0] += (t1 - t0) * 1000; parts["bitmap", default: 0] += (now() - t1) * 1000 }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw HelperError(failure: Failure(kind: .internalError, message: "snapshot had no bitmap"))
        }
        return cg
    }

    func close() {
        fence.release()     // the keep-awake navigation first
        web.stopLoading()
        channel.close()
        web.configuration.userContentController.removeAllScriptMessageHandlers()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        fence.onTerminate = nil
    }
}
