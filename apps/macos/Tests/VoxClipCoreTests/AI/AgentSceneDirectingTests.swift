import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5, step 4: a run that asked for the guide directs a clip. It gets 40 steps, 45 minutes without the
/// time the app spends checking pages, 16 384 output tokens a step and eight looks a clip; Stop works in every phase, and
/// the phase is published for the screens of package 7.
@Suite(.offlineFixtures) @MainActor struct AgentSceneDirectingTests {
    typealias Rows = AgentSceneRowsTests

    /// A clock the test moves: a model step and a page's check each take the time the test says.
    final class Time: Sendable {
        let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var now: Date { date.withLock { $0 } }
        func advance(minutes: Double) { date.withLock { $0 = $0.addingTimeInterval(minutes * 60) } }
    }

    static let guide = Rows.step("scene_guide", .object([:]))
    static let read = Rows.step("read_scene", .object(["clipId": .string("clip-two")]))
    static func look(_ seconds: Double = 2.5) -> JSONValue {
        Rows.step("read_frames", .object(["clipId": .string("clip-two"), "picture": .string("finished"), "times": .array([.number(seconds)])]))
    }

    /// The finished picture as a stand-in host draws it; `during` runs once, as the drawing starts.
    final class Frames: Sendable {
        let during = Mutex<(@Sendable () async throws -> Void)?>(nil)
        var draw: HarnessFinishedDraw {
            { [self] _, _, asked in
                let hook = during.withLock { value in
                    let hook = value
                    value = nil
                    return hook
                }
                try await hook?()
                return asked.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
            }
        }
    }

    /// A session on the scene fixture with the switch on; each reply's closure may move `time` or act on the session.
    static func session(_ steps: [(JSONValue, (@Sendable () async throws -> Void)?)], host: Rows.PageHost = .init(), frames: Frames = .init(),
                        time: Time = .init(), connector id: ConnectorID = .claudeCode, box: Rows.Box = .init()) throws -> (AgentChatSession, ScriptedConnector) {
        let connector = ScriptedConnector(id: id, script: steps.map { reply, before in
            { _, model in
                try await before?()
                return RawCompletion(object: reply, model: model, stop: .complete)
            }
        })
        let session = try AgentChatSession(project: SceneToolCallTests.project(), shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", finishedFrames: frames.draw, sceneHost: host.host, now: { time.now })
        session.context = .init(clipID: "clip-two")
        box.session = session
        return (session, connector)
    }

    @Test func aRunThatAskedForTheGuideGetsFortyStepsAndLargerReplies() async throws {
        try await AgentScenes.$override.withValue(true) {
            let (session, connector) = try Self.session([(Self.guide, nil)] + Array(repeating: (Self.read, nil), count: 45) + [(Rows.done, nil)])
            await Rows.send(session, "Direct this clip.")
            let requests = await connector.requests
            #expect(requests.count == AgentScenes.directingSteps)
            #expect(requests.first?.maxOutputTokens == 4096 && requests.dropFirst().allSatisfy { $0.maxOutputTokens == AgentScenes.directingOutputTokens })
            #expect(session.status == .budget(AgentScenes.directingSteps))
            // Without the guide a run keeps its eight steps and its replies their size.
            let (plain, plainConnector) = try Self.session(Array(repeating: (Self.read, nil), count: 12) + [(Rows.done, nil)])
            await Rows.send(plain, "Read the graphics.")
            let plainRequests = await plainConnector.requests
            #expect(plainRequests.count == 8 && plainRequests.allSatisfy { $0.maxOutputTokens == 4096 })
        }
    }

    /// The lead's rule for step 4: the 45 minutes don't count the time the app spends checking pages.
    @Test func theAppsChecksDontCountAgainstTheFortyFiveMinutes() async throws {
        try await AgentScenes.$override.withValue(true) {
            let time = Time(), host = Rows.PageHost()
            let minute: @Sendable () async throws -> Void = { time.advance(minutes: 1) }
            let (session, connector) = try Self.session([
                (Self.guide, minute), (Rows.step("write_scene", SceneToolCallTests.page), minute),
                (Rows.step("edit_scene", Rows.set("clip-two", "/beats/0/text", .string("TWO"))), minute),
                (Rows.step("edit_scene", Rows.set("clip-two", "/beats/0/text", .string("THREE"))), minute),
                (Self.read, { @Sendable in time.advance(minutes: 40) }), (Self.read, minute), (Rows.done, nil),
            ], host: host, time: time)
            // Every check takes twenty minutes on the test's clock: an hour in all, none of it counted.
            host.slow.withLock { $0 = { @Sendable in time.advance(minutes: 20) } }
            await Rows.send(session, "Direct this clip.")
            let requests = await connector.requests
            try #require(requests.count == 7)
            // Before the sixth request: 104 minutes on the clock, 44 of them the model's. Before the seventh: 45.
            #expect(!requests[5].instruction.contains(AgentScenes.outOfTime))
            #expect(requests[6].instruction.contains(AgentScenes.outOfTime))
            #expect(session.status == .finished, "the model answered in the step it had left")
        }
    }

    /// The lead's line: on a connector that bills by the token the tools stay unlisted until package 7 turns them on;
    /// behind that line the directing limits hold there too.
    @Test func behindTheTokenBilledLineTheLimitsHold() async throws {
        try await AgentScenes.$override.withValue(true) {
            try await AgentScenes.$tokenBilledOverride.withValue(true) {
                let (session, connector) = try Self.session([(Self.guide, nil), (Rows.done, nil)], connector: .anthropic)
                await Rows.send(session, "Direct this clip.")
                let requests = await connector.requests
                try #require(requests.count == 2)
                #expect(!requests[1].instruction.contains(AgentScenes.notListedRefusal))
                #expect(requests[1].maxOutputTokens == AgentScenes.directingOutputTokens)
            }
        }
    }

    /// Decision 5: while a run works on a scene it may look at a clip's finished picture eight times instead of twice.
    @Test func aDirectingRunLooksEightTimesAClip() async throws {
        try await AgentScenes.$override.withValue(true) {
            let (session, connector) = try Self.session([(Self.guide, nil)] + (0..<9).map { _ in (Self.look(), nil) } + [(Rows.done, nil)])
            await Rows.send(session, "Direct this clip.")
            let requests = await connector.requests
            try #require(requests.count == 11)
            #expect(!requests[9].instruction.contains(AgentScenes.outOfLooks))
            #expect(requests[10].instruction.contains(AgentScenes.outOfLooks))
        }
    }

    /// Decision 6: Stop works at once in every phase (writing, checking, looking, waiting for the model); what was
    /// proposed stays a proposal and a half-made page never reaches the project.
    @Test func stopWorksInEveryPhase() async throws {
        try await AgentScenes.$override.withValue(true) {
            let box = Rows.Box()
            let stop: @Sendable () async throws -> Void = {
                await MainActor.run { box.session?.stop() }
                try await Task.sleep(for: .seconds(600))
            }
            // Waiting for the model, before the first page.
            let (writing, _) = try Self.session([(Self.guide, nil), (Self.read, stop)], box: box)
            await Rows.send(writing, "Direct this clip.")
            #expect(writing.status == .stopped && !writing.project.scenes.contains { $0.clipId == "clip-two" })

            // During a check, after a page already passed: its row stays, the second page never arrives.
            let host = Rows.PageHost()
            let (checking, _) = try Self.session([(Self.guide, nil), (Rows.step("write_scene", SceneToolCallTests.page), nil),
                                                  (Rows.step("edit_scene", Rows.set("clip-two", "/beats/0/text", .string("NEVER"))), nil)],
                                                 host: host, box: box)
            host.slow.withLock { value in value = { host.slow.withLock { $0 = stop } } }
            await Rows.send(checking, "Direct this clip.")
            let turn = try Rows.turn(checking)
            #expect(checking.status == .stopped && turn.changes.count == 1 && turn.changes[0].state == .applied)
            #expect(checking.project.scenes.first { $0.clipId == "clip-two" }?.variants["9:16"]?[ai: "beats"].aiArray.first?[ai: "text"] == .string("HOURS"))
            #expect(host.folders.withLock { $0.count } == 1, "the stopped page was never stored")

            // During a look at the finished picture.
            let frames = Frames()
            frames.during.withLock { $0 = stop }
            let (looking, _) = try Self.session([(Self.guide, nil), (Self.look(), nil), (Rows.done, nil)], frames: frames, box: box)
            await Rows.send(looking, "Direct this clip.")
            #expect(looking.status == .stopped)
        }
    }

    /// Decision 6: the phase is published for the screens: writing, checking, looking (n of 8), correcting.
    @Test func thePhaseIsPublished() async throws {
        try await AgentScenes.$override.withValue(true) {
            let box = Rows.Box(), seen = Mutex<[AgentScenePhase?]>([])
            let phase: @Sendable () async throws -> Void = {
                let now = await MainActor.run { box.session?.activity.runningTurns.first?.scenePhase }
                seen.withLock { $0.append(now) }
            }
            let host = Rows.PageHost(), frames = Frames()
            host.during.withLock { $0 = { try? await phase() } }
            frames.during.withLock { $0 = phase }
            let (session, _) = try Self.session([(Self.guide, phase), (Rows.step("write_scene", SceneToolCallTests.page), phase),
                                                 (Self.look(), phase), (Rows.done, phase)], host: host, frames: frames, box: box)
            await Rows.send(session, "Direct this clip.")
            #expect(seen.withLock { $0 } == [nil, .writing, .checking, .correcting, .looking(number: 1, of: 8), .correcting])
        }
    }

    /// The lead's additions to the director's rules (step 4, and after step 6: a size to aim for, never say it twice),
    /// still one page.
    @Test func theGuideSaysWhereToLookAndWhatMoves() throws {
        let rules = try SceneGuide.text(shared: SharedResources.locate()).components(separatedBy: "\n\n# Page contract\n\n")[0]
        for rule in ["Look at where the person is before you lay anything out: read_scene gives the face and the free areas",
                     "Nothing on the eyes, nose, mouth or forehead.", "Every beat has one movement that means something",
                     "Then it rests before it leaves.", "No boxes, borders or gradients that say nothing.",
                     "at most two type sizes in it", "Something that stays on screen across beats is a beat of its own.",
                     "Graphics in front may also use the `over` areas; in a close shot that is where the room is.",
                     "The main word or number of a beat is at least a sixth of the picture's width high (180 px at 1080). No room? Hide the captions, go above the hairline or behind the head, or say less.",
                     "9. Never say it twice. When a beat shows the words being spoken, hide the captions; their place is then yours. Otherwise leave them on and don't repeat them.",
                     "with the captions on and hidden"] {
            #expect(rules.contains(rule), "\(rule)")
        }
        #expect(!rules.contains("Don't repeat the captions."))
        #expect(rules.utf8.count <= 3_000)
    }

    /// While the scene tools are listed, Claude Code and Codex wait for a tool as long as a page's check takes; otherwise
    /// as before.
    @Test func theCLIsWaitForAChecksLength() {
        let url = URL(string: "http://127.0.0.1:4000/mcp")!
        #expect(CLIConnector.codexMCPServers(url: url, bearerVariable: "B", scenes: false)
            == #"{voxclip={url="http://127.0.0.1:4000/mcp",bearer_token_env_var="B",default_tools_approval_mode="approve"}}"#)
        #expect(CLIConnector.codexMCPServers(url: url, bearerVariable: "B", scenes: true)
            == #"{voxclip={url="http://127.0.0.1:4000/mcp",bearer_token_env_var="B",default_tools_approval_mode="approve",tool_timeout_sec=900}}"#)
        #expect(CLIConnector.claudeHarnessEnvironment(scenes: false).isEmpty)
        #expect(CLIConnector.claudeHarnessEnvironment(scenes: true) == ["MCP_TOOL_TIMEOUT": "900000"])
    }

    /// The clock a harness run's CLI process reads: a directing run's 45 minutes and two for the answer beyond the
    /// request's own limit, and the time spent checking, a check under way included.
    @Test func theRunClockAddsTheDirectingTimeAndTheChecks() {
        let clock = AgentRunClock(), start = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(clock.extra(over: .seconds(120), at: start) == .zero)
        clock.beginCheck(at: start)
        clock.beginCheck(at: start.addingTimeInterval(10))
        clock.endCheck(at: start.addingTimeInterval(30))
        #expect(clock.extra(over: .seconds(120), at: start.addingTimeInterval(40)) == .seconds(40), "one check is still under way")
        clock.endCheck(at: start.addingTimeInterval(60))
        clock.direct()
        #expect(clock.extra(over: .seconds(120), at: start.addingTimeInterval(90)) == .seconds(60 + 45 * 60))
        #expect(!clock.outOfTime(started: start, at: start.addingTimeInterval(45 * 60 + 59)))
        #expect(clock.outOfTime(started: start, at: start.addingTimeInterval(45 * 60 + 60)))
    }

    /// Review 5, cause 7 (finding 8): a directing request that finds a key at send time is refused and built again after the
    /// key's own check and OK, as an ordinary request: without the scene tools, the run's results and the larger replies.
    @Test func aDirectingRequestThatFindsAKeyGoesAgainWithoutTheSceneTools() async throws {
        try await AgentScenes.$override.withValue(true) {
            let holder = Mutex<ScriptedConnector?>(nil)
            let (session, connector) = try Self.session([
                (Self.guide, nil),
                (Self.read, { @Sendable in
                    let connector = holder.withLock { $0 }
                    await connector?.setAuthMethod("api_key")
                    throw AgentScenes.NeedsPlan()
                }),
                (Rows.done, nil),
            ])
            holder.withLock { $0 = connector }
            await Rows.send(session, "Direct this clip.")
            let requests = await connector.requests
            try #require(requests.count == 3)
            #expect(requests[1].system.contains("scene_guide") && requests[1].instruction.contains("scene_guide"))
            #expect(!requests[2].system.contains("scene_guide") && !requests[2].instruction.contains("scene_guide"))
            #expect(requests[2].maxOutputTokens == 4096)
        }
    }

    /// Review 5, cause 7 (finding 8): a directing run resumed on a key, after its OK, starts an ordinary request without the
    /// run's results, budget and tools.
    @Test func aDirectingRunResumedOnAKeyIsAnOrdinaryRequest() async throws {
        try await AgentScenes.$override.withValue(true) {
            let holder = Mutex<ScriptedConnector?>(nil)
            let (session, connector) = try Self.session([
                (Self.guide, { @Sendable in
                    let connector = holder.withLock { $0 }
                    await connector?.setAuthMethod("api_key")
                }),
                (Self.read, nil), (Rows.done, nil),
            ])
            holder.withLock { $0 = connector }
            await Rows.send(session, "Direct this clip.")
            let requests = await connector.requests
            try #require(requests.count >= 2)
            #expect(!requests[1].system.contains("scene_guide") && !requests[1].instruction.contains("scene_guide"))
            #expect(requests.dropFirst().allSatisfy { $0.maxOutputTokens == 4096 })
            #expect(requests.count == 3, "an ordinary run goes on to its end")
        }
    }
}
