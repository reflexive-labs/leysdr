// SPDX-License-Identifier: Apache-2.0

// The automations as the Radio sidebar lists them (docs/plans/automation.md, AU-4): a row per
// automation the daemon keeps, saying what it waits for and what it does in one line, how often it
// has fired and when it fires next, whether its conversation is waiting on you, and for one that
// watches the radio what the radio is doing for it: watching, on a carrier, listening or
// recording, or waiting for the radio a person took. An automation is the daemon's
// (automation.proto): the rows render the mirror and stop one with `CancelAutomation`, as `ley
// automations` does. A `when` or a `then` this build does not know is worded generally rather
// than left out, so a newer daemon's automation is still listed and can still be stopped.

import Foundation
import LeylineProto

/// What a row reads beside the automation itself: the jobs it started, which recordings the
/// Library lists, and the decoders' titles a record `when` names its protocol by.
public struct AutomationContext: Sendable, Equatable {
    /// The mirror's jobs: a recording the automation made is a record job it created.
    public var jobs: [Leyline_V1_Job]
    /// The job ids of the recordings the Library lists; nil counts every record job, which a
    /// test does. A recording that heard nothing is discarded and never listed.
    public var listedRecordings: Set<String>?
    /// A decoder's title by its manifest name: `aprs` is `APRS`.
    public var decoderTitles: [String: String]

    public init(
        jobs: [Leyline_V1_Job] = [], listedRecordings: Set<String>? = nil,
        decoderTitles: [String: String] = [:]
    ) {
        self.jobs = jobs
        self.listedRecordings = listedRecordings
        self.decoderTitles = decoderTitles
    }
}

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
        /// A carrier `when` whose monitor is on its range, with nothing up.
        case watching
        /// A carrier is up, or listen or record is acting on one: the words (`listening and
        /// recording on channel 18`), what it is on (`channel 18`), and whether a recording runs.
        case live(String, carrier: String, recording: Bool)
        /// A carrier `when` off its range: a person took the radio, or none is free. The
        /// daemon's words for why are the tooltip's.
        case radioWaits
        /// It ended, completed or cancelled, with why in words.
        case ended(String)
    }

    public let id: String
    public let name: String
    /// What it waits for and what it does: `Every hour · wakes the assistant`.
    public let line: String
    /// The SF Symbol before its name: a clock for a schedule, the radio's waves for a carrier, a
    /// speech bubble for a decoded record, a chequered flag for a job.
    public let symbol: String
    /// How often it has fired and when it fires next: `fired 3 times, last 14:00 · next 15:00`.
    public let fired: String
    public let status: Status
    /// The conversation its wakes go to; empty when it has none.
    public let conversationID: String
    /// Everything at once, for the row's tooltip: the line, the limits, the radio and the last
    /// result.
    public let detail: String
    /// The recordings it made that the Library lists, by job id, newest first.
    public let recordings: [String]

    public var isEnded: Bool {
        if case .ended = status { return true }
        return false
    }

    /// The radio in a word for checks: `watching`, `live`, `waiting`; nil for an automation that
    /// does not watch the radio, or one that ended.
    public var radioWord: String? {
        switch status {
        case .watching: "watching"
        case .live: "live"
        case .radioWaits: "waiting"
        default: nil
        }
    }

    /// What it is on while a carrier is up: `channel 18`, `462.5625 MHz`.
    public var carrier: String? {
        if case .live(_, let carrier, _) = status { return carrier }
        return nil
    }

    /// Whether a recording of its runs now.
    public var isRecording: Bool {
        if case .live(_, _, let recording) = status { return recording }
        return false
    }

    /// The row's second line under the name: its status in words where it has one, else its
    /// counts.
    public var statusWords: String? {
        switch status {
        case .active: nil
        case .asks: AutomationRow.asksWords
        case .wakeWaits: AutomationRow.wakeWaitsWords
        case .watching: "watching · " + fired
        case .live(let words, _, _): words
        case .radioWaits: AutomationRow.radioWaitsWords
        case .ended(let why): why
        }
    }

    /// The recordings control's words: `3 recordings`; nil with none.
    public var recordingsWords: String? {
        switch recordings.count {
        case 0: nil
        case 1: "1 recording"
        default: "\(recordings.count) recordings"
        }
    }

    public static let asksWords = "waiting to ask you something"
    public static let wakeWaitsWords = "will wake the assistant when its turn ends"
    public static let radioWaitsWords = "waiting for the radio"

    /// How long an ended automation stays listed, dimmed with why it ended, before it drops out.
    /// The daemon keeps one for 7 days (`ley automations` lists it); the sidebar is for what is
    /// going on, so it shows the end long enough to be seen and no longer.
    public static let endedShownFor: TimeInterval = 5 * 60

    /// The rows, active ones first and then those that ended in the last `endedShownFor`, each
    /// in the order they were made (ids are ULIDs). `conversations` decide which ones are
    /// waiting on you.
    public static func rows(
        _ automations: [Leyline_V1_Automation], conversations: [Leyline_V1_Conversation],
        now: Date, calendar: Calendar = .current, context: AutomationContext = AutomationContext()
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
            return AutomationRow(
                a, conversation: conv, now: now, calendar: calendar, context: context)
        }
    }

    public init(
        _ a: Leyline_V1_Automation, conversation: Leyline_V1_Conversation?, now: Date,
        calendar: Calendar = .current, context: AutomationContext = AutomationContext()
    ) {
        id = a.automationID
        name = a.name.isEmpty ? a.automationID : a.name
        line = Self.line(a, now: now, calendar: calendar, context: context)
        symbol = Self.symbol(a.when)
        let fired = Self.firedWords(a, now: now, calendar: calendar)
        self.fired = fired
        status = Self.status(a, conversation: conversation)
        conversationID = a.conversationID
        recordings = Self.recordings(of: a, in: context)
        detail = Self.detail(a, line: line, now: now, calendar: calendar)
    }

    // MARK: The words

    /// `clock` for a schedule, `dot.radiowaves.left.and.right` for a carrier and for a `when`
    /// this build does not know, `text.bubble` for a decoded record, `flag.checkered` for a job.
    public static func symbol(_ w: Leyline_V1_AutomationTrigger) -> String {
        switch w.kind {
        case .schedule?: "clock"
        case .record?: "text.bubble"
        case .job?: "flag.checkered"
        case .carrier?, nil: "dot.radiowaves.left.and.right"
        }
    }

    /// `Every hour · wakes the assistant`, `A carrier in GMRS 462 MHz · listens and records`.
    public static func line(
        _ a: Leyline_V1_Automation, now: Date, calendar: Calendar = .current,
        context: AutomationContext = AutomationContext()
    ) -> String {
        "\(whenWords(a.when, now: now, calendar: calendar, context: context)) · \(thenWords(a.then))"
    }

    /// What it waits for: `Every hour`, `Every 15 minutes`, `Daily at 18:00`, `Once at 14:30`,
    /// `Once tomorrow at 09:00`; `A carrier in GMRS 462 MHz`, `A carrier on channel 18`; `An APRS
    /// record that matches`; `A scan ending`. A `when` this build does not know is `On a radio
    /// event`, since every kind after the schedule is one.
    public static func whenWords(
        _ w: Leyline_V1_AutomationTrigger, now: Date, calendar: Calendar = .current,
        context: AutomationContext = AutomationContext()
    ) -> String {
        switch w.kind {
        case .schedule(let s)?: scheduleWords(s, now: now, calendar: calendar)
        case .carrier(let c)?: carrierWords(c)
        case .record(let r)?: recordWords(r, context: context)
        case .job(let j)?: jobWords(j, context: context)
        case nil: "On a radio event"
        }
    }

    static func scheduleWords(_ s: Leyline_V1_Schedule, now: Date, calendar: Calendar) -> String {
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

    /// A carrier `when` by the narrowest name it carries: the one plan channel its range holds
    /// (`A carrier on channel 18`), else the band (`A carrier in GMRS 462 MHz`), else the range
    /// (`A carrier in 462.550–462.725 MHz`, `A carrier on 446.000 MHz`). A down edge is `A
    /// carrier going down …`, both edges `A carrier up or down …`. The SNR and the ranges left
    /// out are the tooltip's.
    public static func carrierWords(_ c: Leyline_V1_CarrierTrigger) -> String {
        let what: String
        switch c.edge {
        case .down: what = "A carrier going down"
        case .both: what = "A carrier up or down"
        default: what = "A carrier"
        }
        let band = c.band.trimmingCharacters(in: .whitespaces)
        if c.channels.count == 1, !c.channels[0].name.isEmpty {
            return "\(what) on \(channelWords(c.channels[0].name))"
        }
        if !band.isEmpty { return "\(what) in \(band)" }
        let lo = c.range.minHz
        let hi = c.range.maxHz
        if lo == hi || hi == 0 { return "\(what) on \(hzWords(lo))" }
        return "\(what) in \(rangeWords(lo, hi))"
    }

    /// A plan channel as a sentence says it: GMRS's `ch18` is `channel 18`; every other plan's
    /// name (`wx3`, `marine16`) is as the band table spells it.
    public static func channelWords(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.hasPrefix("ch"), lower.count > 2, lower.dropFirst(2).allSatisfy(\.isNumber) {
            return "channel " + lower.dropFirst(2)
        }
        return name
    }

    /// A record `when`: `An APRS record`, `An APRS record that matches` with a predicate, by the
    /// protocol or by the one decode job's decoder; `A decoded record` when it names neither.
    public static func recordWords(
        _ r: Leyline_V1_RecordTrigger, context: AutomationContext = AutomationContext()
    ) -> String {
        var decoder = r.protocol
        if decoder.isEmpty, !r.jobID.isEmpty,
            let job = context.jobs.first(where: { $0.jobID == r.jobID }),
            case .decode(let d)? = job.config
        {
            decoder = d.decoder
        }
        let matches = r.hasPredicate && !r.predicate.all.isEmpty ? " that matches" : ""
        guard !decoder.isEmpty else { return "A decoded record" + matches }
        let title = context.decoderTitles[decoder] ?? decoder.uppercased()
        return "\(article(title)) \(title) record" + matches
    }

    /// A job `when`: `A job ending`, `A scan ending`, `A recording failing`, `One decoder
    /// finishing` for one job by id. Ending is the default states, completed, cancelled or failed.
    public static func jobWords(
        _ j: Leyline_V1_JobTrigger, context: AutomationContext = AutomationContext()
    ) -> String {
        var kind = j.kind
        if !j.jobID.isEmpty {
            let job = context.jobs.first { $0.jobID == j.jobID }
            kind = job.map(jobKind) ?? ""
        }
        let noun: String
        switch kind {
        case "scan": noun = "scan"
        case "record": noun = "recording"
        case "decode": noun = "decoder"
        case "monitor": noun = "monitor"
        case "watch": noun = "watch"
        default: noun = "job"
        }
        let who = j.jobID.isEmpty ? "A \(noun)" : "One \(noun)"
        return "\(who) \(jobStateWords(j.states))"
    }

    /// `ending` for the default states (completed, cancelled and failed, or none named), else
    /// each state's verb: `finishing`, `stopped`, `failing`, `starting`, `degrading`, joined by or.
    static func jobStateWords(_ states: [Leyline_V1_JobState]) -> String {
        let ends: Set<Leyline_V1_JobState> = [.completed, .cancelled, .failed]
        if states.isEmpty || Set(states) == ends { return "ending" }
        var words: [String] = []
        for s in states {
            let w: String
            switch s {
            case .running: w = "starting"
            case .degraded: w = "degrading"
            case .completed: w = "finishing"
            case .cancelled: w = "stopped"
            case .failed: w = "failing"
            default: continue
            }
            if !words.contains(w) { words.append(w) }
        }
        guard let last = words.popLast() else { return "ending" }
        return words.isEmpty ? last : words.joined(separator: ", ") + " or " + last
    }

    /// The kind `JobTrigger.kind` names a job by: `scan`, `record`, `decode`, `monitor`, `watch`.
    static func jobKind(_ job: Leyline_V1_Job) -> String {
        switch job.config {
        case .scan?: "scan"
        case .record?: "record"
        case .decode?: "decode"
        case .monitor?: "monitor"
        case .watch?: "watch"
        case nil: ""
        }
    }

    /// `an` before a title said with a vowel's sound, its first letter or, for one in capitals,
    /// its first letter's name (`an APRS`, `an FSK`, `a POCSAG`).
    static func article(_ title: String) -> String {
        guard let first = title.first else { return "A" }
        let acronym = title.count > 1 && title == title.uppercased()
        let vowels: Set<Character> = acronym ? Set("AEFHILMNORSX") : Set("AEIOU")
        return vowels.contains(Character(first.uppercased())) ? "An" : "A"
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

    /// The most actions the line names before it folds the rest: `listens, records and 2 more`.
    static let actionsShown = 2

    /// What it does, in the daemon's order: `wakes the assistant`, `listens and records`, `adds
    /// to gmrs-log.md`, `notifies you`. An action this build does not know is `takes an action`,
    /// two of them `takes 2 actions`; the words are joined as a sentence's list, and more than
    /// three fold after the first two (`listens, records and 2 more`) so the line stays short.
    public static func thenWords(_ then: [Leyline_V1_AutomationAction]) -> String {
        var parts: [String] = []
        var unknown = 0
        for act in then {
            guard let words = actionWords(act) else {
                unknown += 1
                continue
            }
            if !parts.contains(words) { parts.append(words) }
        }
        if unknown == 1 { parts.append("takes an action") }
        if unknown > 1 { parts.append("takes \(unknown) actions") }
        if parts.count > actionsShown + 1 {
            let more = parts.count - actionsShown
            parts = Array(parts.prefix(actionsShown)) + ["\(more) more"]
        }
        guard let last = parts.popLast() else { return "does nothing" }
        return parts.isEmpty ? last : parts.joined(separator: ", ") + " and " + last
    }

    /// One action's words, nil for a kind this build does not know.
    static func actionWords(_ act: Leyline_V1_AutomationAction) -> String? {
        switch act.kind {
        case .wake?: return wakeWords
        case .listen?: return "listens"
        case .record?: return "records"
        case .note(let n)?:
            let name = n.name.trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? "adds to a note" : "adds to \(name)"
        case .notify(let n)?:
            if case .webhook? = n.target { return "calls a webhook" }
            return "notifies you"
        case nil: return nil
        }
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
    /// automation woke or its wake is held behind it; on a carrier while one is up or listen or
    /// record acts; a wake waiting on a busy assistant; waiting for the radio; watching; else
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
        let radio = a.hasRadio ? radioStatus(a.radio) : nil
        if let radio, case .live = radio { return radio }
        if waits { return .wakeWaits }
        return radio ?? .active
    }

    /// A carrier automation's radio: waiting while its monitor is off the range; live while a
    /// carrier is up or listen or record still acts on one (a recording runs on past the down
    /// edge); else watching.
    public static func radioStatus(_ r: Leyline_V1_AutomationRadio) -> Status? {
        switch r.state {
        case .waiting: return .radioWaits
        case .holding: break
        default: return nil
        }
        let recording = !r.recordJobIds.isEmpty
        let listening = r.listenHz > 0
        guard !r.carriers.isEmpty || listening || recording else { return .watching }
        // What it is on: the carrier listen holds, else the strongest up.
        let held =
            listening
            ? r.carriers.min {
                distance($0.centerHz, r.listenHz) < distance($1.centerHz, r.listenHz)
            } : nil
        let primary = held ?? r.carriers.max { $0.peakSnrDb < $1.peakSnrDb }
        let on: String
        if let primary {
            on = primary.channel.isEmpty ? hzWords(primary.centerHz) : channelWords(primary.channel)
        } else {
            on = listening ? hzWords(r.listenHz) : ""
        }
        var doing: [String] = []
        if listening { doing.append("listening") }
        if recording { doing.append("recording") }
        var words: String
        if doing.isEmpty {
            words = "carrier on \(on)"
        } else {
            words = doing.joined(separator: " and ") + (on.isEmpty ? "" : " on \(on)")
        }
        let others = r.carriers.count - (primary == nil ? 0 : 1)
        if others > 0 { words += " +\(others)" }
        return .live(words, carrier: on, recording: recording)
    }

    static func distance(_ a: UInt64, _ b: UInt64) -> UInt64 { a > b ? a - b : b - a }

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

    /// The recordings `a` made that the Library lists, newest first: its `recording_ids`, which
    /// outlive a restart and the job's trimming, and the record jobs it created (the daemon starts
    /// them as a `job` client under the automation's id), which also hold one still running and
    /// every one of an automation kept before the field.
    public static func recordings(of a: Leyline_V1_Automation, in context: AutomationContext)
        -> [String]
    {
        guard !a.automationID.isEmpty else { return [] }
        let prefix = "ley://recordings/"
        var ids = Set(
            a.recordingIds.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 })
        for j in context.jobs {
            if case .record? = j.config, j.createdBy.clientID == a.automationID {
                ids.insert(j.jobID)
            }
        }
        // Job ids are ULIDs, so their order is the order they were made in.
        return ids.filter { context.listedRecordings?.contains($0) ?? true }.sorted(by: >)
    }

    /// The tooltip: the line, what a carrier must clear, the limits, the radio in the daemon's
    /// words, and what the last firing did.
    static func detail(
        _ a: Leyline_V1_Automation, line: String, now: Date, calendar: Calendar
    ) -> String {
        var out = [line + "."]
        if case .carrier(let c)? = a.when.kind {
            out.append(carrierDetail(c))
        }
        var limits = "At most \(a.maxFirings) firings"
        if a.expiresAtNs > 0 {
            limits += ", until " + clockWords(a.expiresAtNs, now: now, calendar: calendar)
        }
        out.append(limits + ".")
        let radio = a.radio.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.hasRadio, !radio.isEmpty {
            out.append(ChangeNote.capitalised(radio) + (radio.hasSuffix(".") ? "" : "."))
        }
        let summary = a.lastResult.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.hasLastResult, !summary.isEmpty { out.append("Last: \(summary).") }
        if a.lastResult.hasError, !a.lastResult.error.message.isEmpty {
            out.append(a.lastResult.error.message)
        }
        return out.joined(separator: " ")
    }

    /// `In 462.550–462.725 MHz, at least 10 dB over the floor, 2 ranges left out.`
    static func carrierDetail(_ c: Leyline_V1_CarrierTrigger) -> String {
        let snr = c.minSnrDb > 0 ? c.minSnrDb : 8
        var words = "In \(rangeWords(c.range.minHz, c.range.maxHz)), at least "
        words += ChangeNote.dbWords(snr) + " dB over the floor"
        switch c.exclude.count {
        case 0: break
        case 1: words += ", 1 range left out"
        default: words += ", \(c.exclude.count) ranges left out"
        }
        return words + "."
    }

    // MARK: Frequencies

    /// `462.5625 MHz`: the guide's words, four decimals on an exact half-kilohertz.
    static func hzWords(_ hz: UInt64) -> String { BookmarkNaming.frequencyWords(hz) }

    /// `462.550–462.725 MHz`: the unit once, at the end.
    static func rangeWords(_ lo: UInt64, _ hi: UInt64) -> String {
        let low = hzWords(lo)
        let high = hzWords(hi)
        if let unit = low.split(separator: " ").last, high.hasSuffix(" " + unit) {
            return low.dropLast(unit.count + 1) + "–" + high
        }
        return low + "–" + high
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
