import Foundation
import Darwin
import Synchronization

/// One helper program, started by this client with `posix_spawn` and ended only by the process number that call
/// returned. The process is reaped only after its reply pipe has closed and only by `readLoop`, under the same lock that
/// guards `kill`, so a signal can never reach a reused process number.
package final class HelperProcess: Sendable {
    package let pid: pid_t
    /// The request descriptor, owned here: every write and the close happen under this lock, and it is nil once closed,
    /// so a write can never reach a descriptor number the app has since reused for another file.
    private let writer: Mutex<Int32?>
    /// Writes run here, in order, off the caller's executor; a full pipe never blocks a caller.
    private let io = DispatchQueue(label: "voxclip.scene.requests", qos: .userInitiated)
    private let replyFD: Int32
    private let errFD: Int32
    private enum Life { case running, exiting, exited(Int32) }
    private let life = Mutex<Life>(.running)
    private let errTail = Mutex<[UInt8]>([])
    private let broken = Mutex<(@Sendable () -> Void)?>(nil)
    package let started = ProcStats.now()

    /// Starts the helper. `frames` and `assets` become its descriptors 5 and 6; nothing else of ours is inherited.
    /// Every descriptor this makes is closed again on every failure path.
    package static func spawn(executable: URL, arguments: [String], frames: SharedRegion, assets: SharedRegion) throws -> HelperProcess {
        var mine: [Int32] = []
        var keep: Set<Int32> = []
        defer { for fd in mine where !keep.contains(fd) { close(fd) } }
        func fail(_ what: String, _ e: Int32 = errno) -> SceneError { .helperUnavailable("\(what): \(String(cString: strerror(e)))") }
        // Above 10 and close-on-exec, so no dup2 has the same source and target and no other spawn inherits them.
        // (macOS has no pipe2: between pipe() and the move, another posix_spawn without CLOEXEC_DEFAULT could inherit.)
        func high(_ fd: Int32) throws -> Int32 {
            let h = fcntl(fd, F_DUPFD_CLOEXEC, 10), e = errno
            close(fd)
            guard h >= 0 else { throw fail("descriptor", e) }
            mine.append(h); return h
        }
        func makePipe() throws -> (read: Int32, write: Int32) {
            var p: [Int32] = [0, 0]
            guard pipe(&p) == 0 else { throw fail("pipe") }
            let r: Int32
            do { r = try high(p[0]) } catch { close(p[1]); throw error }
            return (r, try high(p[1]))
        }
        let req = try makePipe(), rep = try makePipe(), err = try makePipe()
        // Our end of the request pipe: a write after the helper is gone returns EPIPE instead of raising SIGPIPE in VoxClip.
        guard fcntl(req.write, F_SETNOSIGPIPE, 1) == 0 else { throw fail("no-SIGPIPE") }
        let framesFD = try high(dup(frames.fd)), assetsFD = try high(dup(assets.fd))

        var fa: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fa) == 0 else { throw fail("spawn setup") }
        defer { posix_spawn_file_actions_destroy(&fa) }
        let actions: [Int32] = [
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0),
            posix_spawn_file_actions_adddup2(&fa, err.write, 2),
            posix_spawn_file_actions_adddup2(&fa, req.read, HelperFD.requests),
            posix_spawn_file_actions_adddup2(&fa, rep.write, HelperFD.replies),
            posix_spawn_file_actions_adddup2(&fa, framesFD, HelperFD.frames),
            posix_spawn_file_actions_adddup2(&fa, assetsFD, HelperFD.assets),
            posix_spawn_file_actions_addchdir(&fa, "/"),
        ]
        if let bad = actions.first(where: { $0 != 0 }) { throw fail("spawn setup", bad) }

        var attr: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attr) == 0 else { throw fail("spawn setup") }
        defer { posix_spawnattr_destroy(&attr) }
        // Close everything not named above, reset every signal to its default and unblock them all.
        var all = sigset_t(UInt32.max), none = sigset_t(0)
        let attrs: [Int32] = [
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)),
            posix_spawnattr_setsigdefault(&attr, &all),
            posix_spawnattr_setsigmask(&attr, &none),
        ]
        if let bad = attrs.first(where: { $0 != 0 }) { throw fail("spawn setup", bad) }

        // A fixed, small environment: the page must not see ours, and its output must not depend on the user's locale or zone.
        let env = ["HOME=\(NSHomeDirectory())", "TMPDIR=\(NSTemporaryDirectory())", "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
                   "LANG=en_US.UTF-8", "TZ=UTC"]
        let argv = [executable.path, "-AppleLanguages", "(en-US)", "-AppleLocale", "en_US"] + arguments
        var cArgs = argv.map { strdup($0) } + [nil]
        var cEnv = env.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable.path, &fa, &attr, &cArgs, &cEnv)
        guard rc == 0 else { throw SceneError.helperUnavailable("\(executable.path): \(String(cString: strerror(rc)))") }
        keep = [req.write, rep.read, err.read]
        return HelperProcess(pid: pid, requestFD: req.write, replyFD: rep.read, errFD: err.read)
    }

    private init(pid: pid_t, requestFD: Int32, replyFD: Int32, errFD: Int32) {
        self.pid = pid; writer = Mutex(requestFD); self.replyFD = replyFD; self.errFD = errFD
        let errFD = errFD
        Thread.detachNewThread { [self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(errFD, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                errTail.withLock { t in t.append(contentsOf: buf[0..<n]); if t.count > 8192 { t.removeFirst(t.count - 8192) } }
            }
            close(errFD)
        }
    }

    /// Called once when a write fails (the helper is gone or its pipe broke).
    package func onBroken(_ f: @escaping @Sendable () -> Void) { broken.withLock { $0 = f } }

    /// Queues one message; it is written in order on the I/O queue. Never blocks the caller. A failed write calls
    /// `onBroken`; nothing is written once the descriptor is closed.
    package func send(_ message: ClientMessage) {
        guard let bytes = try? WireIO.encode(message) else { return }
        io.async { [self] in
            let ok = writer.withLock { fd -> Bool in
                guard let fd else { return true }   // already closed: the session is over, nothing to report
                return WireIO.writeAll(fd, bytes)
            }
            if !ok { broken.withLock { b in let f = b; b = nil; return f }?() }
        }
    }

    /// The request descriptor while it is open (tests).
    package var requestDescriptor: Int32? { writer.withLock { $0 } }

    /// Closes the request descriptor (end of file for the helper). Idempotent; waits for a write in progress.
    package func closeRequests() {
        writer.withLock { fd in if let f = fd { close(f); fd = nil } }
    }

    /// Reads replies until the helper's reply pipe closes, then makes sure the helper has ended and reaps it.
    /// Runs on its own thread; `onMessage` gets every reply, `onExit` the wait status once.
    package func readLoop(onMessage: @escaping @Sendable (HelperMessage) -> Void, onExit: @escaping @Sendable (Int32) -> Void) {
        let fd = replyFD
        Thread.detachNewThread { [self] in
            while let body = WireIO.readMessage(fd) {
                if let msg = try? WireIO.decode(HelperMessage.self, body) { onMessage(msg) }
            }
            close(fd)
            // The pipe closed: the helper is ending or gone. Make sure, then reap. Nobody can signal after this point.
            life.withLock { l in
                if case .running = l { Darwin.kill(pid, SIGKILL) }
                l = .exiting
            }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            life.withLock { $0 = .exited(status) }
            closeRequests()
            onExit(status)
        }
    }

    /// Ends the helper at once with SIGKILL, by the process number we started. Does nothing once it is being reaped.
    package func kill() {
        life.withLock { l in if case .running = l { Darwin.kill(pid, SIGKILL) } }
    }

    package var hasExited: Bool { life.withLock { if case .exited = $0 { return true }; return false } }

    package var stderrTail: String { String(decoding: errTail.withLock { $0 }, as: UTF8.self) }

    package static func describe(status: Int32) -> String {
        let sig = status & 0x7f
        if sig == 0 { return "exit code \((status >> 8) & 0xff)" }
        return "signal \(sig)\(sig == SIGKILL ? " (SIGKILL)" : sig == SIGABRT ? " (SIGABRT)" : sig == SIGSEGV ? " (SIGSEGV)" : "")"
    }
}
