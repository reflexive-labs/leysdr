// SPDX-License-Identifier: GPL-3.0-or-later

// A held monitor: the MONITOR job a carrier automation keeps on its range for as long as it is
// active (docs/plans/automation.md, AU-3; docs/dev/engine-internals.md, "Automations").
//
// It is a monitor that yields. A `ley monitor` holds its radio exclusively for the seconds it
// runs, as a sweep does; an automation lasts hours, so its monitor holds the radio by an IQ claim
// of JOB priority (`SessionCaptureAllocator.allocateWatch`) and a person's tune wins. The job then
// goes DEGRADED, "paused: the app tuned NESDR SMArt v5 to 146.520 MHz; …", keeps its claim, and
// every `retryAfter` asks the planner whether a job may retune the capture back (it may not while
// a person is at the controls: a channel of theirs the move would displace, a live audio sink, a
// write in the last minute). When it may, it does, and the monitor goes on. A capture that is
// destroyed under it, or a radio that cannot be had, is allocated again on the same schedule.
//
// A person listening inside the range does not make it wait when both fit one capture: the
// allocator moves the capture under their channel (`CapturePlanner.shareWatch`), at once for the
// first placement, which the person asked for by making the automation, and after the minute's
// back-off for a later one (a person who tuned the radio somewhere both still fit).
//
// The job publishes its detections on the telemetry plane as any monitor does, and hands each
// to the automation that holds it.

import EngineCore
import Foundation
import LeylineProto
import Logging

extension JobStore {
    /// What a held monitor tells the automation that holds it.
    enum HeldMonitorEvent: Sendable {
        /// On the range, on this capture and radio.
        case holding(captureID: CaptureID, detail: String)
        /// Not on the range, and why.
        case waiting(detail: String)
        case detection(Leyline_V1_Detection)
    }

    typealias HeldMonitorListener = @Sendable (HeldMonitorEvent) async -> Void

    /// How often a held monitor that is waiting tries again.
    static let heldMonitorRetry: Duration = .seconds(5)

    /// Starts the MONITOR job an automation holds, owned by the automation (`owner`), so no
    /// client's departure ends it. It ends when the automation cancels it.
    ///
    /// `forgetAfterMs` is the automation's hang: a carrier the monitor has not detected for that
    /// long is one the automation's fold has let go down, so the monitor forgets it too and the
    /// next transmission there is published with its own SNR and look counts (`MonitorFold`).
    func startHeldMonitor(range: ClosedRange<UInt64>, deviceID: String, owner: ClientContext,
                          retryAfter: Duration = JobStore.heldMonitorRetry,
                          forgetAfterMs: Int64 = Int64(CarrierFold.Rules.defaultHangMs),
                          listener: @escaping HeldMonitorListener) async -> JobID
    {
        let id = JobID()
        var config = Leyline_V1_MonitorConfig()
        config.range.minHz = range.lowerBound
        config.range.maxHz = range.upperBound
        config.deviceID = deviceID
        var job = Leyline_V1_Job()
        job.jobID = id.string
        job.state = .running
        job.createdAtNs = WallClock.nowNs()
        job.createdBy = owner.proto
        job.config = .monitor(config)
        job.statusDetail = "starting"
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runHeldMonitor(id, range: range, deviceID: deviceID, retryAfter: retryAfter,
                                      forgetAfterMs: forgetAfterMs, listener: listener)
        }
        entries[id] = Entry(proto: job, scan: nil, task: task, ownerClientID: owner.id)
        order.append(id)
        trim()
        await store.publishJob(job)
        return id
    }

    /// Moves a live job between RUNNING and DEGRADED with a detail, as a record job's runner does.
    private func setLiveState(_ id: JobID, _ state: Leyline_V1_JobState, _ detail: String) async {
        guard var e = entries[id], Self.isLive(e.proto.state) else { return }
        guard e.proto.state != state || e.proto.statusDetail != detail else { return }
        e.proto.state = state
        e.proto.statusDetail = detail
        entries[id] = e
        await store.publishJob(e.proto)
    }

    private func runHeldMonitor(_ id: JobID, range: ClosedRange<UInt64>, deviceID: String, retryAfter: Duration,
                                forgetAfterMs: Int64, listener: @escaping HeldMonitorListener) async
    {
        let wanted = deviceID.isEmpty ? nil : DeviceID(string: deviceID)
        let band = "\(fmtMHz(range.lowerBound)) to \(fmtMHz(range.upperBound))"
        var heard = 0
        // The first placement is the one the person asked for by making the automation.
        var asked = true
        allocating: while !Task.isCancelled, jobIsLive(id) {
            var lease: SessionCaptureLease
            var centre: UInt64
            // What the watch shares the radio with and what it moved for it, while that holds.
            var sharing: String?
            let placement = await allocator.allocateWatch(range: range, deviceID: wanted, job: id, asked: asked)
            asked = false
            switch placement {
            case .declined(_, let reason):
                let detail = "waiting for a radio: \(reason); tries again every \(Self.seconds(retryAfter))"
                await setLiveState(id, .degraded, detail)
                await listener(.waiting(detail: detail))
                try? await Task.sleep(for: retryAfter)
                continue
            case .shared(let l, let c):
                lease = l
                centre = c
            case .moved(let l, let c, let words):
                lease = l
                centre = c
                sharing = words
            case .placed(let l):
                lease = l
                let here = await l.centerHz
                if SessionCaptureAllocator.watchable(range, centerHz: here, sampleRate: l.sampleRateHz) {
                    // Already off the DC hole where the radio is (a file radio, which cannot move,
                    // plays where it was recorded): nothing to tune.
                    centre = here
                } else {
                    // Off the DC hole, as `ley monitor` places a band: 10% of the span below its bottom.
                    let wantCentre = Double(range.lowerBound) - 0.10 * Double(l.sampleRateHz)
                    centre = wantCentre > 0 ? UInt64(wantCentre.rounded()) : 0
                }
                guard centre > 0, SessionCaptureAllocator.watchable(range, centerHz: centre, sampleRate: l.sampleRateHz) else {
                    await lease.release()
                    let why = Self.tooWide(range, sampleRate: l.sampleRateHz)
                    await listener(.waiting(detail: "stopped: " + why))
                    await finish(id, state: .failed, detail: why, code: EngineError.Code.invalidArgument)
                    return
                }
                if await lease.centerHz != centre {
                    do {
                        try await lease.retune(centerHz: centre)
                    } catch {
                        await lease.release()
                        let e = (error as? EngineError) ?? EngineError.deviceIO("\(error)", target: "")
                        let detail = "waiting for a radio: could not tune \(fmtMHz(centre)): \(e.message); tries again every \(Self.seconds(retryAfter))"
                        await setLiveState(id, .degraded, detail)
                        await listener(.waiting(detail: detail))
                        try? await Task.sleep(for: retryAfter)
                        continue
                    }
                }
            }
            guard !Task.isCancelled, jobIsLive(id) else {
                await lease.release()
                break
            }
            // Watch until the capture moves away, goes, or the automation lets go.
            held: while !Task.isCancelled {
                let model = await store.deviceDescriptor(for: lease.captureID)?.model ?? "the radio"
                let detail = "watching \(band) on \(model)" + (sharing.map { ", " + $0 } ?? "")
                await setLiveState(id, .running, detail)
                await listener(.holding(captureID: lease.captureID, detail: detail))
                let rate = await lease.engineSnapshot.sampleRate
                let runner = runWatch(lease: lease, range: range, centerHz: centre, forgetAfterMs: forgetAfterMs,
                                      listener: listener)
                let ended = await watchUntilMoved(lease, centerHz: centre, sampleRate: rate)
                runner.cancel()
                heard += await runner.value
                switch ended {
                case .cancelled:
                    break held
                case .gone:
                    await lease.release()
                    let detail = "waiting for a radio: the capture it was watching on is gone; tries again every \(Self.seconds(retryAfter))"
                    await setLiveState(id, .degraded, detail)
                    await listener(.waiting(detail: detail))
                    try? await Task.sleep(for: retryAfter)
                    continue allocating
                case .moved(let snap):
                    // Still analysable where it went (a person moved a shared capture a little):
                    // the watch follows it.
                    if SessionCaptureAllocator.watchable(range, centerHz: snap.centerHz, sampleRate: snap.sampleRate) {
                        centre = snap.centerHz
                        sharing = nil
                        continue held
                    }
                    switch await waitToReturn(id, lease: lease, range: range, centerHz: centre, retryAfter: retryAfter, listener: listener) {
                    case .back:
                        sharing = nil
                    case .shared(let l, let c, let words):
                        lease = l
                        centre = c
                        sharing = words
                    case .stop:
                        break held
                    }
                }
            }
            await lease.release()
            if Task.isCancelled || !jobIsLive(id) { break }
        }
        let noun = heard == 1 ? "detection" : "detections"
        await finish(id, state: .cancelled, detail: "stopped; \(heard) \(noun) heard")
    }

    private enum WatchEnd {
        case cancelled
        case gone
        case moved(CaptureSnapshot)
    }

    /// The monitor's detector on the lease, until it is cancelled: each detection goes on the
    /// telemetry plane and to the listener. Its value is how many detections it published.
    private func runWatch(lease: SessionCaptureLease, range: ClosedRange<UInt64>, centerHz: UInt64,
                          forgetAfterMs: Int64, listener: @escaping HeldMonitorListener) -> Task<Int, Never>
    {
        let captureID = lease.captureID
        return Task { [weak self] in
            let hopAt = await lease.sampleIndex
            let result = await MonitorRunner.run(lease: lease, believe: range, centerHz: centerHz, hopAt: hopAt, durationMs: 0,
                                                 forgetAfterMs: forgetAfterMs,
                                                 onHit: { hit in
                                                     guard let self else { return }
                                                     await self.detected(hit, captureID: captureID)
                                                     await listener(.detection(await self.proto(hit, captureID: captureID)))
                                                 })
            return result.hits.count + result.forgotten
        }
    }

    /// Polls the capture twice a second until it is retuned, its rate changes, it is destroyed,
    /// or the task is cancelled.
    private func watchUntilMoved(_ lease: SessionCaptureLease, centerHz: UInt64, sampleRate: UInt64) async -> WatchEnd {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard await store.captureEngine(lease.captureID) != nil else { return .gone }
            let snap = await lease.engineSnapshot
            if snap.centerHz != centerHz || snap.sampleRate != sampleRate { return .moved(snap) }
        }
        return .cancelled
    }

    private enum Resumed {
        /// On `centerHz` again.
        case back
        /// Moved under the person's channel to share it (`SessionCaptureAllocator.shareAgain`),
        /// with a new lease on the same claim.
        case shared(SessionCaptureLease, centerHz: UInt64, sharing: String)
        /// Cancelled, or the capture went (the caller allocates again).
        case stop
    }

    /// Displaced: says who moved the radio, keeps the claim, and every `retryAfter` retunes the
    /// capture back once the planner lets a job do so, or finds it back already; failing that,
    /// moves it where both the person's channels and the range fit, once nobody has tuned it for a
    /// minute (`shareAgain`).
    private func waitToReturn(_ id: JobID, lease: SessionCaptureLease, range: ClosedRange<UInt64>, centerHz: UInt64,
                              retryAfter: Duration, listener: @escaping HeldMonitorListener) async -> Resumed
    {
        // The move is named once it is published; a moment later at most.
        var who = await store.whoMoved(lease.captureID)
        if who == nil {
            try? await Task.sleep(nanoseconds: 200_000_000)
            who = await store.whoMoved(lease.captureID)
        }
        let paused = "paused: \(who ?? "the radio was moved"); goes back to \(fmtMHz(centerHz)) once nobody is using the radio"
        await setLiveState(id, .degraded, paused)
        await listener(.waiting(detail: paused))
        while !Task.isCancelled, jobIsLive(id) {
            try? await Task.sleep(for: retryAfter)
            guard !Task.isCancelled else { return .stop }
            guard await store.captureEngine(lease.captureID) != nil else { return .stop }
            let snap = await lease.engineSnapshot
            if snap.centerHz == centerHz { return .back }
            let state = await store.snapshot(scope: .daemon)
            let plan = CapturePlanner.plan(.retune(captureID: lease.captureID.string, centerHz: centerHz, sampleRateHz: 0,
                                                   by: ClientContext.job(id).proto, priority: .priorityJob, takeOver: false),
                                           state: state)
            switch plan {
            case .retune, .share:
                do {
                    try await lease.retune(centerHz: centerHz)
                    log.info("\(id.string): the radio is free again; back on \(fmtMHz(centerHz))")
                    return .back
                } catch {
                    log.info("\(id.string): could not tune back to \(fmtMHz(centerHz)): \(error)")
                }
            case .decline(_, var reason, _):
                switch await allocator.shareAgain(lease, range: range, job: id) {
                case .moved(let l, let c, let words)?:
                    return .shared(l, centerHz: c, sharing: words)
                case .declined(_, let why)?:
                    // Why sharing where the person is now will not do says more than why going back will not.
                    reason = why
                default:
                    break
                }
                let detail = "paused: \(who ?? "the radio was moved"); goes back to \(fmtMHz(centerHz)) once nobody is using the radio (now: \(reason))"
                await setLiveState(id, .degraded, detail)
                await listener(.waiting(detail: detail))
            case .create:
                break
            }
        }
        return .stop
    }

    static func tooWide(_ range: ClosedRange<UInt64>, sampleRate: UInt64) -> String {
        let width = range.upperBound - range.lowerBound
        let mhz = String(format: "%.3f MHz", Double(width) / 1e6)
        return "band \(mhz) wide is too wide to watch in one capture of \(String(format: "%.1f", Double(sampleRate) / 1e6)) MSPS; use ley scan, which sweeps"
    }

    private static func seconds(_ d: Duration) -> String {
        let s = d.components.seconds
        return s >= 1 ? "\(s) s" : "\(d.components.attoseconds / 1_000_000_000_000_000) ms"
    }
}
