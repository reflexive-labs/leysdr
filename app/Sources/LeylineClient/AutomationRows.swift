// SPDX-License-Identifier: Apache-2.0

// The automations as the Radio sidebar lists them (docs/plans/automation.md, AU-4): a row per
// automation the daemon keeps, saying what it waits for and what it does in one line, how often it
// has fired and when it fires next, and whether its conversation is waiting on you. An automation
// is the daemon's (automation.proto): the rows render the mirror and stop one with
// `CancelAutomation`, as `ley automations` does. A `when` or a `then` this build does not know (the
// radio's events and the actions AU-3 adds) is worded generally rather than left out, so a newer
// daemon's automation is still listed and can still be stopped.

import Foundation
import LeylineProto

/// One automation as the sidebar shows it.
public struct AutomationRow: Sendable, Equatable, Identifiable {
    /// What the row says beside its counts, and whether a press opens the assistant.
    public enum Status: Sendable, Equatable {
        /// Waiting for its `when`.
        case active
        /// Its conversation waits on a question the assistant asked, in the turn it woke or in
        /// the one that holds its wake: a press opens the panel on that conversation.
        case asks
        /// A wake waits for the assistant's turn to end.
        case wakeWaits
        /// It ended, completed or cancelled, with why in words.
        case ended(String)
    }

    public let id: String
    public let name: String
    /// What it waits for and what it does: `Every hour · wakes the assistant`.
    public let line: String
    /// The SF Symbol before its name: a clock for a schedule, the radio's waves for the rest.
    public let symbol: String
    /// How often it has fired and when it fires next: `fired 3 times, last 14:00 · next 15:00`.
    public let fired: String
    public let status: Status
    /// The conversation its wakes go to; empty when it has none.
    public let conversationID: String
    /// Everything at once, for the row's tooltip: the line, the limits and the last result.
    public let detail: String

    public var isEnded: Bool {
        if case .ended = status { return true }
        return false
    }

    /// The row's second line under the name: its status in words where it has one, else its
    /// counts.
    public var statusWords: String? {
        switch status {
        case .active: nil
        case .asks: AutomationRow.asksWords
        case .wakeWaits: AutomationRow.wakeWaitsWords
        case .ended(let why): why
        }
    }

    public static let asksWords = "waiting to ask you something"
    public static let wakeWaitsWords = "will wake the assistant when its turn ends"

    /// How long an ended automation stays listed, dimmed with why it ended, before it drops out.
    /// The daemon keeps one for 7 days (`ley automations` lists it); the sidebar is for what is
    /// going on, so it shows the end long enough to be seen and no longer.
    public static let endedShownFor: TimeInterval = 5 * 60

    /// The rows, active ones first and then those that ended in the last `endedShownFor`, each
    /// in the order they were made (ids are ULIDs). `conversations` decide which ones are
    /// waiting on you.
    public static func rows(
        _ automations: [Leyline_V1_Automation], conversations: [Leyline_V1_Conversation],
        now: Date, calendar: Calendar = .current
    ) -> [AutomationRow] {
        let sorted = automations.sorted { $0.automationID < $1.automationID }
        let active = sorted.filter { $0.state == .automationActive }
        let ended = sorted.filter { a in
            guard a.state == .automationCompleted || a.state == .automationCancelled else {
                return false
            }
            let at = endedAt(a)
            return at > 0 && now.timeIntervalSince(date(at)) < endedShownFor
        }
        return (active + ended).map { a in
            let conv = conversations.first { $0.conversationID == a.conversationID }
            return AutomationRow(a, conversation: conv, now: now, calendar: calendar)
        }
    }

    public init(
        _ a: Leyline_V1_Automation, conversation: Leyline_V1_Conversation?, now: Date,
        calendar: Calendar = .current
    ) {
        id = a.automationID
        name = a.name.isEmpty ? a.automationID : a.name
        line = Self.line(a, now: now, calendar: calendar)
        symbol = Self.symbol(a.when)
        fired = Self.firedWords(a, now: now, calendar: calendar)
        status = Self.status(a, conversation: conversation)
        conversationID = a.conversationID
        detail = Self.detail(a, line: line, now: now, calendar: calendar)
    }

    // MARK: The words

    /// `clock` for a schedule; `dot.radiowaves.left.and.right` for a `when` on the radio, which
    /// is every other kind (AU-3).
    public static func symbol(_ w: Leyline_V1_AutomationTrigger) -> String {
        if case .schedule? = w.kind { return "clock" }
        return "dot.radiowaves.left.and.right"
    }

    /// `Every hour · wakes the assistant`.
    public static func line(
        _ a: Leyline_V1_Automation, now: Date, calendar: Calendar = .current
    ) -> String {
        "\(whenWords(a.when, now: now, calendar: calendar)) · \(thenWords(a.then))"
    }

    /// What it waits for: `Every hour`, `Every 15 minutes`, `Daily at 18:00`, `Once at 14:30`,
    /// `Once tomorrow at 09:00`; a `when` this build does not know is `On a radio event`, since
    /// every kind after the schedule is one (AU-3).
    public static func whenWords(
        _ w: Leyline_V1_AutomationTrigger, now: Date, calendar: Calendar = .current
    ) -> String {
        guard case .schedule(let s)? = w.kind else { return "On a radio event" }
        switch s.kind {
        case .everyMs(let ms)?:
            return "Every " + everyWords(ms)
        case .dailyAtMinute(let m)?:
            return String(format: "Daily at %02d:%02d", (m / 60) % 24, m % 60)
        case .onceAtNs(let ns)?:
            return "Once " + atWords(ns, now: now, calendar: calendar)
        case nil:
            return "On a schedule"
        }
    }

    /// `hour`, `2 hours`, `minute`, `15 minutes`, `90 seconds`: a period as the line says it, in
    /// the largest unit that divides it.
    static func everyWords(_ ms: Int64) -> String {
        let s = max(ms, 0) / 1000
        func unit(_ n: Int64, _ word: String) -> String { n == 1 ? word : "\(n) \(word)s" }
        if s > 0, s % 3600 == 0 { return unit(s / 3600, "hour") }
        if s > 0, s % 60 == 0 { return unit(s / 60, "minute") }
        return unit(s, "second")
    }

    /// What it does, in the daemon's order: `wakes the assistant`. An action this build does not
    /// know is `takes an action`, two of them `takes 2 actions`, and the words are joined as a
    /// sentence's list.
    public static func thenWords(_ then: [Leyline_V1_AutomationAction]) -> String {
        var parts: [String] = []
        var unknown = 0
        for act in then {
            if case .wake? = act.kind {
                if !parts.contains(wakeWords) { parts.append(wakeWords) }
            } else {
                unknown += 1
            }
        }
        if unknown == 1 { parts.append("takes an action") }
        if unknown > 1 { parts.append("takes \(unknown) actions") }
        guard let last = parts.popLast() else { return "does nothing" }
        return parts.isEmpty ? last : parts.joined(separator: ", ") + " and " + last
    }

    static let wakeWords = "wakes the assistant"

    /// `not fired yet · next 15:00`, `fired once, 14:00`, `fired 3 times, last 14:00 · next
    /// 15:00`; an ended one has no next.
    public static func firedWords(
        _ a: Leyline_V1_Automation, now: Date, calendar: Calendar = .current
    ) -> String {
        var words: String
        switch a.firings {
        case 0: words = "not fired yet"
        case 1: words = "fired once"
        default: words = "fired \(a.firings) times"
        }
        if a.firings > 0, a.lastFiredAtNs > 0 {
            words += a.firings == 1 ? ", " : ", last "
            words += clockWords(a.lastFiredAtNs, now: now, calendar: calendar)
        }
        if a.state == .automationActive, a.nextFireAtNs > 0 {
            words += " · next " + clockWords(a.nextFireAtNs, now: now, calendar: calendar)
        }
        return words
    }

    /// The row's status: ended with why; waiting on you when its conversation waits on a
    /// question (not a view tool, which the app answers) and the question is in a turn this
    /// automation woke or its wake is held behind it; a wake waiting on a busy assistant; else
    /// active.
    public static func status(
        _ a: Leyline_V1_Automation, conversation c: Leyline_V1_Conversation?
    ) -> Status {
        if a.state == .automationCompleted || a.state == .automationCancelled {
            return .ended(endedWords(a))
        }
        let waits = a.hasPendingWake
        if let c, c.state == .conversationWaiting, c.hasPending, !c.pending.viewTool,
            waits || wokeLatestTurn(a, in: c)
        {
            return .asks
        }
        return waits ? .wakeWaits : .active
    }

    /// Whether the newest user turn in `c` is a wake from `a`: the turn the assistant is on.
    static func wokeLatestTurn(_ a: Leyline_V1_Automation, in c: Leyline_V1_Conversation) -> Bool {
        guard let user = c.turns.last(where: { $0.role == .user }) else { return false }
        return user.automationID == a.automationID && !a.automationID.isEmpty
    }

    /// Why it ended, as the dimmed row says it: `done: it fired once`, `stopped by another terminal`.
    public static func endedWords(_ a: Leyline_V1_Automation) -> String {
        switch a.ended.reason {
        case .expired: return "ended: its time ran out"
        case .maxFirings: return "ended: it reached its \(a.maxFirings) firings"
        case .once: return "done: it fired once"
        case .cancelled:
            // Who, as the inspector's change note names a client: the app, another terminal.
            let by = a.ended.by
            return by.kind.isEmpty && by.label.isEmpty
                ? "stopped" : "stopped by \(ChangeNote.author(by))"
        case .conversationGone: return "ended with its conversation"
        default:
            let m = a.ended.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return m.isEmpty ? "ended" : "ended: " + m
        }
    }

    /// The tooltip: the line, the limits, and what the last firing did.
    static func detail(
        _ a: Leyline_V1_Automation, line: String, now: Date, calendar: Calendar
    ) -> String {
        var out = [line + "."]
        var limits = "At most \(a.maxFirings) firings"
        if a.expiresAtNs > 0 {
            limits += ", until " + clockWords(a.expiresAtNs, now: now, calendar: calendar)
        }
        out.append(limits + ".")
        let summary = a.lastResult.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.hasLastResult, !summary.isEmpty { out.append("Last: \(summary).") }
        if a.lastResult.hasError, !a.lastResult.error.message.isEmpty {
            out.append(a.lastResult.error.message)
        }
        return out.joined(separator: " ")
    }

    // MARK: Times

    /// `at 14:30` today, `tomorrow at 09:00`, `on Nov 30 at 09:00` otherwise.
    static func atWords(_ ns: Int64, now: Date, calendar: Calendar) -> String {
        let d = date(ns)
        let clock = clock(d, calendar: calendar)
        if calendar.isDate(d, inSameDayAs: now) { return "at \(clock)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
            calendar.isDate(d, inSameDayAs: tomorrow)
        {
            return "tomorrow at \(clock)"
        }
        return "on \(format(d, "MMM d", calendar)) at \(clock)"
    }

    /// `14:30` today, `tomorrow 09:00`, `Nov 30 09:00` otherwise.
    static func clockWords(_ ns: Int64, now: Date, calendar: Calendar) -> String {
        let d = date(ns)
        let clock = clock(d, calendar: calendar)
        if calendar.isDate(d, inSameDayAs: now) { return clock }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
            calendar.isDate(d, inSameDayAs: tomorrow)
        {
            return "tomorrow \(clock)"
        }
        return "\(format(d, "MMM d", calendar)) \(clock)"
    }

    static func clock(_ d: Date, calendar: Calendar) -> String { format(d, "HH:mm", calendar) }

    static func format(_ d: Date, _ pattern: String, _ calendar: Calendar) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = pattern
        return f.string(from: d)
    }

    static func date(_ ns: Int64) -> Date { Date(timeIntervalSince1970: Double(ns) / 1e9) }

    /// When it ended: `ended.at_ns`, else its last firing for a daemon that did not date it.
    static func endedAt(_ a: Leyline_V1_Automation) -> Int64 {
        a.ended.atNs > 0 ? a.ended.atNs : a.lastFiredAtNs
    }
}
