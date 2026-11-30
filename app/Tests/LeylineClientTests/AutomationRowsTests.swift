// SPDX-License-Identifier: Apache-2.0

import Foundation
import LeylineProto
import XCTest

@testable import LeylineClient

/// The Radio sidebar's automation rows: what each waits for and does in words, its counts and
/// times, whether it waits on you, which ones are listed, and how an ended one says why.
final class AutomationRowsTests: XCTestCase {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    /// 2026-11-29 14:05:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_795_961_100)

    static func ns(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1e9) }
    static func ns(minutesFromNow m: Double) -> Int64 { ns(now.addingTimeInterval(m * 60)) }

    func automation(
        _ id: String = "auto_1", name: String = "hourly", every ms: Int64? = 3_600_000,
        state: Leyline_V1_AutomationState = .automationActive
    ) -> Leyline_V1_Automation {
        var a = Leyline_V1_Automation()
        a.automationID = id
        a.name = name
        a.conversationID = "conv_1"
        a.state = state
        a.maxFirings = 100
        if let ms { a.when.schedule.everyMs = ms }
        a.then = [.with { $0.wake = .with { $0.note = "look" } }]
        return a
    }

    func when(_ build: (inout Leyline_V1_Schedule) -> Void) -> String {
        var t = Leyline_V1_AutomationTrigger()
        build(&t.schedule)
        return AutomationRow.whenWords(t, now: Self.now, calendar: Self.calendar)
    }

    func row(
        _ a: Leyline_V1_Automation, conversation: Leyline_V1_Conversation? = nil
    ) -> AutomationRow {
        AutomationRow(a, conversation: conversation, now: Self.now, calendar: Self.calendar)
    }

    // MARK: The line

    func testAScheduleSaysItselfInTheLargestWholeUnit() {
        XCTAssertEqual(when { $0.everyMs = 3_600_000 }, "Every hour")
        XCTAssertEqual(when { $0.everyMs = 7_200_000 }, "Every 2 hours")
        XCTAssertEqual(when { $0.everyMs = 60_000 }, "Every minute")
        XCTAssertEqual(when { $0.everyMs = 900_000 }, "Every 15 minutes")
        XCTAssertEqual(when { $0.everyMs = 5_400_000 }, "Every 90 minutes")
        XCTAssertEqual(when { $0.everyMs = 90_000 }, "Every 90 seconds")
        XCTAssertEqual(when { $0.dailyAtMinute = 18 * 60 }, "Daily at 18:00")
        XCTAssertEqual(when { $0.dailyAtMinute = 9 * 60 + 5 }, "Daily at 09:05")
        XCTAssertEqual(when { $0.onceAtNs = Self.ns(minutesFromNow: 25) }, "Once at 14:30")
        XCTAssertEqual(
            when { $0.onceAtNs = Self.ns(minutesFromNow: 19 * 60) }, "Once tomorrow at 09:05")
        XCTAssertEqual(
            when { $0.onceAtNs = Self.ns(minutesFromNow: 3 * 24 * 60) }, "Once on Dec 2 at 14:05")
        XCTAssertEqual(when { _ in }, "On a schedule", "a schedule with no kind")
    }

    func testAWhenThisBuildDoesNotKnowIsARadioEvent() {
        let unknown = Leyline_V1_AutomationTrigger()
        XCTAssertEqual(
            AutomationRow.whenWords(unknown, now: Self.now, calendar: Self.calendar),
            "On a radio event")
        XCTAssertEqual(AutomationRow.symbol(unknown), "dot.radiowaves.left.and.right")
        var t = Leyline_V1_AutomationTrigger()
        t.schedule.everyMs = 60_000
        XCTAssertEqual(AutomationRow.symbol(t), "clock")
    }

    func testWhatItDoesIsAListAndAnUnknownActionIsAnAction() {
        let wake = Leyline_V1_AutomationAction.with { $0.wake = .init() }
        let unknown = Leyline_V1_AutomationAction()
        XCTAssertEqual(AutomationRow.thenWords([wake]), "wakes the assistant")
        XCTAssertEqual(AutomationRow.thenWords([]), "does nothing")
        XCTAssertEqual(AutomationRow.thenWords([unknown]), "takes an action")
        XCTAssertEqual(
            AutomationRow.thenWords([unknown, wake]), "wakes the assistant and takes an action")
        XCTAssertEqual(
            AutomationRow.thenWords([unknown, wake, unknown]),
            "wakes the assistant and takes 2 actions")
    }

    func testTheRowsLineIsWhenThenWhat() {
        XCTAssertEqual(row(automation()).line, "Every hour · wakes the assistant")
        var daily = automation(every: nil)
        daily.when.schedule.dailyAtMinute = 18 * 60
        XCTAssertEqual(row(daily).line, "Daily at 18:00 · wakes the assistant")
    }

    // MARK: The counts

    func testTheCountsSayHowOftenAndWhen() {
        var a = automation()
        a.nextFireAtNs = Self.ns(minutesFromNow: 55)
        XCTAssertEqual(row(a).fired, "not fired yet · next 15:00")
        a.firings = 1
        a.lastFiredAtNs = Self.ns(minutesFromNow: -5)
        XCTAssertEqual(row(a).fired, "fired once, 14:00 · next 15:00")
        a.firings = 3
        XCTAssertEqual(row(a).fired, "fired 3 times, last 14:00 · next 15:00")
        a.nextFireAtNs = Self.ns(minutesFromNow: 24 * 60)
        XCTAssertEqual(row(a).fired, "fired 3 times, last 14:00 · next tomorrow 14:05")
        a.lastFiredAtNs = Self.ns(minutesFromNow: -2 * 24 * 60)
        a.nextFireAtNs = 0
        XCTAssertEqual(row(a).fired, "fired 3 times, last Nov 27 14:05", "no next")
        a.state = .automationCompleted
        a.nextFireAtNs = Self.ns(minutesFromNow: 55)
        XCTAssertFalse(row(a).fired.contains("next"), "an ended one fires no more")
    }

    func testTheTooltipHasTheLimitsAndTheLastResult() {
        var a = automation()
        a.expiresAtNs = Self.ns(minutesFromNow: 24 * 60)
        XCTAssertEqual(
            row(a).detail,
            "Every hour · wakes the assistant. At most 100 firings, until tomorrow 14:05.")
        a.lastResult.summary = "woke conv_1"
        a.lastResult.atNs = Self.ns(minutesFromNow: -5)
        XCTAssertTrue(row(a).detail.hasSuffix(" Last: woke conv_1."))
    }

    // MARK: The status

    func waiting(woken: String? = nil, viewTool: Bool = false) -> Leyline_V1_Conversation {
        var c = Leyline_V1_Conversation()
        c.conversationID = "conv_1"
        c.state = .conversationWaiting
        c.pending.callID = "c1"
        c.pending.tool = "remove_bookmark"
        c.pending.viewTool = viewTool
        var user = Leyline_V1_Turn()
        user.role = .user
        if let woken {
            user.origin = .scheduleWake
            user.automationID = woken
        }
        c.turns = [user, .with { $0.role = .assistant }]
        return c
    }

    func testAQuestionInTheTurnItWokeIsWaitingOnYou() {
        let a = automation()
        XCTAssertEqual(row(a, conversation: waiting(woken: "auto_1")).status, .asks)
        XCTAssertEqual(
            row(a, conversation: waiting(woken: "auto_1")).statusWords,
            "waiting to ask you something")
        XCTAssertEqual(
            row(a, conversation: waiting(woken: "auto_2")).status, .active,
            "another automation's wake asks: that row says so")
        XCTAssertEqual(
            row(a, conversation: waiting()).status, .active,
            "the person's own question, with no wake held behind it")
        XCTAssertEqual(
            row(a, conversation: waiting(woken: "auto_1", viewTool: true)).status, .active,
            "a view tool is the app's to answer, not a question")
    }

    func testAWakeHeldBehindAQuestionOrATurnSaysWhichItWaitsFor() {
        var a = automation()
        a.pendingWake.events = [.with { $0.text = "the schedule fired (every 1 h)" }]
        XCTAssertEqual(row(a, conversation: waiting()).status, .asks)
        var thinking = waiting()
        thinking.state = .conversationThinking
        thinking.clearPending()
        XCTAssertEqual(row(a, conversation: thinking).status, .wakeWaits)
        XCTAssertEqual(
            row(a, conversation: thinking).statusWords,
            "will wake the assistant when its turn ends")
        XCTAssertEqual(row(a).status, .wakeWaits, "a conversation the mirror does not hold")
        XCTAssertNil(row(automation()).statusWords, "an active one shows its counts")
    }

    func testAnEndedOneSaysWhy() {
        func ended(_ reason: Leyline_V1_AutomationEnd.Reason, by: String = "") -> String? {
            var a = automation(
                state: reason == .cancelled ? .automationCancelled : .automationCompleted)
            a.ended.reason = reason
            a.ended.by.kind = by
            return row(a).statusWords
        }
        XCTAssertEqual(ended(.expired), "ended: its time ran out")
        XCTAssertEqual(ended(.maxFirings), "ended: it reached its 100 firings")
        XCTAssertEqual(ended(.once), "done: it fired once")
        XCTAssertEqual(ended(.cancelled), "stopped")
        XCTAssertEqual(ended(.cancelled, by: "cli"), "stopped by another terminal")
        XCTAssertEqual(ended(.cancelled, by: "app"), "stopped by the app")
        XCTAssertEqual(ended(.conversationGone), "ended with its conversation")
        var a = automation(state: .automationCompleted)
        a.ended.message = "the daemon ended it"
        XCTAssertEqual(row(a).statusWords, "ended: the daemon ended it")
        a.ended.message = ""
        XCTAssertEqual(row(a).statusWords, "ended")
        XCTAssertTrue(row(a).isEnded)
    }

    // MARK: Which are listed

    func testActiveFirstThenTheRecentlyEndedInTheOrderTheyWereMade() {
        var old = automation("auto_0", name: "old", state: .automationCancelled)
        old.ended.atNs = Self.ns(minutesFromNow: -30)
        var recent = automation("auto_1", name: "recent", state: .automationCompleted)
        recent.ended.atNs = Self.ns(minutesFromNow: -2)
        let b = automation("auto_3", name: "b")
        let a = automation("auto_2", name: "a")
        var undated = automation("auto_4", name: "undated", state: .automationCompleted)
        undated.ended.atNs = 0
        let rows = AutomationRow.rows(
            [b, old, recent, a, undated], conversations: [], now: Self.now,
            calendar: Self.calendar)
        XCTAssertEqual(rows.map(\.name), ["a", "b", "recent"])
        XCTAssertEqual(
            AutomationRow.rows([], conversations: [], now: Self.now, calendar: Self.calendar),
            [], "the section is absent with none")
        let later = Self.now.addingTimeInterval(AutomationRow.endedShownFor)
        XCTAssertEqual(
            AutomationRow.rows([recent], conversations: [], now: later, calendar: Self.calendar)
                .map(\.name),
            [], "an ended one drops out after a few minutes")
    }

    func testANamelessOneIsNamedByItsID() {
        XCTAssertEqual(row(automation(name: "")).name, "auto_1")
    }
}
