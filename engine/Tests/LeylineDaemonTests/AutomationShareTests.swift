// SPDX-License-Identifier: GPL-3.0-or-later

// A carrier automation sharing the radio with a person (docs/plans/automation.md, "Left after
// this"): a terminal listening inside the watched range keeps its audio while the daemon moves the
// capture under its channel, and the capture goes back when the automation ends; one too far away
// makes it wait; and a file radio with no capture is watched where it plays. CapturePlannerWatchTests
// has the geometry.

import EngineCore
import Foundation
import GRPCCore
@testable import LeylineServer
import LeylineProto
import XCTest

final class AutomationShareTests: XCTestCase {
    override func setUp() {
        super.setUp()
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

    private func watch(_ min: UInt64, _ max: UInt64, _ actions: [Leyline_V1_AutomationAction]) -> Leyline_V1_CreateAutomationRequest {
        var request = Leyline_V1_CreateAutomationRequest()
        request.name = "share"
        request.when.carrier.range.minHz = min
        request.when.carrier.range.maxHz = max
        request.then = actions
        return request
    }

    private static func note(_ name: String) -> Leyline_V1_AutomationAction { .with { $0.note = .with { $0.name = name } } }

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

    private func writeCentre(_ c: DaemonClients, _ capture: String, _ hz: UInt64) async throws {
        var w = Leyline_V1_ParamWrite()
        w.tag = 1
        w.targetID = capture
        w.centerHz = hz
        let write = w
        _ = try await c.control.writeParams(metadata: testMetadata) { writer in try await writer.write(write) }
    }

    /// The longest wait between two audio frames that arrived within `window` of `from`.
    private static func longestGap(_ arrivals: [ContinuousClock.Instant], from: ContinuousClock.Instant, window: Duration) -> Duration {
        let inside = arrivals.filter { $0 >= from && $0 <= from + window }
        var longest: Duration = .zero
        for (a, b) in zip(inside, inside.dropFirst()) where b - a > longest {
            longest = b - a
        }
        return longest
    }

    // MARK: Sharing

    /// A terminal listens on 146.52 MHz at the capture's centre, and an automation watches 146.4 to
    /// 146.6 MHz, which a watch cannot see across the DC hole. The daemon moves the centre to
    /// 146.72 MHz under the terminal's channel, which keeps its frequency as an offset channel and
    /// its audio stream; the gap in its audio is measured against the terminal's own in-capture
    /// retune. Cancelling the automation puts the capture back.
    func testSharesAPersonsCaptureByMovingItsCentre() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            let device = try await c.daemon.registry.attachVirtualDevice(RebindableDevice(blockIntervalNs: 2_000_000)).descriptor.id.string
            var cc = Leyline_V1_CreateCaptureRequest()
            cc.deviceID = device
            cc.centerHz = 146_520_000
            let capture = try await c.control.createCapture(cc, metadata: testMetadata)
            var cch = Leyline_V1_CreateChannelRequest()
            cch.captureID = capture.captureID
            cch.offsetHz = 0
            cch.mode = .nfm
            let channel = try await c.control.createChannel(cch, metadata: testMetadata)

            var sub = Leyline_V1_SubscribeRequest()
            sub.captureID = capture.captureID
            sub.channelID = channel.channelID
            sub.kind = .audio
            sub.policy = .latestWins
            sub.transport = .grpc
            let desc = try await c.bulk.subscribe(sub, metadata: testMetadata)
            var ref = Leyline_V1_StreamRef()
            ref.streamID = desc.streamID
            let arrivals = LockedValue<[ContinuousClock.Instant]>([])
            let ended = LockedValue(false)
            let reader = Task {
                do {
                    try await c.bulk.stream(ref, metadata: testMetadata) { response in
                        for try await _ in response.messages {
                            arrivals.value.append(ContinuousClock.now)
                        }
                    }
                } catch {}
                ended.value = true
            }
            try await Task.sleep(nanoseconds: 500_000_000)

            // The baseline: the terminal's own retune that keeps its channel in the capture.
            let baselineAt = ContinuousClock.now
            try await self.writeCentre(c, capture.captureID, 146_500_000)
            try await Task.sleep(nanoseconds: 500_000_000)
            try await self.writeCentre(c, capture.captureID, 146_520_000)
            try await Task.sleep(nanoseconds: 500_000_000)

            // The terminal wrote a moment ago; making the automation is its own ask, so that does
            // not hold the move back.
            let movedAt = ContinuousClock.now
            let made = try await c.automations.createAutomation(self.watch(146_400_000, 146_600_000, [Self.note("share.md")]),
                                                                metadata: testMetadata)
            let holding = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            XCTAssertEqual(holding.radio.detail,
                           "watching 146.400 MHz to 146.600 MHz on rebindable, sharing the radio with a terminal's channel on 146.520 MHz; moved the radio's centre to 146.720 MHz to fit both")
            XCTAssertEqual(holding.radio.captureID, capture.captureID, "the terminal's capture, not another")
            try await Task.sleep(nanoseconds: 500_000_000)

            let now = try await self.state(c)
            XCTAssertEqual(now.captures.first { $0.captureID == capture.captureID }?.centerHz, 146_720_000)
            let moved = now.channels.first { $0.channelID == channel.channelID }
            XCTAssertEqual(moved?.offsetHz, -200_000, "the channel keeps 146.52 MHz as an offset channel")
            XCTAssertFalse(ended.value, "the terminal's audio stream goes on through the move")

            let all = arrivals.value
            let baseline = Self.longestGap(all, from: baselineAt, window: .milliseconds(500))
            let move = Self.longestGap(all, from: movedAt, window: .milliseconds(1000))
            print("audio across a person's in-capture retune: longest gap \(baseline); across the automation's move: \(move)")
            XCTAssertGreaterThan(all.filter { $0 > movedAt }.count, 5, "audio frames keep coming after the move")
            XCTAssertLessThanOrEqual(move, baseline + .milliseconds(250), "the move's gap is no worse than an ordinary retune's")

            _ = try await c.automations.cancelAutomation(.with { $0.automationID = made.automationID }, metadata: testMetadata)
            var back: UInt64?
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                back = try await self.state(c).captures.first { $0.captureID == capture.captureID }?.centerHz
                if back == 146_520_000 { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(back, 146_520_000, "the capture goes back where the automation found it")
            reader.cancel()
            _ = await reader.value
        }
    }

    /// The terminal's channel too far from the range: the automation waits and says why, and
    /// nothing of the terminal's moves.
    func testWaitsWhenThePersonsChannelCannotFitBeside() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            let device = try await c.daemon.registry.attachVirtualDevice(RebindableDevice()).descriptor.id.string
            var cc = Leyline_V1_CreateCaptureRequest()
            cc.deviceID = device
            cc.centerHz = 146_520_000
            let capture = try await c.control.createCapture(cc, metadata: testMetadata)
            var cch = Leyline_V1_CreateChannelRequest()
            cch.captureID = capture.captureID
            cch.mode = .nfm
            _ = try await c.control.createChannel(cch, metadata: testMetadata)
            let made = try await c.automations.createAutomation(self.watch(462_550_000, 462_725_000, [Self.note("far.md")]),
                                                                metadata: testMetadata)
            let waiting = try await self.automation(c, made.automationID) { $0.radio.state == .waiting && $0.radio.detail != "starting" }
            XCTAssertTrue(waiting.radio.detail.hasPrefix("waiting for a radio: a terminal is listening on 146.520 MHz, and 462.550 MHz to 462.725 MHz and 146.520 MHz do not fit in one capture of rebindable"),
                          waiting.radio.detail)
            let centre = try await self.state(c).captures.first?.centerHz
            XCTAssertEqual(centre, 146_520_000)
        }
    }

    // MARK: A file radio

    /// A file radio with no capture, whose own centre already holds the range off the DC hole:
    /// the watch runs there rather than asking it to move, which it cannot.
    func testAFileRadioIsWatchedWhereItPlays() async throws {
        try await withDaemon(automationRadioTiming: radioTiming()) { c in
            guard FileManager.default.fileExists(atPath: fixturePath("band_keyed.cf32")) else { throw XCTSkip("fixture band_keyed.cf32 missing") }
            var attach = Leyline_V1_AttachFileDeviceRequest()
            attach.path = fixturePath("band_keyed.cf32")
            attach.loop = true
            _ = try await c.control.attachFileDevice(attach, metadata: testMetadata)
            // 10% of the span below 146.3 MHz is not 146.0 MHz, where the file was recorded.
            let made = try await c.automations.createAutomation(self.watch(146_300_000, 146_600_000, [Self.note("file.md")]),
                                                                metadata: testMetadata)
            let holding = try await self.automation(c, made.automationID) { $0.radio.state == .holding }
            XCTAssertEqual(holding.radio.detail, "watching 146.300 MHz to 146.600 MHz on band_keyed.cf32")
            let centre = try await self.state(c).captures.first { $0.captureID == holding.radio.captureID }?.centerHz
            XCTAssertEqual(centre, 146_000_000)
            let fired = try await self.automation(c, made.automationID) { $0.firings >= 1 }
            XCTAssertTrue(fired.lastResult.summary.contains("noted in file.md"), fired.lastResult.summary)
        }
    }
}
