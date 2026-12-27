import Foundation
import Synchronization
import Testing
@testable import VoxClipCore

@Suite("CLI native process lifecycle", .serialized, .timeLimit(.minutes(1)), .offlineFixtures)
struct CLIProcessRunnerTests {
    /// r25 E3 (CHARGES2, II5, JJ5): a process that never starts sent nothing. A priced request's claim is given back: it
    /// isn't sent, so nothing is charged, and its owner can still withdraw it.
    @Test func aProcessThatNeverStartsLeavesItsRequestNotSent() async throws {
        let directory = try CLITestDirectory()
        var request = ProcessRequest(executable: directory.url.appendingPathComponent("missing-cli"), arguments: [],
                                     workingDirectory: directory.url, environment: [:], timeout: .seconds(5))
        let dispatch = AgentSkillDraft.Dispatch()
        request.skillDraftDispatch = dispatch
        await #expect(throws: LLMError.cliMissing) { try await FoundationProcessRunner().run(request) }
        #expect(!dispatch.wasSent)
        #expect(dispatch.withdraw())
    }

    /// The escaped holder outlives any runner delay, so finding it alive with the pipe still open
    /// when the run ends proves the runner did not wait for it; no wall-clock bound is involved.
    @Test(arguments: [false, true])
    func escapedPipeHolderCannotBlockTimeoutOrCancel(_ cancel: Bool) async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("""
        /usr/bin/perl -e 'use POSIX qw(setsid); setsid(); open(my $pid, ">escaped.pid"); print $pid "$$"; close($pid); sleep 300' &
        trap '' TERM
        wait
        """, in: directory.url)
        let escapedFile = directory.url.appendingPathComponent("escaped.pid")
        let runner = cancel ? FoundationProcessRunner() : cliRunner(pastDeadlineOnceWritten: escapedFile)
        let task = Task {
            try await runner.run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(60)))
        }
        defer {
            task.cancel()
            if let escaped = try? cliReadPID(directory.url.appendingPathComponent("escaped.pid")) { _ = kill(escaped, SIGKILL) }
        }
        try await cliWaitForFile(directory.url.appendingPathComponent("escaped.pid"))
        if cancel { task.cancel() }
        await #expect(throws: cancel ? LLMError.cancelled : LLMError.timeout) { try await task.value }
        #expect(kill(try cliReadPID(directory.url.appendingPathComponent("escaped.pid")), 0) == 0)
    }

    /// The grandchild holds the pipe far past the suite's time limit and, once the leader is reaped,
    /// no deadline applies, so the run returning at all proves the runner did not wait for it; no
    /// wall-clock bound is involved. A runner that waited is cancelled by the time limit instead.
    @Test func completedLeaderDoesNotWaitForPipeHoldingGrandchild() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("""
        /bin/sleep 300 &
        echo $! > child.pid
        while [ ! -f release ]; do /bin/sleep 0.05; done
        printf done
        exit 0
        """, in: directory.url)
        defer {
            if let child = try? cliReadPID(directory.url.appendingPathComponent("child.pid")) { _ = kill(child, SIGKILL) }
        }
        let task = Task {
            try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(10)))
        }
        try await cliWaitForFile(directory.url.appendingPathComponent("child.pid"))
        FileManager.default.createFile(atPath: directory.url.appendingPathComponent("release").path, contents: nil)
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("done".utf8))
    }

    @Test func leaderExitObservedAfterItsDeadlineIsNotATimeout() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("/bin/sleep 30 &\necho $! > child.pid\necho $$ > leader.pid\nprintf done\nexit 0", in: directory.url)
        defer {
            if let child = try? cliReadPID(directory.url.appendingPathComponent("child.pid")) { _ = kill(child, SIGKILL) }
        }
        let leader = directory.url.appendingPathComponent("leader.pid")
        let reads = Mutex(0)
        // The second clock read is the first deadline check. It stands in for a runner thread that
        // is descheduled until the leader has exited: it waits for the exit without reaping it,
        // then reports a time far past the deadline.
        let runner = FoundationProcessRunner(now: {
            let read = reads.withLock { $0 += 1; return $0 }
            guard read > 1 else { return .now }
            if read == 2 { cliWaitForExitWithoutReaping(pidFile: leader) }
            return .now + .seconds(3600)
        })
        let result = try await runner.run(ProcessRequest(executable: script, arguments: [],
            workingDirectory: directory.url, environment: [:], timeout: .seconds(10)))
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("done".utf8))
    }

    /// The lead's step 4: a run that writes graphics gets 45 minutes plus the time the app spends checking, so the CLI's
    /// deadline moves with the run's clock. The clock reads a minute past a ten-second deadline after the start; without the
    /// run's extra time that is a time-out, with it the CLI finishes.
    @Test(arguments: [false, true])
    func theRunClockMovesTheDeadline(extended: Bool) async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("/bin/sleep 1\nprintf done", in: directory.url)
        let reads = Mutex(0)
        let runner = FoundationProcessRunner(now: {
            reads.withLock { $0 += 1; return $0 } > 1 ? .now + .seconds(60) : .now
        })
        var request = ProcessRequest(executable: script, arguments: [], workingDirectory: directory.url, environment: [:],
                                     timeout: .seconds(10))
        if extended { request.runClock = LLMRunClock { .seconds(3600) } }
        if extended {
            let result = try await runner.run(request)
            #expect(result.stdout == Data("done".utf8))
        } else {
            await #expect(throws: LLMError.timeout) { try await runner.run(request) }
        }
    }

    @Test func termRespectingChildStopsPromptly() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("echo ready > ready\nexec /bin/sleep 30", in: directory.url)
        let runner = cliRunner(pastDeadlineOnceWritten: directory.url.appendingPathComponent("ready"))
        let task = Task {
            try await runner.run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(60)))
        }
        try await cliWaitForFile(directory.url.appendingPathComponent("ready"))
        let ready = ContinuousClock.now
        await #expect(throws: LLMError.timeout) { try await task.value }
        #expect(ContinuousClock.now - ready < .seconds(2))
    }

    /// The timeout only ends a hung interpreter. /usr/bin/python3 is an xcrun shim that takes
    /// seconds to start on hosted runners, and its start-up time is not what this test checks.
    @Test func spawnedChildHasEmptyBlockedSignalMask() async throws {
        let directory = try CLITestDirectory()
        let result = try await FoundationProcessRunner().run(ProcessRequest(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", "import signal; print(list(signal.pthread_sigmask(signal.SIG_BLOCK, [])))"],
            workingDirectory: directory.url, environment: [:], timeout: .seconds(50)))
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "[]\n")
    }

    @Test func argumentArrayPreservesShellMetacharacters() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("printf '%s\\n' \"$@\"", in: directory.url)
        let arguments = ["space here", "\"double\" 'single' \\", "$(touch must-not-exist)", "line\none", "世界"]
        let result = try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: arguments,
            workingDirectory: directory.url, environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(5)))
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data((arguments.joined(separator: "\n") + "\n").utf8))
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("must-not-exist").path))
    }

    @Test func drainsBothPipesWhileWritingLargeStdin() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("""
        /bin/dd if=/dev/zero bs=65536 count=4 2>/dev/null &
        ( /bin/dd if=/dev/zero bs=65536 count=4 2>/dev/null ) 1>&2 &
        /bin/cat >/dev/null
        wait
        printf finished
        """, in: directory.url)
        let result = try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
            workingDirectory: directory.url, environment: [:], stdin: Data(repeating: 65, count: 400_000),
            timeout: .seconds(5), maxOutputBytes: 300_000))
        #expect(result.exitCode == 0)
        let pipeBytes: Int = 4 * 65_536
        let stdoutBytes: Int = pipeBytes + 8
        #expect(result.stdout.count == stdoutBytes)
        #expect(result.stderr.count == pipeBytes)
        #expect(result.stdout.suffix(8) == Data("finished".utf8))
    }

    @Test(arguments: [false, true])
    func enforcesIndependentOutputCaps(_ standardError: Bool) async throws {
        let directory = try CLITestDirectory()
        let redirect = standardError ? "1>&2" : ""
        let script = try cliNativeScript("( /bin/dd if=/dev/zero bs=65536 count=4 2>/dev/null ) \(redirect)", in: directory.url)
        await #expect(throws: LLMError.cliFailed("CLI output exceeded its byte limit.")) {
            try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(5), maxOutputBytes: 1024))
        }
    }

    @Test func earlyExitDoesNotSignalParentWithSIGPIPE() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("exit 0", in: directory.url)
        let result = try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
            workingDirectory: directory.url, environment: [:], stdin: Data(repeating: 65, count: 1_000_000), timeout: .seconds(5)))
        #expect(result.exitCode == 0)
    }

    @Test func timeoutEscalatesAndKillsEntireProcessGroup() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeTree(in: directory.url)
        let runner = cliRunner(pastDeadlineOnceWritten: directory.url.appendingPathComponent("child.pid"))
        let start = ContinuousClock.now
        await #expect(throws: LLMError.timeout) {
            try await runner.run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(60)))
        }
        #expect(ContinuousClock.now - start >= .seconds(3))
        try await cliAssertTreeTerminated(in: directory.url)
    }

    @Test func cancellationKillsProcessGroupAndReapsParent() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeTree(in: directory.url)
        let task = Task {
            try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(60)))
        }
        defer { task.cancel() }
        try await cliWaitForFile(directory.url.appendingPathComponent("child.pid"))
        let parent = try cliReadPID(directory.url.appendingPathComponent("parent.pid"))
        #expect(getpgid(parent) == parent)
        task.cancel()
        await #expect(throws: LLMError.cancelled) { try await task.value }
        try await cliAssertTreeTerminated(in: directory.url)
    }

    @Test func cancellationBeforeSpawnDoesNotExecute() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("touch launched", in: directory.url)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FoundationProcessRunner().run(ProcessRequest(executable: script, arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(5)))
        }
        await #expect(throws: LLMError.cancelled) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("launched").path))
    }

    @Test func missingExecutableAndNULArgumentsAreSafeFailures() async throws {
        let directory = try CLITestDirectory()
        let runner = FoundationProcessRunner()
        await #expect(throws: LLMError.cliMissing) {
            try await runner.run(ProcessRequest(executable: directory.url.appendingPathComponent("absent"), arguments: [],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(5)))
        }
        await #expect(throws: LLMError.cliFailed("Invalid process arguments.")) {
            try await runner.run(ProcessRequest(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["bad\0argument"],
                workingDirectory: directory.url, environment: [:], timeout: .seconds(5)))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func appServerFirstResponseDecides(_ malformedFirst: Bool, _ floatingID: Bool) async throws {
        let directory = try CLITestDirectory()
        let initializationID = floatingID ? "1.0" : "1"
        let modelID = floatingID ? "2.0" : "2"
        let validResult = #"{"data":[]}"#
        let malformedResult = #""not an object""#
        let firstResult = malformedFirst ? malformedResult : validResult
        let secondResult = malformedFirst ? validResult : malformedResult
        let script = try cliNativeScript("""
        IFS= read -r initialize
        printf '%s\\n' '{"id":\(initializationID),"result":{}}'
        IFS= read -r initialized
        IFS= read -r models
        printf '%s\\n' '{"id":\(modelID),"result":\(firstResult)}' '{"id":2,"result":\(secondResult)}'
        /bin/sleep 60
        """, in: directory.url)
        var request = ProcessRequest(executable: script, arguments: [], workingDirectory: directory.url,
            environment: [:], stdin: Data("initialize\ninitialized\nmodel/list\n".utf8), timeout: .seconds(15))
        request.cliInitializationResponseID = 1
        request.cliCompletionResponseID = 2
        let started = ContinuousClock.now
        let result = try await FoundationProcessRunner().run(request)
        let responses = String(decoding: result.stdout, as: UTF8.self).components(separatedBy: "\n")
            .compactMap { (line: String) -> JSONValue? in CanonicalResponseParser.envelope(line) }
        let response = try #require(responses.first { (value: JSONValue) -> Bool in value[ai: "id"] == .number(2) })
        let expected: JSONValue = malformedFirst ? .string("not an object") : .object(["data": .array([])])
        #expect(response[ai: "result"] == expected)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func appServerIgnoresDuplicateInitializationResponse() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("""
        IFS= read -r initialize
        printf '%s\\n' '{"id":1,"result":{}}' '{"id":1.0,"error":{"message":"ignored duplicate"}}'
        IFS= read -r initialized
        IFS= read -r models
        printf '%s\\n' '{"id":2,"result":{"data":[]}}'
        /bin/sleep 60
        """, in: directory.url)
        var request = ProcessRequest(executable: script, arguments: [], workingDirectory: directory.url,
            environment: [:], stdin: Data("initialize\ninitialized\nmodel/list\n".utf8), timeout: .seconds(15))
        request.cliInitializationResponseID = 1
        request.cliCompletionResponseID = 2
        let result = try await FoundationProcessRunner().run(request)
        #expect(String(decoding: result.stdout, as: UTF8.self).contains(#""id":2"#))
    }

    @Test func appServerResponseEndsLongRunningProcess() async throws {
        let directory = try CLITestDirectory()
        let script = try cliNativeScript("""
        echo ready > ready
        IFS= read -r initialize
        printf '{"id":1,"result":{}}\\n'
        IFS= read -r initialized
        IFS= read -r models
        printf '{"id":2,"result":{"data":[]}}\\n'
        /bin/sleep 60
        """, in: directory.url)
        var request = ProcessRequest(executable: script, arguments: [], workingDirectory: directory.url,
            environment: [:], stdin: Data("initialize\ninitialized\nmodel/list\n".utf8), timeout: .seconds(15))
        request.cliCompletionResponseID = 2
        request.cliInitializationResponseID = 1
        let value = request
        let task = Task { try await FoundationProcessRunner().run(value) }
        try await cliWaitForFile(directory.url.appendingPathComponent("ready"))
        let ready = ContinuousClock.now
        let result = try await task.value
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("\"id\":2"))
        #expect(ContinuousClock.now - ready < .seconds(5))
    }
}

private func cliNativeScript(_ body: String, in directory: URL, name: String = "fake-cli") throws -> URL {
    let script = directory.appendingPathComponent(name)
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    return script
}

private func cliNativeTree(in directory: URL) throws -> URL {
    _ = try cliNativeScript("""
    trap '' TERM
    echo $$ > child.pid
    while :; do /bin/sleep 1; done
    """, in: directory, name: "child")
    return try cliNativeScript("""
    trap '' TERM
    echo $$ > parent.pid
    ./child &
    wait
    """, in: directory)
}

/// Waits for a child to write `url`; the suite time limit ends a test whose child never starts, so
/// a slow start on a loaded runner is not a failure.
private func cliWaitForFile(_ url: URL) async throws {
    await TestDeadline.until { !((try? Data(contentsOf: url))?.isEmpty ?? true) }
}

/// A runner whose clock passes the request's deadline as soon as a child has written `url`. A short real time-out ends a
/// script that a loaded runner has not started yet, so what the test looks at would never exist.
private func cliRunner(pastDeadlineOnceWritten url: URL) -> FoundationProcessRunner {
    FoundationProcessRunner(now: {
        ((try? Data(contentsOf: url))?.isEmpty ?? true) ? .now : .now + .seconds(3600)
    })
}

private func cliReadPID(_ url: URL) throws -> Int32 {
    try #require(Int32(String(decoding: Data(contentsOf: url), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
}

/// Blocks until the process named in `pidFile` has exited, leaving it for its parent to reap.
private func cliWaitForExitWithoutReaping(pidFile: URL) {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline {
        let text = (try? String(contentsOf: pidFile, encoding: .utf8)) ?? ""
        if let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid == pid { return }
        }
        usleep(5_000)
    }
}

private func cliAssertTreeTerminated(in directory: URL) async throws {
    let parent = try cliReadPID(directory.appendingPathComponent("parent.pid"))
    let child = try cliReadPID(directory.appendingPathComponent("child.pid"))
    for _ in 0..<200 {
        if kill(parent, 0) != 0 && kill(child, 0) != 0 { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(kill(parent, 0) != 0)
    #expect(kill(child, 0) != 0)
}
