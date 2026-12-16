import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

struct AgentSkillDraftTests {
    @Test(arguments: [false, true]) func leaveDuringLaunch(started: Bool) async throws {
        let sends = Mutex(0)
        let dispatch = AgentSkillDraft.Dispatch { sends.withLock { $0 += 1 } }
        try #require(dispatch.beginSend())
        #expect(!dispatch.wasSent)
        let settlement = Task { await dispatch.settleForLeave() }
        try #require(await TestDeadline.until { dispatch.isWithdrawRequested })
        #expect(!dispatch.wasWithdrawn)
        if started { dispatch.markSent(); dispatch.markSent() } else { dispatch.failedToStart() }
        #expect(await settlement.value == !started)
        #expect(dispatch.wasSent == started)
        #expect(dispatch.wasWithdrawn == !started)
        #expect(sends.withLock { $0 } == (started ? 1 : 0))
        if !started { #expect(!dispatch.beginSend()) }
    }
}
