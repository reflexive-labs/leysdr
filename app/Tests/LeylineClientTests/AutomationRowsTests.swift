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

    // MARK: Radio triggers and actions

    func carrier(
        band: String = "GMRS 462 MHz", channels: [(String, UInt64)] = [],
        edge: Leyline_V1_CarrierEdge = .unspecified
    ) -> Leyline_V1_AutomationTrigger {
        var t = Leyline_V1_AutomationTrigger()
        t.carrier.range.minHz = 462_550_000
        t.carrier.range.maxHz = 462_725_000
        t.carrier.minSnrDb = 10
        t.carrier.band = band
        t.carrier.edge = edge
        t.carrier.channels = channels.map { n, hz in
            .with {
                $0.name = n
                $0.hz = hz
            }
        }
        return t
    }

    func words(_ t: Leyline_V1_AutomationTrigger, context: AutomationContext = .init()) -> String {
        AutomationRow.whenWords(t, now: Self.now, calendar: Self.calendar, context: context)
    }

    static let listen = Leyline_V1_AutomationAction.with { $0.listen = .init() }
    static let record = Leyline_V1_AutomationAction.with { $0.record = .init() }
    static let note = Leyline_V1_AutomationAction.with { $0.note.name = "gmrs-log.md" }
    static let notify = Leyline_V1_AutomationAction.with { $0.notify.macosNotification = true }
    static let webhook = Leyline_V1_AutomationAction.with {
        $0.notify.webhook = "https://example.invalid/hook"
    }
    static let wake = Leyline_V1_AutomationAction.with { $0.wake = .init() }

    func testACarrierIsNamedByItsChannelElseItsBandElseItsRange() {
        XCTAssertEqual(words(carrier()), "A carrier in GMRS 462 MHz")
        XCTAssertEqual(
            words(carrier(channels: [("ch18", 462_625_000)])), "A carrier on channel 18",
            "one plan channel is the narrowest name")
        XCTAssertEqual(
            words(carrier(channels: [("ch1", 462_562_500), ("ch2", 462_587_500)])),
            "A carrier in GMRS 462 MHz")
        XCTAssertEqual(words(carrier(band: "")), "A carrier in 462.550–462.725 MHz")
        var one = carrier(band: "")
        one.carrier.range.maxHz = one.carrier.range.minHz
        XCTAssertEqual(words(one), "A carrier on 462.550 MHz")
        XCTAssertEqual(words(carrier(edge: .down)), "A carrier going down in GMRS 462 MHz")
        XCTAssertEqual(words(carrier(edge: .both)), "A carrier up or down in GMRS 462 MHz")
        XCTAssertEqual(
            words(carrier(channels: [("wx3", 162_475_000)])), "A carrier on wx3",
            "another plan's channel keeps the band table's name")
    }

    func testARecordIsNamedByItsDecoder() {
        var t = Leyline_V1_AutomationTrigger()
        t.record.protocol = "aprs"
        XCTAssertEqual(words(t), "An APRS record")
        XCTAssertEqual(
            words(t, context: .init(decoderTitles: ["aprs": "APRS"])), "An APRS record")
        t.record.predicate.all = [.init()]
        XCTAssertEqual(words(t), "An APRS record that matches")
        t.record.protocol = "pocsag"
        XCTAssertEqual(words(t), "A POCSAG record that matches")
        var byJob = Leyline_V1_AutomationTrigger()
        byJob.record.jobID = "job_9"
        XCTAssertEqual(words(byJob), "A decoded record", "a job the mirror does not hold")
        let job = Leyline_V1_Job.with {
            $0.jobID = "job_9"
            $0.decode.decoder = "ais"
        }
        XCTAssertEqual(words(byJob, context: .init(jobs: [job])), "An AIS record")
    }

    func testAJobIsNamedByItsKindAndTheStatesItWaitsFor() {
        var t = Leyline_V1_AutomationTrigger()
        t.job = .init()
        XCTAssertEqual(words(t), "A job ending")
        t.job.kind = "scan"
        XCTAssertEqual(words(t), "A scan ending")
        t.job.kind = "record"
        t.job.states = [.failed]
        XCTAssertEqual(words(t), "A recording failing")
        t.job.states = [.completed, .cancelled, .failed]
        XCTAssertEqual(words(t), "A recording ending")
        t.job.states = [.running, .completed]
        XCTAssertEqual(words(t), "A recording starting or finishing")
        var one = Leyline_V1_AutomationTrigger()
        one.job.jobID = "job_7"
        one.job.states = [.completed]
        XCTAssertEqual(words(one), "One job finishing")
        let job = Leyline_V1_Job.with {
            $0.jobID = "job_7"
            $0.decode = .init()
        }
        XCTAssertEqual(words(one, context: .init(jobs: [job])), "One decoder finishing")
    }

    func testEveryTriggerKindHasItsSymbol() {
        var record = Leyline_V1_AutomationTrigger()
        record.record = .init()
        var job = Leyline_V1_AutomationTrigger()
        job.job = .init()
        XCTAssertEqual(AutomationRow.symbol(carrier()), "dot.radiowaves.left.and.right")
        XCTAssertEqual(AutomationRow.symbol(record), "text.bubble")
        XCTAssertEqual(AutomationRow.symbol(job), "flag.checkered")
    }

    func testEveryActionKindHasItsWordsAndALongListFolds() {
        XCTAssertEqual(AutomationRow.thenWords([Self.listen, Self.record]), "listens and records")
        XCTAssertEqual(AutomationRow.thenWords([Self.notify]), "notifies you")
        XCTAssertEqual(AutomationRow.thenWords([Self.webhook]), "calls a webhook")
        XCTAssertEqual(AutomationRow.thenWords([Self.note]), "adds to gmrs-log.md")
        XCTAssertEqual(
            AutomationRow.thenWords([.with { $0.note = .init() }]), "adds to a note")
        XCTAssertEqual(
            AutomationRow.thenWords([Self.listen, Self.record, Self.note]),
            "listens, records and adds to gmrs-log.md", "three still fit")
        XCTAssertEqual(
            AutomationRow.thenWords([Self.listen, Self.record, Self.note, Self.wake]),
            "listens, records and 2 more")
        XCTAssertEqual(
            AutomationRow.thenWords([
                Self.listen, Self.record, Self.note, Self.notify, Self.wake,
            ]),
            "listens, records and 3 more")
    }

    func testTheLineReadsAsTheExamples() {
        func line(_ t: Leyline_V1_AutomationTrigger, _ then: [Leyline_V1_AutomationAction])
            -> String
        {
            var a = automation(every: nil)
            a.when = t
            a.then = then
            return row(a).line
        }
        XCTAssertEqual(
            line(carrier(band: "GMRS"), [Self.listen, Self.record]),
            "A carrier in GMRS · listens and records")
        XCTAssertEqual(
            line(carrier(channels: [("ch18", 462_625_000)]), [Self.notify]),
            "A carrier on channel 18 · notifies you")
        var aprs = Leyline_V1_AutomationTrigger()
        aprs.record.protocol = "aprs"
        aprs.record.predicate.all = [.init()]
        XCTAssertEqual(
            line(aprs, [Self.note]), "An APRS record that matches · adds to gmrs-log.md")
        var job = Leyline_V1_AutomationTrigger()
        job.job = .init()
        XCTAssertEqual(line(job, [Self.wake]), "A job ending · wakes the assistant")
    }

    func testACarrierAutomationsTooltipSaysWhatACarrierMustClearAndTheRadio() {
        var a = automation(every: nil)
        a.when = carrier()
        a.when.carrier.exclude = [.init(), .init()]
        a.then = [Self.listen]
        a.radio.state = .holding
        a.radio.detail = "watching 462.550 to 462.725 MHz on NESDR SMArt v5"
        XCTAssertEqual(
            row(a).detail,
            "A carrier in GMRS 462 MHz · listens. In 462.550–462.725 MHz, at least 10 dB over"
                + " the floor, 2 ranges left out. At most 100 firings. Watching 462.550 to"
                + " 462.725 MHz on NESDR SMArt v5.")
    }

    // MARK: The radio on the row

    func radioAutomation(_ build: (inout Leyline_V1_AutomationRadio) -> Void)
        -> Leyline_V1_Automation
    {
        var a = automation(every: nil)
        a.conversationID = ""
        a.when = carrier(channels: [("ch18", 462_625_000), ("ch19", 462_650_000)])
        a.then = [Self.listen, Self.record]
        a.radio.state = .holding
        build(&a.radio)
        return a
    }

    func up(_ hz: UInt64, channel: String = "", snr: Double = 20) -> Leyline_V1_AutomationCarrier {
        .with {
            $0.centerHz = hz
            $0.channel = channel
            $0.peakSnrDb = snr
        }
    }

    func testHoldingWithNothingUpIsWatchingWithItsCounts() {
        let r = row(radioAutomation { _ in })
        XCTAssertEqual(r.status, .watching)
        XCTAssertEqual(r.statusWords, "watching · not fired yet")
        XCTAssertEqual(r.radioWord, "watching")
        XCTAssertNil(r.carrier)
    }

    func testACarrierUpSaysWhatItIsOnByChannelElseFrequency() {
        var r = row(radioAutomation { $0.carriers = [up(462_625_000, channel: "ch18")] })
        XCTAssertEqual(r.statusWords, "carrier on channel 18")
        XCTAssertEqual(r.carrier, "channel 18")
        XCTAssertEqual(r.radioWord, "live")
        XCTAssertFalse(r.isRecording)
        r = row(radioAutomation { $0.carriers = [up(462_637_000)] })
        XCTAssertEqual(r.statusWords, "carrier on 462.637 MHz")
        r = row(
            radioAutomation {
                $0.carriers = [
                    up(462_625_000, channel: "ch18", snr: 12),
                    up(462_650_000, channel: "ch19", snr: 30), up(462_700_000, snr: 9),
                ]
            })
        XCTAssertEqual(r.statusWords, "carrier on channel 19 +2", "the strongest, and a count")
    }

    func testListeningAndRecordingSayWhatTheyAreOn() {
        var r = row(
            radioAutomation {
                $0.carriers = [
                    up(462_625_000, channel: "ch18", snr: 12),
                    up(462_650_000, channel: "ch19", snr: 30),
                ]
                $0.listenHz = 462_625_000
            })
        XCTAssertEqual(
            r.statusWords, "listening on channel 18 +1", "the one listen holds, not the strongest")
        r = row(
            radioAutomation {
                $0.carriers = [up(462_625_000, channel: "ch18")]
                $0.listenHz = 462_625_000
                $0.recordJobIds = ["job_r1"]
            })
        XCTAssertEqual(r.statusWords, "listening and recording on channel 18")
        XCTAssertTrue(r.isRecording)
        r = row(radioAutomation { $0.recordJobIds = ["job_r1"] })
        XCTAssertEqual(r.statusWords, "recording", "the recording's hang after the down edge")
        XCTAssertEqual(r.radioWord, "live")
    }

    func testWaitingForTheRadioIsCautionWithTheDaemonsWordsInTheTooltip() {
        var a = radioAutomation {
            $0.state = .waiting
            $0.detail =
                "waiting for the radio: the app tuned NESDR SMArt v5 to 146.520 MHz; it goes back"
                + " once nobody is using the radio"
        }
        XCTAssertEqual(row(a).status, .radioWaits)
        XCTAssertEqual(row(a).statusWords, "waiting for the radio")
        XCTAssertEqual(row(a).radioWord, "waiting")
        XCTAssertTrue(
            row(a).detail.hasSuffix(
                " Waiting for the radio: the app tuned NESDR SMArt v5 to 146.520 MHz; it goes"
                    + " back once nobody is using the radio."))
        a.conversationID = "conv_1"
        a.pendingWake.events = [.init()]
        XCTAssertEqual(
            row(a, conversation: waiting()).status, .asks, "a question outranks the radio")
    }

    func testARowWithoutRadioReportsNone() {
        XCTAssertNil(row(automation()).radioWord)
        var ended = radioAutomation { $0.carriers = [up(462_625_000)] }
        ended.state = .automationCancelled
        XCTAssertNil(row(ended).radioWord, "an ended one says why it ended")
    }

    func testItsRecordingsAreTheRecordJobsItMadeThatTheLibraryLists() {
        func record(_ id: String, by client: String, decode: Bool = false) -> Leyline_V1_Job {
            .with {
                $0.jobID = id
                $0.createdBy.clientID = client
                $0.createdBy.kind = "job"
                if decode { $0.decode = .init() } else { $0.record = .init() }
            }
        }
        let jobs = [
            record("job_01", by: "auto_1"), record("job_03", by: "auto_1"),
            record("job_02", by: "auto_2"), record("job_04", by: "auto_1", decode: true),
            record("job_05", by: "auto_1"),
        ]
        let context = AutomationContext(
            jobs: jobs, listedRecordings: ["job_01", "job_02", "job_03", "job_04"])
        let r = AutomationRow(
            automation(), conversation: nil, now: Self.now, calendar: Self.calendar,
            context: context)
        XCTAssertEqual(
            r.recordings, ["job_03", "job_01"],
            "newest first; another automation's, a decode job and an unlisted one are not")
        XCTAssertEqual(r.recordingsWords, "2 recordings")
        XCTAssertNil(row(automation()).recordingsWords)
    }

    func testItsRecordingIDsOutliveItsJobsAndJoinOneStillRunning() {
        var a = automation()
        // Newest last, as the daemon keeps them; job_01's job is trimmed, job_03's gone with a
        // restart, and job_02 was deleted since, so the Library no longer lists it.
        a.recordingIds = ["ley://recordings/job_01", "ley://recordings/job_02", "job_03"]
        let running = Leyline_V1_Job.with {
            $0.jobID = "job_04"
            $0.createdBy.clientID = "auto_1"
            $0.record = .init()
        }
        let context = AutomationContext(
            jobs: [running], listedRecordings: ["job_01", "job_03", "job_04"])
        let r = AutomationRow(
            a, conversation: nil, now: Self.now, calendar: Self.calendar, context: context)
        XCTAssertEqual(
            r.recordings, ["job_04", "job_03", "job_01"],
            "its ids with no job behind them, the one still running, newest first, the deleted not")
        XCTAssertEqual(r.recordingsWords, "3 recordings")
    }
}
