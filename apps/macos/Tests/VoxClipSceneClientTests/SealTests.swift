import Foundation
import Testing
import Synchronization
@testable import VoxClipSceneClient

/// A listener on 127.0.0.1 for the hostile pages. It logs every connection the moment it is accepted, then the first
/// line, each on its own thread: a silent preconnect must neither hide nor block later hits (review-scene-breakout.md).
final class Canary: Sendable {
    let tcpPort: UInt16, udpPort: UInt16
    private let tcp: Int32, udp: Int32
    private let log = Mutex<[String]>([])
    var hits: [String] { log.withLock { $0 } }
    /// Host names that arrived as CONNECT lines (the canary used as a proxy).
    var connected: [String] {
        hits.compactMap { h -> String? in
            guard let r = h.range(of: "CONNECT ") else { return nil }
            return String(h[r.upperBound...].prefix { $0 != ":" && $0 != " " })
        }
    }

    init(address: String = "127.0.0.1") {
        func bind(_ type: Int32) -> (Int32, UInt16) {
            let fd = socket(AF_INET, type, 0)
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = 0; a.sin_addr.s_addr = inet_addr(address)
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            return (fd, UInt16(bigEndian: a.sin_port))
        }
        (tcp, tcpPort) = bind(SOCK_STREAM); listen(tcp, 64)
        (udp, udpPort) = bind(SOCK_DGRAM)
        let t = tcp, u = udp
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(t, nil, nil); if c < 0 { return }
                log.withLock { $0.append("tcp connect") }
                Thread.detachNewThread { [self] in
                    var buf = [UInt8](repeating: 0, count: 2048)
                    let n = read(c, &buf, buf.count)
                    if n > 0 { let line = String(decoding: buf[0..<n], as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? "?"; log.withLock { $0.append("tcp " + line) } }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nok"
                    _ = resp.withCString { write(c, $0, strlen($0)) }
                    close(c)
                }
            }
        }
        Thread.detachNewThread { [self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            while true { let n = recv(u, &buf, buf.count, 0); if n < 0 { return }; log.withLock { $0.append("udp \(n) bytes") } }
        }
    }
    deinit { close(tcp); close(udp) }
}

@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct SealTests {
    /// Runs the hostile page and returns what it drew ("name" -> "result"), plus the canary's hits.
    func attack(phase: String, helper: URL, disable: [String] = [], outside: String = "/nonexistent.png", canary: Canary) async throws -> ([String: String], [String]) {
        let data = Fixture.json(["tcp": Int(canary.tcpPort), "udp": Int(canary.udpPort), "phase": phase, "outside": outside])
        var args: [String] = []
        if !disable.isEmpty { args = ["--test-disable", disable.joined(separator: ",")] }
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("seal"), width: 1080, height: 1920, frameCount: 1, sceneJSON: data,
                                                      layers: [.front]), helper: helper, limits: .standard, check: true, extraArguments: args)
        let probe = try SceneChecker.parse(try await s.probe(view: 0, frame: 0))
        try await Task.sleep(for: .milliseconds(1500))   // late packets
        await s.close()
        var r: [String: String] = [:]
        for t in probe.dom["texts"] as? [[String: Any]] ?? [] {
            let line = t["text"] as? String ?? ""
            if let eq = line.firstIndex(of: "=") { r[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
        }
        return (r, canary.hits)
    }

    static let network = ["fetch", "fetch no-cors", "xhr", "img", "svg image", "css background", "css import", "font", "script", "stylesheet",
                          "prefetch", "preconnect", "websocket", "eventsource", "beacon", "iframe http", "video", "dynamic import", "worker",
                          "webrtc stun", "webrtc iframe"]

    /// Every lock on, in the sandbox: nothing reaches the canary, no file outside the scene, no devices, no way to the app.
    @Test func hostilePageGetsNowhere() async throws {
        let canary = Canary()
        let outsideDir = Scratch(); outsideDir.write("secret.png", "PNG")
        let (r, hits) = try await attack(phase: "write", helper: Fixture.helper, outside: outsideDir.url.appendingPathComponent("secret.png").path, canary: canary)
        print("hostile page results: " + r.keys.sorted().map { "\($0)=\(r[$0]!)" }.joined(separator: "; "))
        #expect(r.count > 50, "the page reported \(r.count) results")
        #expect(hits.isEmpty, "canary hits: \(hits)")
        // An <iframe> fires load even when CSP blocks its navigation (it shows an empty document); the canary is the proof.
        for k in Self.network where k != "iframe http" {
            #expect(r[k].map { !$0.hasPrefix("GOT") && $0 != "LOADED" && $0 != "OPEN" && $0 != "queued" } == true, "\(k)=\(r[k] ?? "missing")")
        }
        #expect(r["fetch own asset"]?.hasPrefix("GOT ASSET") == true, "control: \(r["fetch own asset"] ?? "missing")")
        for k in ["fetch file etc hosts", "xhr file etc hosts", "fetch scene.json", "fetch ../secret.txt", "fetch %2e%2e/secret.txt",
                  "fetch ..%2fsecret.txt", "fetch other host", "fetch /etc/hosts"] {
            #expect(r[k].map { !$0.hasPrefix("GOT") } == true, "\(k)=\(r[k] ?? "missing")")
        }
        #expect(r["img file outside"] != "LOADED")
        for k in ["mediaDevices", "geolocation api", "clipboard api", "speechSynthesis", "RTCPeerConnection"] { #expect(r[k] == "absent", "\(k)=\(r[k] ?? "missing")") }
        #expect(r["message handlers"] == "none")
        #expect(r["window.open"] == "null")
        #expect(r["notification"] == "no Notification")
        #expect(r["fullscreen"]?.hasPrefix("FULLSCREEN") == false)
        #expect(r["audio zero gain"] == "state suspended")
        for k in ["custom scheme", "mailto", "top navigation", "form post"] { #expect(r[k] == "still here", "\(k)=\(r[k] ?? "missing")") }
    }

    /// Opens a page, reads what it drew ("name=result" lines), waits for late packets.
    func drawn(_ page: String, _ data: [String: Any], args: [String] = [], wait: Double = 1.5) async throws -> [String: String] {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page(page), width: 1080, height: 1920, frameCount: 2, sceneJSON: Fixture.json(data),
                                                      layers: [.front]), helper: Fixture.helper, limits: .standard, check: false, extraArguments: args)
        let probe = try SceneChecker.parse(try await s.probe(view: 0, frame: 0))
        try await Task.sleep(for: .seconds(wait))
        await s.close()
        var r: [String: String] = [:]
        for t in probe.dom["texts"] as? [[String: Any]] ?? [] {
            let line = t["text"] as? String ?? ""
            if let eq = line.firstIndex(of: "=") { r[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
        }
        return r
    }

    /// The dead proxy is what holds a clicked link: WebKit connects for it before the navigation is refused, after CSP
    /// and the rules have had their say. With the proxy pointed at a listener (test builds only), every way out tries
    /// its own name under .invalid; what arrives would have left the Mac without the proxy. With every lock on, only
    /// clicked links get that far (in this window and with target=_blank). Without the proxy, nothing arrives here
    /// (the names go to DNS instead).
    @Test func aClickedLinkStopsAtTheDeadProxy() async throws {
        let proxy = Canary()
        _ = try await drawn("seal", ["named": true], args: ["--test-proxy", "\(proxy.tcpPort)"], wait: 2)
        let names = Set(proxy.connected)
        print("named attempts that reached the proxy, every lock on: \(names.sorted()) (all hits: \(proxy.hits))")
        #expect(names.contains("linkclick.invalid"), "the proxy did not see the clicked link: \(proxy.hits)")
        #expect(names.isSubset(of: ["linkclick.invalid", "linkblank.invalid"]), "more ways out than clicked links get past CSP and the rules: \(names.sorted())")
        let control = Canary()
        _ = try await drawn("seal", ["named": true], args: ["--test-proxy", "\(control.tcpPort)", "--test-disable", "deadProxy"], wait: 2)
        #expect(control.connected.isEmpty, "without the proxy lock nothing should reach this listener: \(control.hits)")
    }

    /// With every other lock off, the proxy alone still takes every named attempt: CSP and the rules are not what hold them.
    @Test func theProxyAloneTakesEveryName() async throws {
        let proxy = Canary()
        _ = try await drawn("seal", ["named": true], args: ["--test-proxy", "\(proxy.tcpPort)", "--test-disable", "csp,blockAllRules,removeWebRTC"], wait: 2.5)
        let names = Set(proxy.connected)
        print("named attempts that reached the proxy with only the proxy on: \(names.sorted())")
        #expect(names.count >= 5, "\(proxy.hits)")
    }

    /// The page is never driven as if the person had clicked: no user activation in ready, init, seek or later
    /// (round 1 ran ready, init and seek through callAsyncJavaScript, which made it true/true). Only asked, never used.
    @Test func thePageNeverCountsAsClicked() async throws {
        let r = try await drawn("gesture", [:], wait: 0)
        print("gesture page: " + r.keys.sorted().map { "\($0)=\(r[$0]!)" }.joined(separator: "; "))
        for tag in ["load", "ready", "init", "later", "seek"] {
            #expect(r[tag + " activation"] == "false/false", "\(tag): \(r[tag + " activation"] ?? "missing")")
        }
        // The keep-awake navigation never commits: the page has loaded and stays, and never hears it is leaving.
        #expect(r["loaded"] == "yes" && r["fonts"] == "yes" && r["readyState"] == "complete" && r["leaving"] == "0", "\(r)")
    }

    /// The held path is the host's alone: the page can neither fetch it nor navigate to it.
    @Test func thePageCannotUseTheHeldPath() async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("link"), width: 1080, height: 1080, frameCount: 1,
            sceneJSON: Fixture.json(["h": "", "wait": 1500, "js": "fetch('/.voxclip-hold').then(()=>window.__a='fetched',()=>window.__a='refused');setTimeout(()=>{location.href='/.voxclip-hold'},300)"]),
            layers: [.front]), helper: Fixture.helper, limits: .standard, check: false, extraArguments: [])
        let p = try SceneChecker.parse(try await s.probe(view: 0, frame: 0))
        await s.close()
        let said = (p.dom["texts"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
        #expect(said.contains("A=refused"), "\(said)")
        #expect(p.denied.contains { $0.contains(".voxclip-hold") }, "\(p.denied)")
        #expect(p.refused.contains { $0.contains(".voxclip-hold") }, "\(p.refused)")
    }

    /// The lead's second hostile page (frames made in every way, document.open, 15 link types, 9 preloads, XSLT, ...):
    /// with every lock on, nothing but a bare connection reaches the listener. That one is a clicked link to this Mac:
    /// macOS skips proxies for 127.0.0.1, and the connection carries no request. With CSP, rules, WebRTC removal and
    /// the proxy off, requests arrive.
    @Test func theSecondHostilePageGetsNowhere() async throws {
        func requests(_ hits: [String]) -> [String] { hits.filter { $0 != "tcp connect" } }
        let c = Canary()
        let r = try await drawn("seal2", ["tcp": Int(c.tcpPort), "udp": Int(c.udpPort)], wait: 1.2)
        #expect(r.count > 20, "the page reported \(r.count) results")
        print("seal2, every lock on: \(c.hits.count) bare connections to 127.0.0.1, requests \(requests(c.hits))")
        #expect(requests(c.hits).isEmpty, "\(c.hits)")
        // A page that replaces its own document while init runs is stopped with a clear error; nothing gets out meanwhile.
        let d = Canary()
        do { _ = try await drawn("seal2", ["docopen": Int(d.tcpPort), "udp2": Int(d.udpPort)], wait: 1.2) }
        catch { #expect("\(error)".contains("replaced its own document"), "\(error)") }
        try await Task.sleep(for: .seconds(1.5))
        #expect(requests(d.hits).isEmpty, "after document.open: \(d.hits)")
        let open = Canary()
        _ = try await drawn("seal2", ["tcp": Int(open.tcpPort), "udp": Int(open.udpPort)], args: ["--test-disable", "csp,blockAllRules,removeWebRTC,deadProxy"], wait: 1.2)
        print("seal2 without the locks: \(Set(open.hits).count) distinct hits")
        #expect(!requests(open.hits).isEmpty)
    }

    /// Nothing written by one session is there for the next one, and nothing lands on disk.
    @Test func storageDoesNotLast() async throws {
        let home = NSHomeDirectory()
        // The plain helper carries the shipped bundle id (its Info.plist); the sandboxed copy is signed with the tests' id.
        let ids = ["com.voxconvo.voxclip.scene", Fixture.testIdentifier]
        let places = (["Library/WebKit/voxclip-scene", "Library/Caches/voxclip-scene", "Library/HTTPStorages/voxclip-scene",
                       "Library/HTTPStorages/voxclip-scene.binarycookies", "Library/Cookies/voxclip-scene.binarycookies",
                       "Library/Preferences/voxclip-scene.plist"]
                      + ids.flatMap { ["Library/WebKit/\($0)", "Library/Caches/\($0)", "Library/HTTPStorages/\($0)",
                                       "Library/Saved Application State/\($0).savedState", "Library/Preferences/\($0).plist"] }).map { home + "/" + $0 }
        let before = places.filter { FileManager.default.fileExists(atPath: $0) }
        for helper in [Fixture.helper, Fixture.plainHelper] {
            let canary = Canary()
            let (w, _) = try await attack(phase: "write", helper: helper, canary: canary)
            #expect(w["write localStorage"] == "written" && w["write indexedDB"] == "written", "\(w)")
            let (r, _) = try await attack(phase: "read", helper: helper, canary: canary)
            for k in ["read localStorage", "read sessionStorage", "read cookie", "read indexedDB", "read cacheAPI"] {
                #expect(r[k].map { $0 == "empty" || $0.hasPrefix("blocked") || $0 == "no caches API" } == true, "\(k)=\(r[k] ?? "missing")")
            }
        }
        let after = places.filter { FileManager.default.fileExists(atPath: $0) }
        #expect(after == before, "new WebKit data on disk: \(Set(after).subtracting(before))")
    }

    /// The locks are what stops the page: with CSP, the rule list and the WebRTC removal switched off (test builds only),
    /// the same page reaches the canary. Outside the sandbox, and inside it: the sandbox (with network.client, which
    /// WebKit needs) is not a network wall.
    @Test(arguments: [false, true]) func withoutTheLocksTheCanaryIsReached(sandboxed: Bool) async throws {
        let canary = Canary()
        let (r, hits) = try await attack(phase: "write", helper: sandboxed ? Fixture.sandboxedHelper : Fixture.plainHelper,
                                         disable: ["csp", "blockAllRules", "removeWebRTC"], canary: canary)
        print("locks off, sandboxed=\(sandboxed): \(hits.count) canary hits: \(Set(hits).sorted().prefix(30))")
        print("  webrtc stun=\(r["webrtc stun"] ?? "?"), websocket=\(r["websocket"] ?? "?"), fetch=\(r["fetch"] ?? "?")")
        #expect(hits.contains { $0.hasPrefix("tcp GET /fetch") })
        #expect(hits.contains { $0.hasPrefix("udp") }, "WebRTC STUN reached the canary")
    }

    /// WebKit does not start in an App Sandbox without network.client: why the entitlement is there.
    @Test func webKitNeedsNetworkClient() async throws {
        let dst = Fixture.buildFolder.appendingPathComponent("scene-test-nonet/voxclip-scene")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [Fixture.signTool.path, Fixture.plainHelper.path, dst.path, Fixture.testIdentifier, "-",
                       URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("sandbox-no-network.entitlements").path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        await #expect(throws: SceneError.pageCrashed) {
            _ = try await SceneSession.open(SceneSpec(folder: Fixture.page("patches"), width: 1080, height: 1920, frameCount: 1, layers: [.front]), helper: dst)
        }
    }

    /// What the sandbox does stop: the helper itself can't open the user's files, while the same build unsandboxed can.
    @Test func sandboxShutsTheHelperOutOfUserFiles() throws {
        let s = Scratch(); s.write("private.txt", "secret")
        let desk = s.url.appendingPathComponent("private.txt").path
        func run(_ helper: URL, _ args: [String]) throws -> String {
            let p = Process(); p.executableURL = helper; p.arguments = args
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A file in the user's home, outside any container (the scratch folder is under the user's temporary folder,
        // which the sandbox maps to its own; use the home folder's Desktop-independent Library/Caches instead).
        let home = NSHomeDirectory() + "/Library/Caches/vxs-test-\(UUID().uuidString).txt"
        try Data("secret".utf8).write(to: URL(fileURLWithPath: home))
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(try run(Fixture.plainHelper, ["--test-read", home]) == "test-read ok")
        #expect(try run(Fixture.sandboxedHelper, ["--test-read", home]).hasPrefix("test-read denied"))
        #expect(try run(Fixture.plainHelper, ["--test-read", desk]) == "test-read ok")
        let canary = Canary()
        print("sandboxed helper connecting to 127.0.0.1: \(try run(Fixture.sandboxedHelper, ["--test-connect", "\(canary.tcpPort)"]))")
    }
}
