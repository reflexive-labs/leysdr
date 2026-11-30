// SPDX-License-Identifier: Apache-2.0

// The spectrum. A live trace, a max-hold trace, a 10×4 grid whose rows are dB over the held floor,
// the floor as a dashed rule, and the tuned channel as a vertical band. It is a peak display but
// carries no label saying so, because that label would be the detector's word (invariant 12). Every
// column is the loudest bin under it, so a carrier one bin wide is never lost between two pixels.
// The mouse works here as on the waterfall, through the same `ChartMouse`, and the pointer's
// hairline shows on both.

import LeylineClient
import LeylineProto
import SwiftUI

/// The spectrum's level legend, in the column the waterfall's time gutter has below it: the
/// window's two ends, the top with its unit, right-aligned as the times are, so the two charts'
/// legends are one column. Without them the trace has no scale and the max-hold line means
/// nothing quantitative. Nothing but the ground while there is no row.
struct SpectrumGutter: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        let feed = session.spectrum
        let floor =
            feed.latest.isEmpty || session.capture == nil
            ? Float.nan
            : feed.floorDB.isNaN ? SpectrumFold.medianDB(feed.latest) : feed.floorDB
        VStack(alignment: .trailing, spacing: 0) {
            if !floor.isNaN {
                Text(SpectrumView.dbLabel(floor + SpectrumView.aboveFloorDB, unit: true))
                Spacer(minLength: 0)
                Text(SpectrumView.dbLabel(floor - SpectrumView.belowFloorDB, unit: false))
            }
        }
        .font(Theme.Font.valueSmall).foregroundStyle(Theme.inkFaint)
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .padding(.top, 6).padding(.bottom, 5).padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .background(Theme.ground)
        .clipped()
        .allowsHitTesting(false)
        // As when the canvas drew them: the readings say the levels to VoiceOver.
        .accessibilityHidden(true)
    }
}

struct SpectrumView: View {
    @Environment(AppSession.self) private var session
    @State private var pointer: CGPoint?

    /// The trace's axis: this far under the floor at the bottom, this far over it at the top.
    static let belowFloorDB: Float = 10
    static let aboveFloorDB: Float = 70

    var body: some View {
        // Read here, in the body, so the canvas is redrawn on every row and on every retune: a
        // read inside the drawing closure alone is not tracked, so the capture, the visible range
        // and the tuned channel read there left the old band drawn until the next row arrived.
        let feed = session.spectrum
        let rows = Rows(
            latest: feed.latest,
            hold: session.maxHold ? feed.hold.levelsDB : [],
            floorDB: feed.floorDB,
            capture: session.capture,
            rowSpan: feed.latestSpan,
            range: session.visibleRange,
            tunedHz: session.tunedHz,
            channel: session.channel
        )
        let edge = session.tunedEdge
        let edgeWords = session.edgeMarkerWords
        GeometryReader { geo in
            let columns = rows.columns(width: geo.size.width)
            ZStack(alignment: .topLeading) {
                Canvas(rendersAsynchronously: false) { ctx, size in
                    draw(in: &ctx, size: size, rows: rows)
                }
                ChartCatcher(
                    onPointer: { p in
                        pointer = p?.point
                        session.pointerHz = p.flatMap { session.chartHz(at: $0) }
                    },
                    onClick: { p in session.chartHz(at: p).map { session.tune(to: $0) } },
                    onDrag: { p, phase in
                        session.chartHz(at: p).map { session.chartDrag(to: $0, phase: phase) }
                    },
                    onScroll: { dy in session.step(dy > 0 ? 1 : -1, fine: true) }
                )
                if let c = columns {
                    // The tuned channel, the same view the waterfall draws, so the two bands
                    // are one width and meet at the seam.
                    if let hz = rows.tunedHz, let ch = rows.channel {
                        TunedBand(
                            x0: c.x(of: hz - UInt64(ch.bandwidthHz) / 2),
                            x1: c.x(of: hz + UInt64(ch.bandwidthHz) / 2), height: geo.size.height)
                    }
                    PointerOverlay(columns: c, size: geo.size, point: pointer)
                }
                MaxHoldChip()
                    .padding(8)
                if let edge, let edgeWords {
                    EdgeMarker(words: edgeWords) { session.showTuned() }
                        .padding(.horizontal, 8)
                        .frame(
                            width: geo.size.width, height: geo.size.height,
                            alignment: edge == .below ? .leading : .trailing)
                }
            }
        }
        .background(Theme.ground)
        .clipped()
    }

    /// Everything one frame of the trace is drawn from, read in `body` where observation
    /// tracks it and handed to `draw` whole.
    struct Rows {
        var latest: [Float]
        var hold: [Float]
        var floorDB: Float
        var capture: Leyline_V1_Capture?
        /// Where the latest row was captured (`SpectrumFeed.latestSpan`); the capture's own
        /// centre and rate when the row does not say.
        var rowSpan: (centerHz: UInt64, spanHz: UInt64)?
        var range: ClosedRange<UInt64>?
        var tunedHz: UInt64?
        var channel: Leyline_V1_Channel?

        func columns(width: CGFloat) -> Columns? {
            guard let cap = capture, let range, cap.sampleRate > 0 else { return nil }
            return Columns(
                range: range, captureCenterHz: cap.centerHz, captureSpanHz: cap.sampleRate,
                bins: Int(SpectrumFeed.bins), width: width)
        }
    }

    /// The grid's rows once a floor is held, in dB over it: where the window's 20 dB rows fall.
    static let gridStepsDB: [Float] = [10, 30, 50, 70]

    private func draw(in ctx: inout GraphicsContext, size: CGSize, rows: Rows) {
        // The grid is drawn whether or not there is a row, so the empty chart is recognisable.
        var grid = Path()
        for i in 1..<10 {
            let x = size.width * CGFloat(i) / 10
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: size.height))
        }
        let held = !rows.floorDB.isNaN
        // Held, the rows sit at the floor plus 10, 30, 50 and 70 dB, the last the top edge;
        // before that, the plain three interior lines, which fall in the same places.
        let rowYs =
            held
            ? Self.gridStepsDB.map { y(ofDBOverFloor: $0, height: size.height) }
            : (1..<4).map { size.height * CGFloat($0) / 4 }
        for rowY in rowYs {
            grid.move(to: CGPoint(x: 0, y: rowY))
            grid.addLine(to: CGPoint(x: size.width, y: rowY))
        }
        ctx.stroke(grid, with: .color(Theme.border.opacity(0.6)), lineWidth: 0.5)

        // The axis's words are drawn last, each on a plate of the ground, so a trace crossing
        // the chart's edges passes under them rather than through them.
        var labels: [(Text, CGPoint, UnitPoint)] = []
        defer {
            for (text, point, anchor) in labels {
                drawLabel(text, at: point, anchor: anchor, in: &ctx)
            }
        }

        if held {
            // The margin at the left edge, under each line: above its line +50 would sit under
            // the max-hold chip, and +70 is the top edge, under the chip either way, so it is
            // not labelled (the top label on the right gives that line's level).
            for step in Self.gridStepsDB where step < Self.aboveFloorDB {
                labels.append(
                    (
                        Text(verbatim: "+\(Int(step))").font(Theme.Font.columnHead)
                            .foregroundStyle(Theme.inkFaintest),
                        CGPoint(x: 6, y: y(ofDBOverFloor: step, height: size.height) + 2),
                        .topLeading
                    ))
            }
            // The floor as a rule, stroked before the traces so they cross over it, so height
            // above it reads as margin (docs/dev/cli-style.md, "A chart draws its trace, not its
            // area").
            let ruleY = y(ofDBOverFloor: 0, height: size.height)
            var rule = Path()
            rule.move(to: CGPoint(x: 0, y: ruleY))
            rule.addLine(to: CGPoint(x: size.width, y: ruleY))
            ctx.stroke(
                rule, with: .color(Theme.borderStrong),
                style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            // The rule is the zero of the left margin's scale, so its words sit there with the
            // +10 and +30 and in their style, under the line: at the right edge they stood in
            // the trace, a row above the window's bottom label.
            labels.append(
                (
                    Text(verbatim: "floor \(Self.dbLabel(rows.floorDB, unit: false))")
                        .font(Theme.Font.columnHead).foregroundStyle(Theme.inkFaintest),
                    CGPoint(x: 6, y: ruleY + 2), .topLeading
                ))
        }

        guard let cap = rows.capture, let range = rows.range, cap.sampleRate > 0 else { return }
        let latest = rows.latest
        guard !latest.isEmpty else { return }
        let floor = rows.floorDB.isNaN ? SpectrumFold.medianDB(latest) : rows.floorDB
        let bottom = floor - Self.belowFloorDB
        let top = floor + Self.aboveFloorDB
        let columns = Columns(
            range: range, captureCenterHz: rows.rowSpan?.centerHz ?? cap.centerHz,
            captureSpanHz: rows.rowSpan?.spanHz ?? cap.sampleRate,
            bins: latest.count, width: size.width)

        if rows.hold.count == latest.count {
            let path = trace(rows.hold, columns: columns, size: size, bottom: bottom, top: top)
            ctx.stroke(path, with: .color(Theme.good.opacity(0.5)), lineWidth: 1)
        }
        let live = trace(latest, columns: columns, size: size, bottom: bottom, top: top)
        ctx.stroke(live, with: .color(Theme.ink), lineWidth: 1.15)
    }

    /// One of the axis's words on a plate of the chart's ground, 2 pt wider than the words on
    /// each side and 1 pt taller.
    private func drawLabel(
        _ text: Text, at point: CGPoint, anchor: UnitPoint, in ctx: inout GraphicsContext
    ) {
        let resolved = ctx.resolve(text)
        let size = resolved.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
        let rect = CGRect(
            x: point.x - size.width * anchor.x, y: point.y - size.height * anchor.y,
            width: size.width, height: size.height)
        ctx.fill(
            Path(roundedRect: rect.insetBy(dx: -2, dy: -1), cornerRadius: 2),
            with: .color(Theme.ground))
        ctx.draw(resolved, in: rect)
    }

    /// Where a level this far over the held floor falls: the window runs from the floor less
    /// `belowFloorDB` at the bottom to the floor plus `aboveFloorDB` at the top.
    private func y(ofDBOverFloor db: Float, height: CGFloat) -> CGFloat {
        let frac = (db + Self.belowFloorDB) / (Self.belowFloorDB + Self.aboveFloorDB)
        return height * (1 - CGFloat(frac))
    }

    /// `−18 dBFS`, `−104`: a real minus sign, the unit on the top label only.
    static func dbLabel(_ db: Float, unit: Bool) -> String {
        let n = String(format: "%.0f", db).replacingOccurrences(of: "-", with: "−")
        return unit ? "\(n) dBFS" : n
    }

    private func trace(_ levels: [Float], columns: Columns, size: CGSize, bottom: Float, top: Float)
        -> Path
    {
        var path = Path()
        let w = Int(size.width.rounded(.down))
        guard w > 1, top > bottom else { return path }
        for x in 0..<w {
            let v = columns.loudest(levels, column: x)
            let frac = CGFloat(((v - bottom) / (top - bottom)).clamped(to: 0...1))
            let p = CGPoint(x: CGFloat(x) + 0.5, y: size.height * (1 - frac))
            if x == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

/// Pixel columns over a visible range of a capture: which bins a column covers and where a
/// frequency falls. Shared by the spectrum and the waterfall's overlays so the two line up.
struct Columns {
    let range: ClosedRange<UInt64>
    let captureCenterHz: UInt64
    let captureSpanHz: UInt64
    let bins: Int
    let width: CGFloat

    private var captureLo: Double { Double(captureCenterHz) - Double(captureSpanHz) / 2 }
    private var binWidth: Double { Double(captureSpanHz) / Double(max(bins, 1)) }
    private var visibleSpan: Double { Double(range.upperBound - range.lowerBound) }

    func x(of hz: UInt64) -> CGFloat {
        guard visibleSpan > 0 else { return 0 }
        return CGFloat((Double(hz) - Double(range.lowerBound)) / visibleSpan) * width
    }

    func hz(atX x: CGFloat) -> UInt64 {
        ViewWindow.hz(atX: Double(x), width: Double(width), in: range) ?? range.lowerBound
    }

    /// The bins under column `x`, as a closed range clamped to the row.
    func binRange(column x: Int) -> ClosedRange<Int> {
        guard bins > 0, width > 0 else { return 0...0 }
        let hz0 = Double(range.lowerBound) + Double(x) / Double(width) * visibleSpan
        let hz1 = Double(range.lowerBound) + Double(x + 1) / Double(width) * visibleSpan
        let b0 = Int(((hz0 - captureLo) / binWidth).rounded(.down)).clamped(to: 0...(bins - 1))
        let b1 = Int(((hz1 - captureLo) / binWidth).rounded(.down)).clamped(to: 0...(bins - 1))
        return min(b0, b1)...max(b0, b1)
    }

    func loudest(_ levels: [Float], column x: Int) -> Float {
        let r = binRange(column: x)
        var m: Float = -.infinity
        for i in r where i < levels.count { m = max(m, levels[i]) }
        return m
    }
}

/// The tuned channel's marker at the spectrum's edge while the view does not show it
/// (`146.940 ▸`), on the side it lies: a press brings the view to the channel and tunes nothing,
/// because the view moved and the radio did not.
struct EdgeMarker: View {
    let words: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(words).font(Theme.Font.valueSmall).foregroundStyle(Theme.accent)
                .padding(.horizontal, 7).padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(Theme.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border))
        .help("Show the tuned channel")
        .accessibilityIdentifier("spectrum.edge")
    }
}

/// Max hold is a toggle, not a fixed trace: a chip with the trace's colour, its real name and a
/// separate clear action. Hiding the trace does not clear its accumulated history.
struct MaxHoldChip: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        HStack(spacing: 0) {
            Button {
                session.maxHold.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: session.maxHold ? "checkmark.square.fill" : "square")
                        .font(Theme.Font.checkGlyph)
                        .foregroundStyle(session.maxHold ? Theme.good : Theme.inkFaint)
                    Rectangle().fill(Theme.good.opacity(0.5)).frame(width: 10, height: 1.5)
                    Text("max hold").font(Theme.Font.valueSmall).foregroundStyle(
                        Theme.inkTertiary)
                }
                .padding(.horizontal, 7).padding(.vertical, 4)
            }
            .help(session.maxHold ? "Hide max hold" : "Show max hold")
            .accessibilityIdentifier("spectrum.maxhold")

            Rectangle().fill(Theme.border).frame(width: 1, height: 16)

            Button {
                session.clearMaxHold()
            } label: {
                Text("clear").font(Theme.Font.valueSmall).foregroundStyle(Theme.inkTertiary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
            }
            .disabled(session.spectrum.hold.rows == 0)
            .help("Clear max hold")
            .accessibilityIdentifier("spectrum.clear")
        }
        .background(Theme.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border))
        .buttonStyle(.plain)
    }
}
