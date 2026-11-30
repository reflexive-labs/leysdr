// SPDX-License-Identifier: GPL-3.0-or-later

// Sharing a capture with a held watch (docs/dev/engine-internals.md, "Automations", "The radio
// side"; docs/plans/automation.md, "Left after this"). A carrier automation's monitor analyses its
// range on one side of the capture's centre, off the DC hole, and a person's tune centres the
// capture on their channel, so a range around that channel is not watchable as the capture is.
// When both fit one capture, the capture can move under the person's channel instead: the channel
// keeps its absolute frequency and becomes an offset channel, as on any in-capture retune, and the
// watch clears the DC hole. `shareWatch` says whether that is possible, and where to; the
// allocator carries it out.

import EngineCore
import Foundation
import LeylineProto

extension CapturePlanner {
    /// What sharing `capture` with a held watch would take.
    enum WatchShare: Sendable, Equatable {
        /// The range is watchable at the capture's tuning: nothing moves.
        case asIs
        /// Moving the capture here keeps every claim on it satisfied and makes the range
        /// watchable. `sampleRateHz` is the capture's own unless only a faster rate fits both.
        case move(centerHz: UInt64, sampleRateHz: UInt64)
        /// It cannot be shared, with why, its stable code and the claims in the way.
        case cannot(reason: String, code: String, blocking: [Leyline_V1_Claim])
    }

    /// The fastest rate a share may raise an RTL-SDR to: its default. Above it a dongle drops
    /// samples over USB (`defaultRate`).
    static let rtlShareRateCap: UInt64 = SessionStore.defaultSampleRate

    /// Whether, and how, a held watch of `range` can share `cap` with the claims already on it.
    /// `holder` is the watch's own job, whose claims never count. `asked` is the watch's first
    /// placement, which the person asked for by making the automation: a write in the last minute
    /// does not stop that one, and does stop every later move, as a job's retune is stopped
    /// (`refusal`).
    ///
    /// A move keeps every channel the capture carries inside `SweepPlan.edgeFraction` of the rate
    /// either side of the new centre (the flat part of the passband), and is refused outright by a
    /// sweep, a file radio, a recording on the capture (a move would glitch it, and an IQ one would
    /// start a new part), and any other IQ reader, which reads the band at the centre it was handed.
    /// The centre is the nearest to where the capture is now, at its own rate first; a faster rate
    /// the radio offers is tried only when none fits.
    static func shareWatch(range: ClosedRange<UInt64>, capture cap: Leyline_V1_Capture, holder: String,
                           state: Leyline_V1_GetStateResponse, nowNs: Int64 = WallClock.realNowNs(),
                           asked: Bool) -> WatchShare
    {
        guard let device = state.devices.first(where: { $0.deviceID == cap.deviceID }) else {
            let e = EngineError.captureNotFound(cap.captureID)
            return .cannot(reason: e.message, code: e.code, blocking: [])
        }
        if isSwept(cap), case .pass(let why, let code, let blocking) = sweeping(cap, device: device, state: state) {
            return .cannot(reason: why, code: code ?? EngineError.Code.deviceBusy, blocking: blocking)
        }
        if cap.sampleRate > 0, SessionCaptureAllocator.watchable(range, centerHz: cap.centerHz, sampleRate: cap.sampleRate) {
            return .asIs
        }
        let band = "\(fmt(range.lowerBound)) to \(fmt(range.upperBound))"
        if device.driver == FilePlaybackDevice.driverName {
            return .cannot(reason: "\(device.model) plays a recording made at \(fmt(cap.centerHz)) and cannot move, and a watch there cannot see \(band)",
                           code: EngineError.Code.noDevice, blocking: [])
        }
        let others = cap.claims.filter { $0.holder.clientID != holder }
        // A recording on the capture, whatever it reads: a move would glitch it.
        if let rec = others.first(where: { c in isRecording(c, state) }) {
            let what = rec.kind == .claimIq ? "an IQ recording" : "a recording"
            return .cannot(reason: "\(what) is running on this radio (\(rec.holder.clientID)), and moving the radio's centre to fit \(band) beside it would glitch it",
                           code: EngineError.Code.deviceBusy, blocking: [rec])
        }
        if let reader = others.first(where: { $0.kind == .claimIq && needsTuning($0) }) {
            let job = state.jobs.first { $0.jobID == reader.holder.clientID }
            let what = if case .decode(let d)? = job?.config { "decode \(d.decoder)" } else { reader.holder.clientID }
            return .cannot(reason: "another job is reading this radio (\(what)), and moving the radio's centre would move the band it reads",
                           code: EngineError.Code.deviceBusy, blocking: [reader])
        }
        // Everything that must stay inside the span, and the rates that leave it alone.
        let covers: [(Leyline_V1_Claim, Leyline_V1_Span)] = others.compactMap { c in
            if case .covers(let s)? = c.need { return (c, s) }
            return nil
        }
        let fixedRate = others.contains { $0.sampleRateHz != 0 }
        var rates = [cap.sampleRate]
        if !fixedRate {
            let ceiling = device.driver == "rtlsdr" || device.driver == "rtltcp" ? max(cap.sampleRate, rtlShareRateCap) : UInt64.max
            rates += device.sampleRates.filter { $0 > cap.sampleRate && $0 <= ceiling }.sorted()
        }
        var found: (centre: UInt64, rate: UInt64)?
        for rate in rates where rate > 0 {
            if let centre = shareCentre(range, covers: covers.map(\.1), near: cap.centerHz, rate: rate, device: device) {
                found = (centre, rate)
                break
            }
        }
        guard let found else {
            let fastest = rates.max() ?? cap.sampleRate
            let msps = String(format: "%.1f", Double(fastest) / 1e6)
            if let (claim, need) = covers.first(where: { $0.0.kind == .claimChannel }) ?? covers.first {
                return .cannot(reason: "\(who(claim.holder)) is listening on \(fmt(need.frequencyHz)), and \(band) and \(fmt(need.frequencyHz)) do not fit in one capture of \(device.model) at up to \(msps) MSPS",
                               code: EngineError.Code.deviceBusy, blocking: covers.map(\.0))
            }
            return .cannot(reason: "\(device.model) cannot tune where a watch sees \(band) at up to \(msps) MSPS",
                           code: EngineError.Code.noDevice, blocking: [])
        }
        if !asked {
            // A person at the controls takes the capture as it is, as they do for any job's retune.
            let presence = cap.claims.filter { $0.kind == .claimListen }
            let now = UInt64(max(0, nowNs))
            let last = UInt64(max(0, cap.activity.lastInteractiveWriteNs))
            if !presence.isEmpty, last > 0, now > last, now - last < dontDisturbNs {
                return .cannot(reason: "both fit once the radio's centre moves to \(fmt(found.centre)), which it does once nobody has tuned the radio for a minute (the last was \(Int((now - last) / 1_000_000_000)) s ago)",
                               code: EngineError.Code.deviceBusy, blocking: presence)
            }
        }
        return .move(centerHz: found.centre, sampleRateHz: found.rate)
    }

    /// The people's and jobs' channels a held watch shares a capture with, in words: "the app's
    /// channel on 462.625 MHz", joined with "and". Empty when there are none.
    static func sharers(_ cap: Leyline_V1_Capture, holder: String) -> String {
        var names: [String] = []
        for c in cap.claims where c.kind == .claimChannel && c.holder.clientID != holder {
            guard case .covers(let s)? = c.need else { continue }
            let name = "\(who(c.holder))'s channel on \(fmt(s.frequencyHz))"
            if !names.contains(name) { names.append(name) }
        }
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    /// Whether a claim is a recording's: held by a record job.
    private static func isRecording(_ c: Leyline_V1_Claim, _ state: Leyline_V1_GetStateResponse) -> Bool {
        guard c.holder.kind == "job" || c.holder.clientID.hasPrefix("job_") else { return false }
        if case .record? = state.jobs.first(where: { $0.jobID == c.holder.clientID })?.config { return true }
        return false
    }

    /// The centre nearest `near` at `rate` that the device tunes, that puts the range on one side
    /// of it off the DC hole and inside the analysed edge, and that keeps every `covers` need
    /// inside `edgeFraction` of the rate. On a 1 kHz grid; nil when there is none.
    static func shareCentre(_ range: ClosedRange<UInt64>, covers: [Leyline_V1_Span], near: UInt64,
                            rate: UInt64, device: Leyline_V1_DeviceDescriptor) -> UInt64?
    {
        let fs = Double(rate)
        let nearHz = SweepPlan.guardFraction * fs
        let farHz = SweepPlan.edgeFraction * fs
        let lo = Double(range.lowerBound)
        let hi = Double(range.upperBound)
        // The range above the centre, or below it.
        var windows: [ClosedRange<Double>] = []
        if hi - farHz <= lo - nearHz { windows.append((hi - farHz) ... (lo - nearHz)) }
        if hi + nearHz <= lo + farHz { windows.append((hi + nearHz) ... (lo + farHz)) }
        for need in covers {
            let reach = farHz - Double(need.bandwidthHz) / 2
            guard reach >= 0 else { return nil }
            let f = Double(need.frequencyHz)
            windows = windows.compactMap { clamp($0, to: (f - reach) ... (f + reach)) }
        }
        let tunable: [ClosedRange<Double>] = device.tuningRanges.isEmpty
            ? [0 ... Double(UInt64.max)]
            : device.tuningRanges.map { Double($0.minHz) ... Double(max($0.minHz, $0.maxHz)) }
        var best: UInt64?
        var bestDistance = Double.infinity
        for w in windows {
            for t in tunable {
                guard let both = clamp(w, to: t) else { continue }
                // Inward to whole kHz, so the centre is a tuner's step and still inside.
                // A part in a million either way, so a bound the fractions put on a whole kHz in
                // decimal is not pushed past it by binary rounding.
                let low = (both.lowerBound / 1000 - 1e-6).rounded(.up) * 1000
                let high = (both.upperBound / 1000 + 1e-6).rounded(.down) * 1000
                guard low <= high, low > 0 else { continue }
                let c = min(max(Double(near), low), high)
                let d = abs(c - Double(near))
                if d < bestDistance {
                    bestDistance = d
                    best = UInt64(c)
                }
            }
        }
        return best
    }

    private static func clamp(_ a: ClosedRange<Double>, to b: ClosedRange<Double>) -> ClosedRange<Double>? {
        let lo = max(a.lowerBound, b.lowerBound)
        let hi = min(a.upperBound, b.upperBound)
        return lo <= hi ? lo ... hi : nil
    }
}
