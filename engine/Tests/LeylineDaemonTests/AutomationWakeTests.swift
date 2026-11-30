// SPDX-License-Identifier: GPL-3.0-or-later

// Automations over the socket, with the scripted fake worker as the assistant (automation.proto;
// docs/plans/automation.md, AU-2): a schedule's wake reaching the worker as a wake with no view
// tools, a wake that waits for a turn to end, the automations in GetState, and a conversation's
// deletion cancelling its automations. AutomationStoreTests has the schedules and limits.

import EngineCore
import Foundation
import GRPCCore
@testable import LeylineServer
import LeylineProto
import XCTest

final class AutomationWakeTests: XCTestCase {
    /// A daemon whose automations tick every 50 ms and whose `ley` is the fake worker.
    private func withAutomations(scripts: [String], dir: String? = nil,
                                 _ body: @escaping @Sendable (DaemonClients) async throws -> Void) async throws
    {
        let owned = dir == nil
        let dir = try dir ?? makeTempDir("automations")
        defer { if owned { try? FileManager.default.removeItem(atPath: dir) } }
        let ley = try writeFakeWorkerLey(in: dir, scripts: scripts)
        var timing = AutomationStore.Timing()
        timing.tickEvery = .milliseconds(50)
        try await withDaemon(dir: dir, leyPath: ley, automationTiming: timing) { c in
            var key = Leyline_V1_SetCredentialRequest()
            key.provider = "anthropic"
            key.secret = "sk-test-automations-0042"
            _ = try await c.credentials.setCredential(key, metadata: testMetadata)
            var feature = Leyline_V1_FeatureModel()
            feature.feature = "assistant"
            feature.provider = "anthropic"
            feature.model = "claude-test"
            _ = try await c.credentials.setFeatureModel(feature, metadata: testMetadata)
            try await body(c)
        }
    }

    /// A conversation offering the view tool `pan_view`.
    private func start(_ c: DaemonClients) async throws -> String {
        var request = Leyline_V1_StartConversationRequest()
        var tool = Leyline_V1_ViewTool()
        tool.name = "pan_view"
        tool.description_p = "moves the client's own view"
        tool.inputSchemaJson = #"{"type": "object"}"#
        request.viewTools = [tool]
        return try await c.assistant.startConversation(request, metadata: testMetadata).conversationID
    }

    private func create(_ c: DaemonClients, _ conversationID: String, _ schedule: Leyline_V1_Schedule.OneOf_Kind) async throws
        -> Leyline_V1_Automation
    {
        var request = Leyline_V1_CreateAutomationRequest()
        request.name = "check the band"
        request.conversationID = conversationID
        request.when.schedule.kind = schedule
        var action = Leyline_V1_AutomationAction()
        action.wake.note = "look at what monitor caught"
        request.then = [action]
        return try await c.automations.createAutomation(request, metadata: testMetadata)
    }

    private func conversation(_ c: DaemonClients, _ id: String, within seconds: Double = 10,
                              until: (Leyline_V1_Conversation) -> Bool) async throws -> Leyline_V1_Conversation
    {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var latest = try await c.daemon.conversations.get(id)
        while !until(latest), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            latest = try await c.daemon.conversations.get(id)
        }
        XCTAssertTrue(until(latest), "the conversation never got there; it is \(latest.state) with \(latest.turns.count) turns")
        return latest
    }

    private func automation(_ c: DaemonClients, _ id: String, within seconds: Double = 5,
                            until: (Leyline_V1_Automation) -> Bool) async throws -> Leyline_V1_Automation
    {
        var ref = Leyline_V1_AutomationRef()
        ref.automationID = id
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var latest = try await c.automations.getAutomation(ref, metadata: testMetadata)
        while !until(latest), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            latest = try await c.automations.getAutomation(ref, metadata: testMetadata)
        }
        XCTAssertTrue(until(latest), "the automation never got there: \(latest)")
        return latest
    }

    private static func finished(turns: Int) -> (Leyline_V1_Conversation) -> Bool {
        { $0.turns.count == turns && $0.state == .conversationIdle }
    }

    func testAScheduleWakesTheWorkerWithNoViewTools() async throws {
        try await withAutomations(scripts: ["heard\nend"]) { c in
            let id = try await self.start(c)
            let made = try await self.create(c, id, .onceAtNs(WallClock.nowNs() + 200_000_000))
            let woken = try await self.conversation(c, id, until: Self.finished(turns: 2))
            let wake = woken.turns[0]
            XCTAssertEqual(wake.role, .user)
            XCTAssertEqual(wake.origin, .scheduleWake, "the turn is the daemon's, not the user's")
            XCTAssertEqual(wake.automationID, made.automationID)
            XCTAssertTrue(wake.text.hasPrefix("<wake automation=\"\(made.automationID)\""), wake.text)
            XCTAssertTrue(wake.text.contains("Your note: look at what monitor caught"), wake.text)
            XCTAssertEqual(woken.turns[1].text, "heard scheduleWake \(made.automationID) views none",
                           "the worker hears a wake, with no view tools offered")
            XCTAssertEqual(woken.viewTools.map(\.name), ["pan_view"], "the conversation keeps its view tools for the user's turns")

            let done = try await self.automation(c, made.automationID) { $0.state == .automationCompleted }
            XCTAssertEqual(done.ended.reason, .once)
            XCTAssertEqual(done.lastResult.summary, "woke \(id)")

            let state = try await c.control.getState(Leyline_V1_GetStateRequest(), metadata: testMetadata)
            XCTAssertEqual(state.automations.map(\.automationID), [made.automationID], "GetState carries the automations")
            XCTAssertEqual(state.automations.first?.state, .automationCompleted)
            XCTAssertTrue(FileManager.default.fileExists(atPath: c.socketPath.replacingOccurrences(of: "/d.sock", with: "/store/automations.json")))
        }
    }

    func testAWakeWaitsForTheTurnOnAndGoesAfter() async throws {
        try await withAutomations(scripts: ["heard\nsleep 2500\nend\n\nheard\nend"]) { c in
            let id = try await self.start(c)
            var message = Leyline_V1_SendMessageRequest()
            message.conversationID = id
            message.text = "watch GMRS for me"
            _ = try await c.assistant.sendMessage(message, metadata: testMetadata)
            let made = try await self.create(c, id, .onceAtNs(WallClock.nowNs() + 100_000_000))
            let waiting = try await self.automation(c, made.automationID) { $0.hasPendingWake }
            XCTAssertTrue(waiting.lastResult.summary.hasPrefix("the wake waits: the conversation is on a turn"),
                          waiting.lastResult.summary)

            let woken = try await self.conversation(c, id, until: Self.finished(turns: 4))
            XCTAssertEqual(woken.turns[0].origin, .unspecified, "the user's turn is the user's")
            XCTAssertEqual(woken.turns[1].text, "heard unspecified - views pan_view", "a user's turn is offered the view tools")
            XCTAssertEqual(woken.turns[2].origin, .scheduleWake)
            XCTAssertEqual(woken.turns[3].text, "heard scheduleWake \(made.automationID) views none")
            let after = try await self.automation(c, made.automationID) { !$0.hasPendingWake }
            XCTAssertEqual(after.lastResult.summary, "woke \(id)")
        }
    }

    func testAutomationsOutliveARestartAndGoWithTheirConversation() async throws {
        let dir = try makeTempDir("automations")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let box = LockedBox<Leyline_V1_Automation>()
        try await withAutomations(scripts: ["end"], dir: dir) { c in
            let id = try await self.start(c)
            box.set(try await self.create(c, id, .everyMs(3_600_000)))
        }
        let made = try XCTUnwrap(box.get())
        try await withAutomations(scripts: ["end"], dir: dir) { c in
            let listed = try await c.automations.listAutomations(Leyline_V1_ListAutomationsRequest(), metadata: testMetadata)
            XCTAssertEqual(listed.automations, [made], "the restart keeps the automation whole")

            var ref = Leyline_V1_ConversationRef()
            ref.conversationID = made.conversationID
            _ = try await c.assistant.deleteConversation(ref, metadata: testMetadata)
            let gone = try await self.automation(c, made.automationID) { $0.state == .automationCancelled }
            XCTAssertEqual(gone.ended.reason, .conversationGone)
        }
    }
}

/// One value set inside a daemon closure and read after it.
final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func get() -> T? { lock.withLock { value } }
}
