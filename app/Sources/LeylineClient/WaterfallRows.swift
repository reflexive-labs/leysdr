// SPDX-License-Identifier: Apache-2.0

// What the waterfall keeps about each row besides its levels, so history never changes under the
// person looking at it (docs/dev/app.md, "Palette and type", the owner's complaint of 2026-11-29).
// Two rules:
//
// - A row is drawn at the frequency it was captured at. Each row keeps the centre, span and
//   tuning generation its frame carried (`Frame.center_hz`, `span_hz`, `tuning_generation`), and
//   the renderer projects every row by its own geometry (`RowProjection`): after the capture's
//   centre or rate moves, the rows before stay where they were on the frequency axis and the
//   pixels a row does not reach are the ground. The rows just after a move are drawn as a gap:
//   a radio delivers samples taken at the old centre for a while after the new one is set (218 ms
//   on an RTL-SDR at 2.4 MSPS, `docs/design/scan.md`, "Settling"), and the daemon labels them with
//   the new one.
// - A row keeps the level terms it was drawn with. Each row belongs to a level epoch
//   (`LevelEpochs`), and the floor its colour is measured from is the epoch's: taken over the
//   epoch's first second, then frozen, so a transmission, a mode, a bandwidth or a squelch change
//   recolours nothing already drawn. An epoch starts at a move of the capture's centre or rate, a
//   gain change and View ▸ Re-level Waterfall.
//
// Here rather than in the app so the rules run in the Linux tests; the app's `WaterfallBuffer`
// keeps one of these beside its ring of levels, slot for slot.

import Foundation

/// Where a row was captured: the frame's tuning, and the capture it came from.
public struct RowGeometry: Sendable, Equatable {
    public var captureID: String
    public var centerHz: UInt64
    public var spanHz: UInt64
    /// The capture's tuning generation when the frame was made: a change between two rows is a
    /// retune even when the centre came back.
    public var generation: UInt64

    public init(captureID: String, centerHz: UInt64, spanHz: UInt64, generation: UInt64) {
        self.captureID = captureID
        self.centerHz = centerHz
        self.spanHz = spanHz
        self.generation = generation
    }

    /// The row's low edge in Hz; negative for a span that reaches below 0 Hz.
    public var loHz: Double { Double(centerHz) - Double(spanHz) / 2 }

    /// Whether `other` is the same band of the same capture, tuned the same way since.
    func sameTuning(_ other: RowGeometry) -> Bool {
        captureID == other.captureID && centerHz == other.centerHz && spanHz == other.spanHz
            && generation == other.generation
    }
}

/// How a row's bins land on the view's pixels: `bin = offset + scale × x`, x the position across
/// the view, 0 at its left edge and 1 at its right. The shader does the same sum per pixel from
/// the two numbers, so this is the reference the tests check it by.
public enum RowProjection {
    public struct Map: Sendable, Equatable {
        public var offset: Double
        public var scale: Double
    }

    /// The map of a row captured over `row` shown in a view of `view`, or nil when either is
    /// empty, so the row draws as a gap.
    public static func map(row: RowGeometry, view: ClosedRange<UInt64>, bins: Int) -> Map? {
        guard row.spanHz > 0, bins > 0, view.upperBound > view.lowerBound else { return nil }
        let perHz = Double(bins) / Double(row.spanHz)
        return Map(
            offset: (Double(view.lowerBound) - row.loHz) * perHz,
            scale: Double(view.upperBound - view.lowerBound) * perHz)
    }

    /// The bins under pixel column `x` of a view `width` pixels wide, the loudest of which
    /// colours the pixel; nil where the row does not reach, which draws the ground. As in the
    /// shader, the column takes every bin from the one at its left edge to the one at its right.
    public static func bins(column x: Int, width: Int, map: Map, bins: Int) -> ClosedRange<Int>? {
        guard width > 0, bins > 0 else { return nil }
        let b0f = map.offset + map.scale * Double(x) / Double(width)
        let b1f = map.offset + map.scale * Double(x + 1) / Double(width)
        guard b1f > 0, b0f < Double(bins) else { return nil }
        let b0 = Int(max(b0f, 0).rounded(.down))
        let b1 = max(b0, min(Int(b1f.rounded(.down)), bins - 1))
        return b0...b1
    }
}

/// The floors the waterfall's rows are coloured from, one per level epoch. An epoch starts
/// (`begin`, or `request` for the next row) at a move of the capture, a gain change or a
/// re-level; its floor is the median of its rows' medians over its first `settleSeconds`,
/// rounded to 1 dB, and is then frozen. Until it settles the epoch's rows are drawn with the
/// floor the epoch before ended on, so an epoch's start never flashes, and the first epoch, which
/// has none before it, with the median of the medians folded so far. The rows are the waterfall's
/// own (`ROW_MAX`), so the upward bias of a maximum over looks is in the floor as in the rows and
/// cancels (`docs/design/signal-views.md`, "The snapshot problem").
public struct LevelEpochs: Sendable, Equatable {
    public enum Reason: String, Sendable {
        /// The feed's first rows.
        case first
        /// The capture's centre moved, or its tuning generation did.
        case retune
        /// The capture's sample rate changed.
        case rate
        /// The rows are another capture's.
        case capture
        /// A gain stage changed.
        case gain
        /// View ▸ Re-level Waterfall.
        case relevel
    }

    public struct Epoch: Sendable, Equatable {
        public let id: Int
        public let reason: Reason
        /// The settled floor in dBFS; nil while the epoch is still measuring.
        public fileprivate(set) var settledDB: Float?
        /// The floor the epoch before ended on, drawn until this one settles.
        public let provisionalDB: Float?
        fileprivate var medians: [Float] = []
        fileprivate var firstSample: UInt64?
        public var settled: Bool { settledDB != nil }
    }

    /// How long an epoch measures before its floor is frozen, on the capture's clock.
    public static let settleSeconds: Double = 1
    /// The fewest rows a floor is taken from, whatever the clock says.
    public static let settleRows = 10
    /// Rows a floor is taken from when the capture's rate is unknown: a second at 30 rows a second.
    public static let settleRowsWithoutRate = 30

    /// The epochs a held row may still name, oldest first.
    public private(set) var epochs: [Epoch] = []
    /// Epochs begun since the feed started.
    public private(set) var begun = 0
    private var pending: Reason?

    public init() {}

    /// The newest epoch, the one new rows join; nil before the first row.
    public var current: Epoch? { epochs.last }

    /// A new epoch for the next row, which `fold` begins: a gain change and a re-level are known
    /// on the main actor before the row they apply to has a sample index.
    public mutating func request(_ reason: Reason) {
        pending = reason
    }

    /// Begins an epoch now; a request waiting for the next row is taken up by it.
    public mutating func begin(_ reason: Reason) {
        pending = nil
        let provisional = current.map(floorDB(of:))
        epochs.append(
            Epoch(id: begun, reason: reason, settledDB: nil, provisionalDB: provisional))
        begun += 1
    }

    /// Folds one row into the newest epoch and returns that epoch's id, beginning the first epoch
    /// or a requested one. A nil median (a row drawn as a gap) joins the epoch without measuring.
    /// `sampleRate` is the row's span, its capture's rate.
    @discardableResult
    public mutating func fold(medianDB: Float?, atSample sampleIndex: UInt64, sampleRate: UInt64)
        -> Int
    {
        if let reason = pending ?? (epochs.isEmpty ? .first : nil) { begin(reason) }
        let i = epochs.count - 1
        guard epochs[i].settledDB == nil, let m = medianDB, m.isFinite else { return epochs[i].id }
        // A row from before the first (a restarted timeline) starts the clock again.
        if (epochs[i].firstSample.map { $0 > sampleIndex }) ?? true {
            epochs[i].firstSample = sampleIndex
        }
        epochs[i].medians.append(m)
        let rows = epochs[i].medians.count
        let elapsed = sampleIndex - (epochs[i].firstSample ?? sampleIndex)
        let due =
            sampleRate > 0
            ? rows >= Self.settleRows
                && Double(elapsed) >= Self.settleSeconds * Double(sampleRate)
            : rows >= Self.settleRowsWithoutRate
        if due {
            epochs[i].settledDB = Self.median(epochs[i].medians).rounded()
            epochs[i].medians = []
        }
        return epochs[i].id
    }

    /// The floor epoch `id`'s rows are drawn with: its settled floor, else the one the epoch
    /// before ended on, else the medians so far; NaN for an epoch no longer held or never measured.
    public func floorDB(of id: Int) -> Float {
        guard let e = epochs.first(where: { $0.id == id }) else { return .nan }
        return floorDB(of: e)
    }

    private func floorDB(of e: Epoch) -> Float {
        if let s = e.settledDB { return s }
        if let p = e.provisionalDB, !p.isNaN { return p }
        return e.medians.isEmpty ? .nan : Self.median(e.medians).rounded()
    }

    /// Forgets the epochs before `id`, which no held row names any more.
    public mutating func forget(before id: Int) {
        if let keep = epochs.firstIndex(where: { $0.id >= id }), keep > 0 {
            epochs.removeFirst(keep)
        }
    }

    static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return .nan }
        return values.sorted()[values.count / 2]
    }
}

/// Per slot of the waterfall's ring: the row's geometry, whether it can be trusted to be where
/// its frame says, and its level epoch.
public struct WaterfallRows: Sendable, Equatable {
    /// How long after a move of the capture the rows are drawn as a gap: about the longest a
    /// radio goes on delivering samples taken before the move (218 ms on an RTL-SDR at 2.4 MSPS,
    /// librtlsdr's 32 buffers of 32768 bytes; `docs/design/scan.md`, "Settling").
    public static let untrustedSeconds: Double = 0.25

    public let capacity: Int
    /// Rows appended since the last reset; the slot of the newest is `(count - 1) % capacity`,
    /// as in the levels' ring.
    public private(set) var count = 0
    public private(set) var geometry: [RowGeometry?]
    public private(set) var trusted: [Bool]
    public private(set) var epoch: [Int]
    public private(set) var levels = LevelEpochs()
    private var newest: Newest?
    private struct Newest: Sendable, Equatable {
        var geometry: RowGeometry
        var sampleIndex: UInt64
    }
    /// Rows of the newest capture before this sample index are drawn as a gap.
    private var untrustedUntil: UInt64?

    public init(capacity: Int) {
        self.capacity = capacity
        geometry = [RowGeometry?](repeating: nil, count: capacity)
        trusted = [Bool](repeating: false, count: capacity)
        epoch = [Int](repeating: 0, count: capacity)
    }

    /// Forgets every row and epoch: the ring was cleared.
    public mutating func reset() {
        self = WaterfallRows(capacity: capacity)
    }

    /// The person asked for the waterfall to be levelled again: the next row starts an epoch.
    public mutating func relevel() { levels.request(.relevel) }

    /// A gain stage changed: the next row starts an epoch.
    public mutating func gainChanged() { levels.request(.gain) }

    /// A new row in the next slot, captured at `geometry` and ending at `sampleIndex`, whose
    /// median level is `medianDB`; returns the slot.
    @discardableResult
    public mutating func append(geometry g: RowGeometry, sampleIndex: UInt64, medianDB: Float)
        -> Int
    {
        if let last = newest, !g.sameTuning(last.geometry) {
            if g.captureID != last.geometry.captureID {
                levels.begin(.capture)
                untrustedUntil = nil
            } else {
                levels.begin(g.spanHz != last.geometry.spanHz ? .rate : .retune)
                // From the last row at the old tuning, which is as near the move as the rows say.
                let from = min(last.sampleIndex, sampleIndex)
                untrustedUntil = from + UInt64(Self.untrustedSeconds * Double(g.spanHz))
            }
        }
        newest = Newest(geometry: g, sampleIndex: sampleIndex)
        let ok = g.spanHz > 0 && untrustedUntil.map { sampleIndex >= $0 } ?? true
        if ok { untrustedUntil = nil }
        let slot = count % capacity
        geometry[slot] = g
        trusted[slot] = ok
        epoch[slot] = levels.fold(
            medianDB: ok ? medianDB : nil, atSample: sampleIndex, sampleRate: g.spanHz)
        count += 1
        if count >= capacity { levels.forget(before: epoch[count % capacity]) }
        return slot
    }

    /// The floor slot `slot`'s row is coloured from, NaN for an empty slot.
    public func floorDB(slot: Int) -> Float {
        guard geometry[slot] != nil else { return .nan }
        return levels.floorDB(of: epoch[slot])
    }

    /// The held slots, newest first.
    public var heldSlots: [Int] {
        let n = min(count, capacity)
        return (0..<n).map { (count - 1 - $0) % capacity }
    }
}
