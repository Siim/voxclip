// voxclip-scene: draws one scene page offscreen for VoxClip. Started by VoxClipSceneClient, never by a person.
// No window, no Dock icon, no focus, no sound. Ends when the client says quit, when its request pipe closes,
// or when its parent process ends.
import AppKit
import VoxClipSceneClient

signal(SIGPIPE, SIG_IGN)

let parent = getppid()
if parent == 1 { exit(0) }
let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
parentWatch.setEventHandler { _exit(0) }
parentWatch.resume()

var locks = Locks()
#if DEBUG || SCENE_EXPERIMENT
// Test builds only (and the speed experiment's own build, `-Xswiftc -DSCENE_EXPERIMENT`, never shipped): switch off
// named locks to prove the next wall holds on its own, or to time a part. Release builds have no such flag.
if let i = CommandLine.arguments.firstIndex(of: "--test-disable"), i + 1 < CommandLine.arguments.count {
    // This sentence is long enough to be kept as text in the binary, so the release gate (`strings`) can find it.
    // Switch names alone are too short: Swift stores them inside the code, where `strings` doesn't see them.
    FileHandle.standardError.write(Data("voxclip-scene: test switches are compiled into this build\n".utf8))
    locks.disabled = Set(CommandLine.arguments[i + 1].split(separator: ",").map(String.init))
}
#endif
#if DEBUG
// Test builds only: point the dead proxy at a test listener on 127.0.0.1, to see what would have left the Mac.
if let i = CommandLine.arguments.firstIndex(of: "--test-proxy"), i + 1 < CommandLine.arguments.count, let port = UInt16(CommandLine.arguments[i + 1]), port > 0 {
    locks.proxyPort = port
}
// Test builds only: what the helper process itself may touch (the sandbox's walls), then exit.
if let i = CommandLine.arguments.firstIndex(of: "--test-read"), i + 1 < CommandLine.arguments.count {
    let fd = open(CommandLine.arguments[i + 1], O_RDONLY)
    print(fd >= 0 ? "test-read ok" : "test-read denied \(errno)"); exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--test-connect"), i + 1 < CommandLine.arguments.count, let port = UInt16(CommandLine.arguments[i + 1]) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    print(r == 0 ? "test-connect ok" : "test-connect denied \(errno)"); exit(0)
}
#endif

let sharedFrames: SharedRegion
let packRegion: SharedRegion
let pack: AssetPackReader
do {
    sharedFrames = try SharedRegion(fd: HelperFD.frames, writable: true)
    packRegion = try SharedRegion(fd: HelperFD.assets, writable: false)
    pack = try AssetPackReader(base: UnsafeRawPointer(packRegion.base), size: packRegion.size)
} catch {
    FileHandle.standardError.write(Data("voxclip-scene: \(error)\n".utf8))
    exit(66)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let helper = Helper(locks: locks, frames: sharedFrames, pack: pack)

Thread.detachNewThread {
    while let body = WireIO.readMessage(HelperFD.requests) {
        guard let msg = try? WireIO.decode(ClientMessage.self, body) else {
            Reply.fatal(Failure(kind: .badRequest, message: "unreadable request")); continue
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { helper.handle(msg) } }
    }
    _exit(0)  // end of file: the client is gone
}
app.run()
