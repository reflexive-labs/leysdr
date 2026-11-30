// SPDX-License-Identifier: GPL-3.0-or-later

// The carrier fold: the detections of one monitor turned into carriers with an up and a down edge
// (docs/plans/automation.md, AU-3; docs/dev/engine-internals.md, "Automations").
//
// It is `ley monitor`'s fold (go/internal/cli/monitor.go, `nearestCarrier` and
// `filterMonitorCarriers`) made to run as the detections arrive rather than once at the end:
//
// - A detection joins the nearest carrier the fold holds within scan's merge tolerance,
//   `max(5 kHz, the narrower bandwidth / 2)`, and the carrier keeps the strongest reading's centre
//   and width, its peak SNR and the largest look counts; otherwise it starts a carrier.
// - A carrier goes up the first time it passes the three filters: its peak SNR has reached the
//   minimum, it has been seen for the minimum hold, and it is not the skirt of a carrier the fold
//   holds that passes the first two and is `skirtDB` stronger within a skirt's reach
//   (`max(its bandwidth, 30 kHz)`). A carrier centred in an excluded range never goes up, but it
//   still takes its detections and can still own a skirt.
// - A carrier goes down when nothing has joined it for the hang, and is forgotten; the next
//   detection there starts a new carrier, which has an up edge of its own.
//
// `ley monitor` applies the skirt test once, over the whole watch, so a weak carrier that came up
// before the strong one beside it is hidden by the CLI and was already up here. Everything else
// gives the same carriers: `CarrierFoldTests` folds a recorded detection sequence with no hang and
// compares the carriers that went up with what the Go fold prints for the same file
// (`fixtures/detections/`).
//
// Pure: times are whatever the caller passes, nanoseconds on one clock.

import Foundation
import LeylineProto

struct CarrierFold: Sendable {
    /// The filters and the hang.
    struct Rules: Sendable, Equatable {
        var minSNRDB: Double = 8
        var minHoldNs: Int64 = 0
        var hangNs: Int64 = 2_000_000_000
        var skirtDB: Double = 25
        var exclude: [ClosedRange<UInt64>] = []

        static let defaultMinSNRDB = 8.0
        static let defaultHangMs: UInt32 = 2000

        init(minSNRDB: Double = 8, minHoldNs: Int64 = 0, hangNs: Int64 = 2_000_000_000, skirtDB: Double = 25,
             exclude: [ClosedRange<UInt64>] = [])
        {
            self.minSNRDB = minSNRDB
            self.minHoldNs = minHoldNs
            self.hangNs = hangNs
            self.skirtDB = skirtDB
            self.exclude = exclude
        }

        /// A carrier trigger's rules, its zeros taken as the defaults.
        init(_ trigger: Leyline_V1_CarrierTrigger) {
            minSNRDB = trigger.minSnrDb == 0 ? Self.defaultMinSNRDB : trigger.minSnrDb
            minHoldNs = Int64(trigger.minHoldMs) * 1_000_000
            hangNs = Int64(trigger.hangMs == 0 ? Self.defaultHangMs : trigger.hangMs) * 1_000_000
            exclude = trigger.exclude.filter { $0.maxHz >= $0.minHz }.map { $0.minHz ... $0.maxHz }
        }
    }

    /// One detection, as the monitor publishes it.
    struct Sighting: Sendable, Equatable {
        var centerHz: UInt64
        var bandwidthHz: UInt32
        var snrDB: Double
        var looks: UInt32 = 0
        var looksPossible: UInt32 = 0

        init(centerHz: UInt64, bandwidthHz: UInt32, snrDB: Double, looks: UInt32 = 0, looksPossible: UInt32 = 0) {
            self.centerHz = centerHz
            self.bandwidthHz = bandwidthHz
            self.snrDB = snrDB
            self.looks = looks
            self.looksPossible = looksPossible
        }

        init(_ d: Leyline_V1_Detection) {
            self.init(centerHz: d.centerHz, bandwidthHz: d.bandwidthHz, snrDB: d.snrDb, looks: d.looks,
                      looksPossible: d.looksPossible)
        }
    }

    struct Carrier: Sendable, Equatable {
        /// Which carrier, unique for the fold's life: a carrier that goes down and comes back is a
        /// new one.
        var id: Int
        var centerHz: UInt64
        var bandwidthHz: UInt32
        var peakSNRDB: Double
        var firstNs: Int64
        var lastNs: Int64
        var looks: UInt32
        var looksPossible: UInt32
        var up = false

        /// ley monitor's ON AIR: looks over looks_possible, 0 with no look counts.
        var onAir: Double { looksPossible == 0 ? 0 : Double(looks) / Double(looksPossible) }
        var heldNs: Int64 { lastNs - firstNs }
    }

    enum Edge: Sendable, Equatable {
        case up
        case down
    }

    struct Change: Sendable, Equatable {
        var edge: Edge
        var carrier: Carrier
    }

    let rules: Rules
    /// Every carrier the fold holds, up or not yet, in the order each first appeared.
    private(set) var carriers: [Carrier] = []
    private var nextID = 1

    init(rules: Rules) {
        self.rules = rules
    }

    /// The carriers that are up.
    var up: [Carrier] { carriers.filter(\.up) }

    /// Takes one detection at `ns`: the edges it makes, none or one up.
    mutating func add(_ s: Sighting, at ns: Int64) -> [Change] {
        let index: Int
        if let i = nearest(s) {
            var c = carriers[i]
            c.lastNs = max(c.lastNs, ns)
            if s.snrDB > c.peakSNRDB {
                c.peakSNRDB = s.snrDB
                c.centerHz = s.centerHz
                c.bandwidthHz = s.bandwidthHz
            }
            c.looks = max(c.looks, s.looks)
            c.looksPossible = max(c.looksPossible, s.looksPossible)
            carriers[i] = c
            index = i
        } else {
            carriers.append(Carrier(id: nextID, centerHz: s.centerHz, bandwidthHz: s.bandwidthHz, peakSNRDB: s.snrDB,
                                    firstNs: ns, lastNs: ns, looks: s.looks, looksPossible: s.looksPossible))
            nextID += 1
            index = carriers.count - 1
        }
        guard !carriers[index].up, goesUp(carriers[index]) else { return [] }
        carriers[index].up = true
        return [Change(edge: .up, carrier: carriers[index])]
    }

    /// The carriers nothing has joined for the hang, as of `ns`: each that was up goes down, and
    /// every one of them is forgotten.
    mutating func expire(at ns: Int64) -> [Change] {
        var changes: [Change] = []
        carriers.removeAll { c in
            guard ns - c.lastNs >= rules.hangNs else { return false }
            if c.up { changes.append(Change(edge: .down, carrier: c)) }
            return true
        }
        return changes
    }

    /// Ends the fold: every carrier up goes down, as when the monitor stops.
    mutating func drain() -> [Change] {
        let changes = carriers.filter(\.up).map { Change(edge: .down, carrier: $0) }
        carriers.removeAll()
        return changes
    }

    // MARK: The rules

    /// The nearest carrier within the merge tolerance; the earlier on a tie (`nearestCarrier`).
    private func nearest(_ s: Sighting) -> Int? {
        var best: Int?
        var bestDiff: UInt64 = 0
        for (i, c) in carriers.enumerated() {
            let diff = Self.absDiff(c.centerHz, s.centerHz)
            if diff <= Self.mergeTolerance(c.bandwidthHz, s.bandwidthHz), best == nil || diff < bestDiff {
                best = i
                bestDiff = diff
            }
        }
        return best
    }

    /// The two absolute filters (`filterMonitorCarriers`); a rule set to 0 or less is off.
    private func clears(_ c: Carrier) -> Bool {
        if rules.minSNRDB > 0, c.peakSNRDB < rules.minSNRDB { return false }
        if rules.minHoldNs > 0, c.heldNs < rules.minHoldNs { return false }
        return true
    }

    private func goesUp(_ c: Carrier) -> Bool {
        guard clears(c), !rules.exclude.contains(where: { $0.contains(c.centerHz) }) else { return false }
        guard rules.skirtDB > 0 else { return true }
        // `isSkirtOf`, against the carriers that clear the filters now.
        return !carriers.contains { a in
            a.id != c.id && clears(a) && a.peakSNRDB - c.peakSNRDB >= rules.skirtDB
                && Self.absDiff(a.centerHz, c.centerHz) <= Self.skirtSpanHz(a.bandwidthHz)
        }
    }

    /// Scan's rule: within the narrower one's half-width, or 5 kHz for anything narrow.
    static func mergeTolerance(_ a: UInt32, _ b: UInt32) -> UInt64 {
        max(5_000, UInt64(min(a, b)) / 2)
    }

    /// How far an adjacent-channel skirt reaches from its carrier: its width, at least one channel over.
    static func skirtSpanHz(_ bw: UInt32) -> UInt64 {
        max(UInt64(bw), 30_000)
    }

    private static func absDiff(_ a: UInt64, _ b: UInt64) -> UInt64 { a > b ? a - b : b - a }
}
