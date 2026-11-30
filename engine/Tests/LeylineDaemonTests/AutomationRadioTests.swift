// SPDX-License-Identifier: GPL-3.0-or-later

// Automations whose `when` is on the radio, against file radios and a retunable test radio
// (docs/plans/automation.md, AU-3): a carrier automation holding a monitor and its listen, record
// and note; listen moving the owner's channel; yielding to a person's tune and going back; holding
// the range again after a restart; the firing limit; a radio wake reaching the worker; the record
// and job triggers; the recordings it kept; and the refusals at create. CarrierFoldTests has the
// fold, and AutomationShareTests the sharing.

import EngineCore
import Foundation
import GRPCCore
@testable import LeylineServer
import LeylineProto
import SwiftProtobuf
import XCTest

final class AutomationRadioTests: XCTestCase {
    /// band_keyed: 146.0 MHz, an NFM carrier at 146.4 MHz keyed 1.0-3.0 s and 5.5-6.5 s of 8 s.
    private static let keyed = "band_keyed.cf32"
    private static let carrierHz: UInt64 = 146_400_000

    override func setUp() {
        super.setUp()
        // A listen with no owner's channel plays on the daemon's speakers: never in a test.
        SinkFactory.setSilenced(true)
    }

    override func tearDown() {
        SinkFactory.setSilenced(false)
        super.tearDown()
    }

    private func radioTiming() -> AutomationRuntime.Timing {
        var timing = AutomationRuntime.Timing()
        timing.retryAfter = .milliseconds(200)
        return timing
    }

    private func attach(_ c: DaemonClients, _ name: String = keyed) async throws -> String {
        guard FileManager.default.fileExists(atPath: fixturePath(name)) else { throw XCTSkip("fixture \(name) missing") }
        var attach = Leyline_V1_AttachFileDeviceRequest()
        attach.path = fixturePath(name)
        attach.loop = true
        return try await c.control.attachFileDevice(attach, metadata: testMetadata).deviceID
    }

    private func carrier(_ actions: [Leyline_V1_AutomationAction], name: String = "band watch",
                         edge: Leyline_V1_CarrierEdge = .unspecified, maxFirings: UInt32 = 0,
                         min: UInt64 = 146_240_000, max: UInt64 = 146_900_000, conversation: String = "")
        -> Leyline_V1_CreateAutomationRequest
    {
        var request = Leyline_V1_CreateAutomationRequest()
        request.name = name
        request.conversationID = conversation
        request.when.carrier.range.minHz = min
        request.when.carrier.range.maxHz = max
        request.when.carrier.edge = edge
        request.when.carrier.band = "2 m"
        request.when.carrier.channels = [.with { $0.name = "test4"; $0.hz = Self.carrierHz }]
        request.then = actions
        request.maxFirings = maxFirings
        return request
    }

    private static func note(_ name: String, _ template: String = "") -> Leyline_V1_AutomationAction {
        .with { $0.note = .with { $0.name = name; $0.template = template } }
    }

    private static let listen = Leyline_V1_AutomationAction.with { $0.listen = .init() }
    private static let record = Leyline_V1_AutomationAction.with { $0.record = .init() }

    private func automation(_ c: DaemonClients, _ id: String, within seconds: Double = 20,
                            until: (Leyline_V1_Automation) -> Bool) async throws -> Leyline_V1_Automation
    {
        let ref = Leyline_V1_AutomationRef.with { $0.automationID = id }
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        var latest = try await c.automations.getAutomation(ref, metadata: testMetadata)
        while !until(latest), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            latest = try await c.automations.getAutomation(ref, metadata: testMetadata)
        }
        XCTAssertTrue(until(latest), "the automation never got there: \(latest)")
        return latest
    }

    private func state(_ c: DaemonClients) async throws -> Leyline_V1_GetStateResponse {
        try await c.control.getState(Leyline_V1_GetStateRequest(), metadata: testMetadata)
    }

    private func note(_ c: DaemonClients, _ name: String) async throws -> String {
        try await c.notes.readNote(.with { $0.name = name }, metadata: testMetadata).text
    }

    private func refusal(_ c: DaemonClients, _ request: Leyline_V1_CreateAutomationRequest) async -> RPCError? {
        do {
            _ = try await c.automations.createAutomation(request, metadata: testMetadata)
            return nil
        } catch {
            return error as? RPCError
        }
    }

    // MARK: A carrier

    /// The follow-the-traffic automation without the assistant: a carrier comes up, the daemon
    /// listens on a channel of its own (nobody else has one), records it until it drops and notes
    /// a line; cancelling it lets go of the monitor and the channel.
    func testACarrierAutomationListensRecordsAndNotes() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(
                self.carrier([Self.listen, Self.record, Self.note("band-log.md", "{time} {frequency} {channel} {band} {snr} {edge} {nothing}")]),
                metadata: testMetadata)
            XCTAssertEqual(made.state, .automationActive)
            XCTAssertTrue(made.conversationID.isEmpty, "an automation that does not wake needs no conversation")

            let holding = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            XCTAssertTrue(holding.radio.detail.hasPrefix("watching 146.240 MHz to 146.900 MHz on"), holding.radio.detail)
            XCTAssertFalse(holding.radio.monitorJobID.isEmpty)
            XCTAssertFalse(holding.radio.captureID.isEmpty)
            let monitor = try await self.state(c).jobs.first { $0.jobID == holding.radio.monitorJobID }
            XCTAssertEqual(monitor?.state, .running)
            XCTAssertEqual(monitor?.createdBy.clientID, made.automationID, "the monitor is the automation's, not the client's")

            let fired = try await self.automation(c, made.automationID) { $0.firings >= 1 && $0.lastResult.summary.contains("noted") }
            let summary = fired.lastResult.summary
            XCTAssertTrue(summary.contains("listening on 146.400 MHz on a channel of its own"), summary)
            XCTAssertTrue(summary.contains("recording job_"), summary)
            XCTAssertTrue(summary.contains("noted in band-log.md"), summary)
            XCTAssertEqual(fired.radio.listenHz, Self.carrierHz)
            XCTAssertEqual(fired.radio.carriers.first?.channel, "test4")

            let line = try await self.note(c, "band-log.md")
            XCTAssertTrue(line.contains("146.400 MHz test4 2 m"), line)
            XCTAssertTrue(line.contains(" up {nothing}"), "an unknown field is left as written: \(line)")

            let channels = try await self.state(c).channels.filter { $0.owner.clientID == made.automationID }
            XCTAssertEqual(channels.count, 1, "listen keeps one channel of its own")
            XCTAssertEqual(channels.first?.persistent, true)

            // The recording ends after the carrier's down edge and keeps what it heard.
            let recordID = String(summary.split(separator: " ").first { $0.hasPrefix("job_") } ?? "")
                .trimmingCharacters(in: .punctuationCharacters)
            var recording: Leyline_V1_Job?
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while ContinuousClock.now < deadline {
                recording = try await self.state(c).jobs.first { $0.jobID == recordID }
                if let r = recording, !JobStore.isLive(r.state) { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(recording?.state, .cancelled, recording?.statusDetail ?? "no recording \(recordID)")
            XCTAssertEqual(recording?.createdBy.clientID, made.automationID)
            XCTAssertEqual(recording?.statusDetail, "stopped; the recording is complete")
            let manifest = await c.daemon.jobs.recordings.manifest(jobID: recordID)
            XCTAssertGreaterThanOrEqual(manifest?.parts.count ?? 0, 1, "the transmission is a part")

            // With the carrier down and no other up, the channel listen made is gone, so nothing
            // plays the empty frequency's noise.
            var own = channels
            let quiet = ContinuousClock.now.advanced(by: .seconds(10))
            while !own.isEmpty, ContinuousClock.now < quiet {
                try await Task.sleep(nanoseconds: 100_000_000)
                own = try await self.state(c).channels.filter { $0.owner.clientID == made.automationID }
            }
            XCTAssertTrue(own.isEmpty, "listen's own channel goes when its carrier drops")

            let cancelled = try await c.automations.cancelAutomation(.with { $0.automationID = made.automationID }, metadata: testMetadata)
            XCTAssertEqual(cancelled.state, .automationCancelled)
            XCTAssertFalse(cancelled.hasRadio, "an ended automation holds no radio")
            let after = try await self.state(c)
            XCTAssertNotEqual(after.jobs.first { $0.jobID == holding.radio.monitorJobID }?.state, .running)
            XCTAssertTrue(after.channels.filter { $0.owner.clientID == made.automationID }.isEmpty, "its own channel goes with it")
        }
    }

    /// The owner's listening channel is moved, not doubled: the client that made the automation
    /// has a channel on the capture it holds.
    func testListenMovesTheOwnersChannel() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.listen]), metadata: testMetadata)
            let holding = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            var create = Leyline_V1_CreateChannelRequest()
            create.captureID = holding.radio.captureID
            create.offsetHz = 300_000
            create.mode = .nfm
            let mine = try await c.control.createChannel(create, metadata: testMetadata)

            let fired = try await self.automation(c, made.automationID) { $0.firings >= 1 }
            XCTAssertTrue(fired.lastResult.summary.contains("moved \(testClientID)'s channel to 146.400 MHz"), fired.lastResult.summary)
            XCTAssertEqual(fired.radio.listenChannelID, mine.channelID)
            let now = try await self.state(c)
            XCTAssertEqual(now.channels.first { $0.channelID == mine.channelID }?.offsetHz, 400_000)
            XCTAssertTrue(now.channels.filter { $0.owner.clientID == made.automationID }.isEmpty)
        }
    }

    // MARK: The recordings it kept

    /// A recording the record action kept is listed on the automation, and stays listed after the
    /// automation ends; one it was running when the daemon went is listed at the next start when
    /// the restart repair kept it, and one with nothing on disk is not.
    func testListsTheRecordingsItKept() async throws {
        let dir = try makeTempDir("automation-recordings")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let id = LockedValue("")
        let kept = LockedValue("")
        try await withDaemon(dir: dir, automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.record]), metadata: testMetadata)
            id.value = made.automationID
            let listed = try await self.automation(c, made.automationID, within: 30) { !$0.recordingIds.isEmpty }
            let uri = try XCTUnwrap(listed.recordingIds.first)
            XCTAssertTrue(uri.hasPrefix("ley://recordings/job_"), uri)
            kept.value = String(uri.dropFirst("ley://recordings/".count))
            let manifest = await c.daemon.jobs.recordings.manifest(jobID: kept.value)
            XCTAssertNotNil(manifest, "a listed recording is on disk")
            let cancelled = try await c.automations.cancelAutomation(.with { $0.automationID = made.automationID }, metadata: testMetadata)
            XCTAssertTrue(cancelled.recordingIds.contains(uri), "an ended automation keeps its list")
        }

        // As the last daemon would have left it going down mid-recording: the kept recording and
        // one that heard nothing (no directory) running, and nothing listed yet.
        let path = dir + "/store/automations.json"
        var options = JSONDecodingOptions()
        options.ignoreUnknownFields = true
        var file = try Leyline_V1_ListAutomationsResponse(jsonUTF8Bytes: try Data(contentsOf: URL(fileURLWithPath: path)), options: options)
        let i = try XCTUnwrap(file.automations.firstIndex { $0.automationID == id.value })
        file.automations[i].state = .automationActive
        file.automations[i].clearEnded()
        file.automations[i].recordingIds = []
        file.automations[i].radio.recordJobIds = [kept.value, JobID().string]
        try file.jsonUTF8Data().write(to: URL(fileURLWithPath: path))

        try await withDaemon(dir: dir, automationRadioTiming: radioTiming()) { c in
            let again = try await c.automations.getAutomation(.with { $0.automationID = id.value }, metadata: testMetadata)
            XCTAssertEqual(again.recordingIds, ["ley://recordings/\(kept.value)"])
            _ = try await c.automations.cancelAutomation(.with { $0.automationID = id.value }, metadata: testMetadata)
        }
    }

    // MARK: Yielding

    /// A person's tune wins: the monitor pauses and says who moved the radio, and once nobody is
    /// at the controls it tunes back and holds the range again.
    func testYieldsToAPersonsTuneAndGoesBack() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            await c.daemon.store.setPresenceWindow(600_000_000)
            _ = try await c.daemon.registry.attachVirtualDevice(RebindableDevice()).descriptor.id.string
            let made = try await c.automations.createAutomation(self.carrier([Self.note("yield.md")]), metadata: testMetadata)
            let holding = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            let capture = holding.radio.captureID
            let centre = try await self.state(c).captures.first { $0.captureID == capture }?.centerHz
            XCTAssertEqual(centre, 146_000_000)

            var w = Leyline_V1_ParamWrite()
            w.tag = 1
            w.targetID = capture
            w.centerHz = 150_000_000
            let write = w
            _ = try await c.control.writeParams(metadata: testMetadata) { writer in try await writer.write(write) }

            let paused = try await self.automation(c, made.automationID) { $0.radio.state == .waiting }
            XCTAssertTrue(paused.radio.detail.hasPrefix("paused: a terminal tuned rebindable to 150.000 MHz"), paused.radio.detail)
            XCTAssertTrue(paused.radio.detail.contains("goes back to 146.000 MHz once nobody is using the radio"), paused.radio.detail)
            let degraded = try await self.state(c).jobs.first { $0.jobID == paused.radio.monitorJobID }
            XCTAssertEqual(degraded?.state, .degraded)

            let back = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            XCTAssertEqual(back.radio.captureID, capture, "the same capture, tuned back")
            let returned = try await self.state(c).captures.first { $0.captureID == capture }?.centerHz
            XCTAssertEqual(returned, 146_000_000)
        }
    }

    // MARK: Lifetime and limits

    /// A carrier automation is kept across a restart and holds its range again with a new monitor.
    func testHoldsItsRangeAgainAfterARestart() async throws {
        let dir = try makeTempDir("automation-radio")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let id = LockedValue("")
        let firstMonitor = LockedValue("")
        try await withDaemon(dir: dir, automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.note("restart.md")]), metadata: testMetadata)
            id.value = made.automationID
            firstMonitor.value = try await self.automation(c, made.automationID) { $0.radio.state == .holding }.radio.monitorJobID
        }
        try await withDaemon(dir: dir, automationRadioTiming: radioTiming()) { c in
            let kept = try await c.automations.getAutomation(.with { $0.automationID = id.value }, metadata: testMetadata)
            XCTAssertEqual(kept.state, .automationActive)
            _ = try await self.attach(c)
            let again = try await self.automation(c, id.value) { $0.radio.state == .holding }
            XCTAssertNotEqual(again.radio.monitorJobID, firstMonitor.value)
        }
    }

    /// Each carrier fires once per up edge, and the firings count toward max_firings.
    func testFiresOncePerUpEdgeUntilItsLimit() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.note("limit.md")], maxFirings: 2),
                                                                metadata: testMetadata)
            let done = try await self.automation(c, made.automationID, within: 30) { $0.state == .automationCompleted }
            XCTAssertEqual(done.ended.reason, .maxFirings)
            XCTAssertEqual(done.firings, 2)
            let lines = try await self.note(c, "limit.md").split(separator: "\n")
            XCTAssertEqual(lines.count, 2, "one line per up edge: \(lines)")
            for line in lines { XCTAssertTrue(line.contains("carrier up at 146.400 MHz (test4, 2 m)"), String(line)) }
            let monitor = try await self.state(c).jobs.first { $0.jobID == done.radio.monitorJobID || $0.createdBy.clientID == made.automationID }
            XCTAssertNotEqual(monitor?.state, .running, "a completed automation lets go of the radio")
        }
    }

    /// A BOTH trigger tells the note of the down edge too, without counting it.
    func testBothEdgesNoteTheDownEdgeWithoutCountingIt() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.note("both.md", "{edge} {held}")], edge: .both),
                                                                metadata: testMetadata)
            let downed = try await self.automation(c, made.automationID, within: 20) { $0.lastResult.summary.contains("noted") && $0.radio.carriers.isEmpty && $0.firings >= 1 }
            let text = try await self.note(c, "both.md")
            XCTAssertTrue(text.contains("up "), text)
            XCTAssertTrue(text.contains("down "), text)
            XCTAssertEqual(downed.firings, 1, "the down edge is not a firing of its own")
        }
    }

    /// ON AIR is the share of a carrier's own span it was heard in, however long the automation
    /// has been watching: band_keyed's carrier is solid while it is keyed, so its second and later
    /// transmissions read as the first does. Counted from the start of the watch, as `ley monitor`
    /// counts a watch with an end, each read lower than the last, and 0% after an hour.
    func testOnAirIsOfTheCarriersOwnSpanNotTheWholeWatch() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            let made = try await c.automations.createAutomation(self.carrier([Self.note("air.md", "{edge} {on_air} {snr}")], edge: .both),
                                                                metadata: testMetadata)
            var downs: [Substring] = []
            let deadline = ContinuousClock.now.advanced(by: .seconds(40))
            while downs.count < 3, ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 250_000_000)
                let text = (try? await self.note(c, "air.md")) ?? ""
                downs = text.split(separator: "\n").filter { $0.hasPrefix("down ") }
            }
            XCTAssertGreaterThanOrEqual(downs.count, 3, "three transmissions never went down: \(downs)")
            for line in downs {
                let fields = line.split(separator: " ")
                let percent = fields.count > 1 ? Int(fields[1].dropLast()) : nil
                XCTAssertGreaterThanOrEqual(percent ?? -1, 80, "a solid carrier's ON AIR, in \(line)")
            }
            _ = try await c.automations.cancelAutomation(.with { $0.automationID = made.automationID }, metadata: testMetadata)
        }
    }

    // MARK: The wake

    func testARadioWakeReachesTheWorkerWithTheEvent() async throws {
        let dir = try makeTempDir("automation-radio-wake")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let ley = try writeFakeWorkerLey(in: dir, scripts: ["heard\nend"])
        try await withDaemon(dir: dir, leyPath: ley, automationRadioTiming: radioTiming()) { c in
            _ = try await c.credentials.setCredential(.with { $0.provider = "anthropic"; $0.secret = "sk-test-radio-0042" },
                                                      metadata: testMetadata)
            _ = try await c.credentials.setFeatureModel(.with { $0.feature = "assistant"; $0.provider = "anthropic"; $0.model = "claude-test" },
                                                        metadata: testMetadata)
            let conversation = try await c.assistant.startConversation(Leyline_V1_StartConversationRequest(), metadata: testMetadata).conversationID
            _ = try await self.attach(c)
            let wake = Leyline_V1_AutomationAction.with { $0.wake.note = "say what came up" }
            let made = try await c.automations.createAutomation(
                self.carrier([Self.note("wake.md"), wake], maxFirings: 1, conversation: conversation), metadata: testMetadata)
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            var woken = try await c.daemon.conversations.get(conversation)
            while woken.turns.count < 2 || woken.state != .conversationIdle, ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
                woken = try await c.daemon.conversations.get(conversation)
            }
            XCTAssertEqual(woken.turns.count, 2)
            let turn = try XCTUnwrap(woken.turns.first)
            XCTAssertEqual(turn.origin, .radioWake, "a wake from the radio is received text")
            XCTAssertEqual(turn.automationID, made.automationID)
            XCTAssertTrue(turn.text.contains("carrier up at 146.400 MHz (test4, 2 m)"), turn.text)
            XCTAssertTrue(turn.text.contains("noted in wake.md"), turn.text)
            XCTAssertTrue(turn.text.contains("It also does, each time: note in wake.md"), turn.text)
            XCTAssertEqual(woken.turns[1].text, "heard radioWake \(made.automationID) views none")
        }
    }

    // MARK: Records and jobs

    func testARecordTriggerFiresOnAMatchingRecord() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            var request = Leyline_V1_CreateAutomationRequest()
            request.name = "aprs from N0CALL"
            request.when.record.protocol = "aprs"
            var clause = Leyline_V1_Clause()
            clause.field.field = "device_id"
            clause.field.op = .predEq
            clause.field.values = [.with { $0.text = "N0CALL-9" }]
            request.when.record.predicate.all = [clause]
            request.then = [Self.note("aprs.md", "{record} {job} {event}")]
            let made = try await c.automations.createAutomation(request, metadata: testMetadata)
            try await Task.sleep(nanoseconds: 200_000_000)
            for (device, proto) in [("K1ABC", "aprs"), ("N0CALL-9", "ais"), ("N0CALL-9", "aprs")] {
                var r = Leyline_V1_DecodeRecord()
                r.recordID = "rec_\(device)_\(proto)"
                r.protocol = proto
                r.deviceID = device
                r.jobID = "job_aprs"
                await c.daemon.jobs.hub.publish(r)
            }
            let fired = try await self.automation(c, made.automationID) { $0.firings >= 1 }
            XCTAssertEqual(fired.firings, 1)
            let text = try await self.note(c, "aprs.md")
            XCTAssertEqual(text, "rec_N0CALL-9_aprs job_aprs a aprs record from N0CALL-9 matched\n")
        }
    }

    func testAJobTriggerFiresOncePerJobAndState() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            var request = Leyline_V1_CreateAutomationRequest()
            request.name = "monitor done"
            request.when.job.kind = "monitor"
            request.when.job.states = [.completed]
            request.then = [Self.note("jobs.md", "{job} {state}")]
            let made = try await c.automations.createAutomation(request, metadata: testMetadata)
            var config = Leyline_V1_MonitorConfig()
            config.range.minHz = 146_240_000
            config.range.maxHz = 146_900_000
            config.durationMs = 500
            let job = try await c.jobs.startJob(.with { $0.config = .monitor(config) }, metadata: testMetadata)
            let fired = try await self.automation(c, made.automationID) { $0.firings >= 1 }
            try await Task.sleep(nanoseconds: 500_000_000)
            let later = try await c.automations.getAutomation(.with { $0.automationID = made.automationID }, metadata: testMetadata)
            XCTAssertEqual(later.firings, 1, "once per job and state")
            XCTAssertEqual(fired.firings, 1)
            let text = try await self.note(c, "jobs.md")
            XCTAssertEqual(text, "\(job.jobID) completed\n")
        }
    }

    // MARK: Refusals

    func testCreateRefusesWhatTheDaemonCannotCarryOut() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            _ = try await self.attach(c)
            // 0.35 of 2.4 MSPS is 840 kHz.
            var wide = await self.refusal(c, self.carrier([Self.note("x.md")], min: 146_240_000, max: 147_240_000))
            XCTAssertEqual(wide?.code, .invalidArgument)
            XCTAssertTrue(wide?.message.contains("too wide to watch in one capture") == true, wide?.message ?? "")

            var schedule = Leyline_V1_CreateAutomationRequest()
            schedule.name = "hourly listen"
            schedule.when.schedule.everyMs = 3_600_000
            schedule.then = [Self.listen]
            wide = await self.refusal(c, schedule)
            XCTAssertTrue(wide?.message.contains("listen acts on a carrier, so it needs a carrier when") == true, wide?.message ?? "")

            let down = await self.refusal(c, self.carrier([Self.record], edge: .down))
            XCTAssertTrue(down?.message.contains("with edge DOWN there is nothing to record") == true, down?.message ?? "")

            let badNote = await self.refusal(c, self.carrier([Self.note("Band Log.md")]))
            XCTAssertTrue(badNote?.message.contains("is not a note name") == true, badNote?.message ?? "")

            let shellless = await self.refusal(c, self.carrier([.with { $0.notify.webhook = "file:///etc/passwd" }]))
            XCTAssertTrue(shellless?.message.contains("a webhook is an http or https URL") == true, shellless?.message ?? "")

            let wakeWithout = await self.refusal(c, self.carrier([.with { $0.wake.note = "hi" }]))
            XCTAssertTrue(wakeWithout?.message.contains("a wake needs the conversation") == true, wakeWithout?.message ?? "")

            let twice = await self.refusal(c, self.carrier([Self.note("a.md"), Self.note("b.md")]))
            XCTAssertTrue(twice?.message.contains("note is there twice") == true, twice?.message ?? "")
        }
    }
}
