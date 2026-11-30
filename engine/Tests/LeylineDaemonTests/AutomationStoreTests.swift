// SPDX-License-Identifier: GPL-3.0-or-later

// AutomationStore against a clock the test moves and a waker it scripts (automation.proto;
// docs/plans/automation.md, AU-2): each schedule kind, each limit, the file across a restart, the
// queue of a wake that finds its conversation busy and the fold of the firings behind it.

import EngineCore
import Foundation
@testable import LeylineServer
import LeylineProto
import Synchronization
import XCTest

final class AutomationStoreTests: XCTestCase {
    private let client = ClientContext(id: "cli_test", kind: "cli", label: "xctest")
    private static let minute: Int64 = 60_000_000_000
    private static let hour: Int64 = 60 * minute
    /// 2026-11-29 07:00:00 in Los Angeles.
    private static let start: Int64 = 1_795_964_400 * 1_000_000_000
    private static let zone = TimeZone(identifier: "America/Los_Angeles")!

    /// The test's clock, its waker and the conversations it pretends to have.
    private final class World: Sendable {
        let clock = Mutex<Int64>(AutomationStoreTests.start)
        /// What the next wakes answer; empty is delivered.
        let outcomes = Mutex<[AutomationStore.WakeOutcome]>([])
        let wakes = Mutex<[AutomationStore.WakeRequest]>([])
        let states = Mutex<[String: Leyline_V1_ConversationState]>(["conv_a": .conversationIdle, "conv_b": .conversationIdle])
        let published = Mutex<[Leyline_V1_Automation]>([])

        func advance(_ ns: Int64) { clock.withLock { $0 += ns } }
        var sent: [AutomationStore.WakeRequest] { wakes.withLock { $0 } }
    }

    private func makeStore(_ world: World, path: String) -> AutomationStore {
        var timing = AutomationStore.Timing()
        timing.now = { world.clock.withLock { $0 } }
        timing.tickEvery = nil
        timing.timeZone = Self.zone
        return AutomationStore(path: path, timing: timing, wake: { request in
            world.wakes.withLock { $0.append(request) }
            return world.outcomes.withLock { $0.isEmpty ? .delivered : $0.removeFirst() }
        }, lookup: { id in world.states.withLock { $0[id] } }) { automation, _, _ in
            world.published.withLock { $0.append(automation) }
        }
    }

    private func tempPath() throws -> String {
        let dir = NSTemporaryDirectory() + "leyline-automations-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir + "/store/automations.json"
    }

    private func request(_ schedule: Leyline_V1_Schedule.OneOf_Kind, note: String = "summarise the hour",
                         conversation: String = "conv_a", lastsMs: Int64 = 0, maxFirings: UInt32 = 0)
        -> Leyline_V1_CreateAutomationRequest
    {
        var request = Leyline_V1_CreateAutomationRequest()
        request.name = "hourly summary"
        request.conversationID = conversation
        request.when.schedule.kind = schedule
        var action = Leyline_V1_AutomationAction()
        action.wake.note = note
        request.then = [action]
        request.lastsMs = lastsMs
        request.maxFirings = maxFirings
        return request
    }

    private func refusal(_ body: () async throws -> Void) async -> EngineError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? EngineError
        }
    }

    // MARK: Schedules

    func testOnceFiresAtItsTimeAndCompletes() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let made = try await store.create(request(.onceAtNs(Self.start + 5 * Self.minute)), by: client)
        XCTAssertEqual(made.state, .automationActive)
        XCTAssertTrue(made.automationID.hasPrefix("auto_"))
        XCTAssertEqual(made.nextFireAtNs, Self.start + 5 * Self.minute)
        XCTAssertEqual(made.expiresAtNs, Self.start + 24 * Self.hour, "the default expiry is 24 h")
        XCTAssertEqual(made.maxFirings, 100, "the default is 100 firings")
        XCTAssertEqual(made.createdBy.clientID, "cli_test")

        world.advance(4 * Self.minute)
        await store.tick()
        XCTAssertTrue(world.sent.isEmpty, "nothing fires before its time")

        world.advance(Self.minute)
        await store.tick()
        let after = try await store.get(made.automationID)
        XCTAssertEqual(after.state, .automationCompleted)
        XCTAssertEqual(after.ended.reason, .once)
        XCTAssertEqual(after.firings, 1)
        XCTAssertEqual(after.nextFireAtNs, 0)
        XCTAssertFalse(after.hasPendingWake, "the wake went in")
        XCTAssertEqual(after.lastResult.summary, "woke conv_a")

        let wake = try XCTUnwrap(world.sent.first)
        XCTAssertEqual(wake.conversationID, "conv_a")
        XCTAssertEqual(wake.origin, .scheduleWake)
        XCTAssertEqual(wake.automationID, made.automationID)
        XCTAssertTrue(wake.text.hasPrefix("<wake automation=\"\(made.automationID)\" name=\"hourly summary\">"), wake.text)
        XCTAssertTrue(wake.text.contains("Your note: summarise the hour"), wake.text)
        XCTAssertTrue(wake.text.contains("What happened (1 event, oldest first):\n- 2026-11-29 07:05:00 -08:00 the schedule fired (once at 2026-11-29 07:05:00 -08:00)"), wake.text)
        XCTAssertTrue(wake.text.contains("It also did: nothing else"), wake.text)
        XCTAssertTrue(wake.text.hasSuffix("</wake>"), wake.text)

        world.advance(Self.hour)
        await store.tick()
        XCTAssertEqual(world.sent.count, 1, "once is once")
    }

    func testEveryFiresOnItsStepAndOnceLateAfterADownTime() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.everyMs(3_600_000)), by: client).automationID
        world.advance(Self.hour)
        await store.tick()
        world.advance(Self.hour)
        await store.tick()
        var now = try await store.get(id)
        XCTAssertEqual(now.firings, 2)
        XCTAssertEqual(now.nextFireAtNs, Self.start + 3 * Self.hour)

        // Three and a half hours with nothing ticking: one late firing, then back on the step.
        world.advance(3 * Self.hour + 30 * Self.minute)
        await store.tick()
        now = try await store.get(id)
        XCTAssertEqual(now.firings, 3, "a daemon that was down fires once, not once for each it missed")
        XCTAssertEqual(now.nextFireAtNs, Self.start + 6 * Self.hour)
        XCTAssertTrue(world.sent.last?.text.contains("late: it was due at 2026-11-29 10:00:00 -08:00") == true,
                      world.sent.last?.text ?? "")
    }

    func testDailyFiresAtItsLocalMinute() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.dailyAtMinute(8 * 60 + 30)), by: client).automationID
        let made = try await store.get(id)
        XCTAssertEqual(made.nextFireAtNs, Self.start + 90 * Self.minute, "08:30 the same day")
        world.advance(90 * Self.minute)
        await store.tick()
        let after = try await store.get(id)
        XCTAssertEqual(after.firings, 1)
        XCTAssertEqual(after.nextFireAtNs, Self.start + 90 * Self.minute + 24 * Self.hour, "08:30 the next day")
        XCTAssertTrue(world.sent.first?.text.contains("the schedule fired (daily at 08:30)") == true)
    }

    // MARK: Limits

    func testMaxFiringsCompletesIt() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.everyMs(60_000), maxFirings: 2), by: client).automationID
        for _ in 0..<3 {
            world.advance(Self.minute)
            await store.tick()
        }
        let after = try await store.get(id)
        XCTAssertEqual(after.firings, 2)
        XCTAssertEqual(after.state, .automationCompleted)
        XCTAssertEqual(after.ended.reason, .maxFirings)
        XCTAssertEqual(world.sent.count, 2)
    }

    func testExpiryCompletesIt() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.dailyAtMinute(23 * 60), lastsMs: 3_600_000), by: client).automationID
        world.advance(Self.hour)
        await store.tick()
        let after = try await store.get(id)
        XCTAssertEqual(after.state, .automationCompleted)
        XCTAssertEqual(after.ended.reason, .expired)
        XCTAssertEqual(after.firings, 0)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testTheRefusals() async throws {
        let world = World()
        world.states.withLock { $0["conv_ended"] = .conversationEnded }
        let store = makeStore(world, path: try tempPath())
        let cases: [(Leyline_V1_CreateAutomationRequest, String)] = [
            (request(.everyMs(59_999)), EngineError.Code.invalidArgument),
            (request(.onceAtNs(Self.start - 1)), EngineError.Code.invalidArgument),
            (request(.onceAtNs(Self.start + 25 * Self.hour)), EngineError.Code.invalidArgument),
            (request(.dailyAtMinute(1440)), EngineError.Code.invalidArgument),
            (request(.everyMs(3_600_000), lastsMs: 7 * 24 * 3_600_000 + 1), EngineError.Code.invalidArgument),
            (request(.everyMs(3_600_000), note: String(repeating: "x", count: 4001)), EngineError.Code.invalidArgument),
            (request(.everyMs(3_600_000), conversation: "conv_nobody"), EngineError.Code.invalidArgument),
            (request(.everyMs(3_600_000), conversation: ""), EngineError.Code.invalidArgument),
            (request(.everyMs(3_600_000), conversation: "conv_ended"), EngineError.Code.failedPrecondition),
        ]
        for (bad, code) in cases {
            let error = await refusal { _ = try await store.create(bad, by: client) }
            XCTAssertEqual(error?.code, code, "\(bad)")
        }
        var noWhen = request(.everyMs(3_600_000))
        noWhen.clearWhen()
        let error = await refusal { _ = try await store.create(noWhen, by: client) }
        XCTAssertEqual(error?.code, EngineError.Code.invalidArgument)

        // Seven days exactly is the most an automation lasts.
        _ = try await store.create(request(.everyMs(3_600_000), lastsMs: 7 * 24 * 3_600_000), by: client)
        for _ in 1..<AutomationStore.perConversation {
            _ = try await store.create(request(.everyMs(3_600_000)), by: client)
        }
        let full = await refusal { _ = try await store.create(request(.everyMs(3_600_000)), by: client) }
        XCTAssertEqual(full?.code, EngineError.Code.failedPrecondition)
        XCTAssertTrue(full?.message.contains("8 active automations") == true, full?.message ?? "")
        _ = try await store.create(request(.everyMs(3_600_000), conversation: "conv_b"), by: client)
    }

    func testCancelEndsItAndDropsTheWakeThatWaits() async throws {
        let world = World()
        world.outcomes.withLock { $0 = [.busy("the conversation is on a turn")] }
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.everyMs(60_000)), by: client).automationID
        world.advance(Self.minute)
        await store.tick()
        let waiting = try await store.get(id)
        XCTAssertTrue(waiting.hasPendingWake)
        let cancelled = try await store.cancel(id, by: client)
        XCTAssertEqual(cancelled.state, .automationCancelled)
        XCTAssertEqual(cancelled.ended.reason, .cancelled)
        XCTAssertEqual(cancelled.ended.by.clientID, "cli_test")
        XCTAssertFalse(cancelled.hasPendingWake)
        XCTAssertEqual(cancelled.nextFireAtNs, 0)
        let again = try await store.cancel(id, by: client)
        XCTAssertEqual(again, cancelled, "cancelling an ended automation changes nothing")
    }

    // MARK: The queue

    func testABusyConversationQueuesTheWakeAndFoldsWhatFollows() async throws {
        let world = World()
        // Busy for the first 25 firings, then idle.
        world.outcomes.withLock { $0 = Array(repeating: .busy("the conversation is on a turn"), count: 25) }
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.everyMs(60_000)), by: client).automationID
        for _ in 0..<25 {
            world.advance(Self.minute)
            await store.tick()
        }
        let waiting = try await store.get(id)
        XCTAssertEqual(waiting.firings, 25)
        XCTAssertEqual(waiting.pendingWake.events.count, AutomationStore.keptEvents)
        XCTAssertEqual(waiting.pendingWake.dropped, 5)
        XCTAssertEqual(waiting.pendingWake.events.first?.atNs, Self.start + 6 * Self.minute, "the newest 20 are kept")
        XCTAssertEqual(waiting.lastResult.summary, "the wake waits: the conversation is on a turn")
        XCTAssertEqual(world.sent.count, 25, "one try a tick")

        await store.conversationChanged("conv_a", state: .conversationIdle)
        let woken = try await store.get(id)
        XCTAssertFalse(woken.hasPendingWake)
        XCTAssertEqual(woken.lastResult.summary, "woke conv_a")
        let text = try XCTUnwrap(world.sent.last?.text)
        XCTAssertTrue(text.contains("What happened (25 events, oldest first):\n- 5 earlier events not listed\n- 2026-11-29 07:06:00"), text)
        XCTAssertEqual(text.components(separatedBy: "the schedule fired").count - 1, 20, text)
    }

    func testOneWakeAtATimeForAConversation() async throws {
        let world = World()
        world.outcomes.withLock { $0 = [.busy("on a turn")] }
        let store = makeStore(world, path: try tempPath())
        let first = try await store.create(request(.everyMs(60_000)), by: client).automationID
        let second = try await store.create(request(.everyMs(120_000)), by: client).automationID
        world.advance(2 * Self.minute)
        await store.tick()  // both fire, and the one wake offered finds conv_a busy
        await store.conversationChanged("conv_a", state: .conversationIdle)
        let a = try await store.get(first)
        let b = try await store.get(second)
        XCTAssertNotEqual(a.hasPendingWake, b.hasPendingWake, "one wake went in and the other waits for that turn")
    }

    func testAConversationThatGoesCancelsItsAutomations() async throws {
        let world = World()
        let store = makeStore(world, path: try tempPath())
        let a = try await store.create(request(.everyMs(60_000)), by: client).automationID
        let b = try await store.create(request(.everyMs(60_000), conversation: "conv_b"), by: client).automationID
        await store.conversationDeleted("conv_a")
        await store.conversationChanged("conv_b", state: .conversationEnded)
        for id in [a, b] {
            let after = try await store.get(id)
            XCTAssertEqual(after.state, .automationCancelled)
            XCTAssertEqual(after.ended.reason, .conversationGone)
        }
        let deleted = try await store.get(a)
        XCTAssertTrue(deleted.ended.message.contains("deleted"), deleted.ended.message)
    }

    func testAFailedWakeIsDroppedAndSaysWhy() async throws {
        let world = World()
        world.outcomes.withLock { $0 = [.failed(.credentialMissing("anthropic"))] }
        let store = makeStore(world, path: try tempPath())
        let id = try await store.create(request(.everyMs(60_000)), by: client).automationID
        world.advance(Self.minute)
        await store.tick()
        let after = try await store.get(id)
        XCTAssertFalse(after.hasPendingWake)
        XCTAssertEqual(after.lastResult.error.code, EngineError.Code.credentialMissing)
        XCTAssertEqual(after.state, .automationActive, "the automation goes on; the next firing tries again")
    }

    // MARK: The file

    func testAutomationsOutliveTheDaemon() async throws {
        let path = try tempPath()
        let world = World()
        world.outcomes.withLock { $0 = [.busy("on a turn")] }
        var store = makeStore(world, path: path)
        let id = try await store.create(request(.everyMs(3_600_000)), by: client).automationID
        world.advance(Self.hour)
        await store.tick()
        let before = try await store.get(id)
        XCTAssertTrue(before.hasPendingWake)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))

        store = makeStore(world, path: path)
        await store.load()
        let after = try await store.get(id)
        XCTAssertEqual(after, before, "the file holds the whole automation, its waiting wake included")
        await store.tick()
        let resumed = try await store.get(id)
        XCTAssertFalse(resumed.hasPendingWake, "the wake that waited across the restart goes in")
        world.advance(Self.hour)
        await store.tick()
        let fired = try await store.get(id)
        XCTAssertEqual(fired.firings, 2)

        // An ended automation stays listed for a week, then goes.
        _ = try await store.cancel(id, by: client)
        world.advance(7 * 24 * Self.hour + Self.minute)
        await store.tick()
        let listed = await store.list()
        XCTAssertTrue(listed.isEmpty)
    }
}
