import Foundation
import Testing
@testable import VoxClipSceneClient

/// The lead's check: does the dead proxy also catch addresses on the home network? Uses only this Mac's own address and
/// name, so nothing leaves it. `lan` listens on that address; `proxy` stands in for the dead proxy.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10))) struct LocalNetTests {
    static func own() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&list) == 0 else { return nil }; defer { freeifaddrs(list) }
        var p = list
        while let i = p { defer { p = i.pointee.ifa_next }
            guard let s = i.pointee.ifa_addr, s.pointee.sa_family == sa_family_t(AF_INET), String(cString: i.pointee.ifa_name) == "en0" else { continue }
            var h = [CChar](repeating: 0, count: 64); getnameinfo(s, socklen_t(s.pointee.sa_len), &h, 64, nil, 0, NI_NUMERICHOST)
            return String(decoding: h.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
    func click(_ js: String, lan: Canary, args: [String]) async throws {
        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("lan"), width: 1080, height: 1080, frameCount: 1,
                                                      sceneJSON: Fixture.json(["js": js]), layers: [.front]), helper: Fixture.helper,
                                            limits: .standard, check: false, extraArguments: args)
        try await Task.sleep(for: .milliseconds(1500)); await s.close()
    }
    @Test func homeNetwork() async throws {
        let ip = try #require(Self.own())
        let name = ProcessInfo.processInfo.hostName
        for (what, host) in [("own address", ip), ("own .local name", name.hasSuffix(".local") ? name : ""), ("localhost", "localhost")] where !host.isEmpty {
            for (way, js) in [("link", "const a=document.createElement('a');a.href='http://\(host):PORT/x';a.textContent='x';document.body.appendChild(a);a.click()"),
                              ("image", "new Image().src='http://\(host):PORT/i'")] {
                let lan = Canary(address: ip), proxy = Canary()
                try await click(js.replacingOccurrences(of: "PORT", with: "\(lan.tcpPort)"), lan: lan, args: ["--test-proxy", "\(proxy.tcpPort)"])
                print("LAN \(what), \(way): reached directly \(lan.hits.isEmpty ? "no" : "YES \(lan.hits.count)"), stopped at the proxy \(proxy.connected.isEmpty ? "nothing arrived" : "yes, \(proxy.connected.count)")")
            }
        }
        // Control: the same link without the proxy lock reaches the address, so "no" above means something.
        let lan = Canary(address: ip)
        try await click("const a=document.createElement('a');a.href='http://\(ip):\(lan.tcpPort)/x';a.textContent='x';document.body.appendChild(a);a.click()", lan: lan, args: ["--test-disable", "deadProxy"])
        print("LAN control without the proxy lock: reached \(lan.hits.isEmpty ? "no" : "yes")")
    }

    /// Addresses nobody has: 192.0.2.1 is reserved for documentation, 10.255.255.1 is a private address not in use here.
    /// A CONNECT at the listener means the proxy caught it; the listener answers, so nothing goes on from there.
    @Test func addressesNobodyHas() async throws {
        await withTaskGroup(of: String.self) { g in
            for host in ["192.0.2.1", "10.255.255.1", "[2001:db8::1]"] {
                g.addTask {
                    let proxy = Canary()
                    let js = "const a=document.createElement('a');a.href='https://\(host)/x';a.textContent='x';document.body.appendChild(a);a.click()"
                    try? await self.click(js, lan: proxy, args: ["--test-proxy", "\(proxy.tcpPort)"])
                    return "NOBODY \(host): \(proxy.hits.contains { $0.contains("CONNECT") } ? "caught by the proxy" : "NOT seen at the proxy \(proxy.hits)")"
                }
            }
            for await l in g { print(l) }
        }
    }
}
