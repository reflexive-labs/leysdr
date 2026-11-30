// SPDX-License-Identifier: Apache-2.0

// The waterfall. The Metal view draws rows from the feed's ring, newest at the top, one row per
// display pixel at 30 rows a second; SwiftUI draws what sits over it: the tuned channel, the
// decoders' tags (`DecodedNames.swift`), the pointer's hairline and badge. Every gesture is handled by the Metal view (it handles the mouse,
// through `ChartMouse` like the spectrum) and lands in `AppSession.tune(to:)`. Beside it, not over
// it, the time gutter: seconds down a `panel` column and the tuned channel's kept bars
// (`WaterfallGutter`). `MainWindow` lays the gutter out, because the spectrum above narrows by the
// same width.

import Foundation
import LeylineClient
import MetalKit
import SwiftUI

struct WaterfallView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.displayScale) private var displayScale
    @State private var pointer: CGPoint?
    @State private var problem: String?

    var body: some View {
        GeometryReader { geo in
            let columns = columns(width: geo.size.width)
            ZStack(alignment: .topLeading) {
                WaterfallMetalView(
                    feed: session.spectrum,
                    rangeDB: AppSession.rampRangeDB,
                    view: session.visibleRange,
                    onPointer: { p in
                        pointer = p?.point
                        session.pointerHz = p.flatMap { session.chartHz(at: $0) }
                    },
                    onClick: { p in session.chartHz(at: p).map { session.tune(to: $0) } },
                    onDrag: { p, phase in
                        session.chartHz(at: p).map { session.chartDrag(to: $0, phase: phase) }
                    },
                    onScroll: { dy in session.step(dy > 0 ? 1 : -1, fine: true) },
                    onProblem: { problem = $0 }
                )
                // The seam with the spectrum, the same `border` as the sidebar's edge, drawn
                // over the Metal view because an AppKit view hosted in SwiftUI covers what the
                // layout puts beside it; there whether or not there is a capture.
                Rectangle().fill(Theme.border).frame(width: geo.size.width, height: 1)
                    .allowsHitTesting(false)
                if let c = columns { overlays(columns: c, size: geo.size) }
                if let problem {
                    EmptyWords(headline: "No waterfall", detail: problem)
                        .frame(maxWidth: 520)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Theme.ground)
        .clipped()
        // The rows shown, one a device pixel: the decoders' tags go with their row past it.
        .onGeometryChange(for: Int.self) { geo in
            Int((geo.size.height * max(displayScale, 1)).rounded(.up))
        } action: { rows in
            session.waterfallRowsShown = rows
        }
    }

    private func columns(width: CGFloat) -> Columns? {
        guard let cap = session.capture, let r = session.visibleRange, cap.sampleRate > 0 else {
            return nil
        }
        return Columns(
            range: r, captureCenterHz: cap.centerHz, captureSpanHz: cap.sampleRate,
            bins: Int(SpectrumFeed.bins), width: width)
    }

    @ViewBuilder
    private func overlays(columns: Columns, size: CGSize) -> some View {
        // The tuned channel, continuous with the spectrum's band above.
        if let hz = session.tunedHz, let ch = session.channel {
            TunedBand(
                x0: columns.x(of: hz - UInt64(ch.bandwidthHz) / 2),
                x1: columns.x(of: hz + UInt64(ch.bandwidthHz) / 2), height: size.height)
        }
        // The decoders' names (DA-9), under the pointer's badge.
        if session.showsDecodedNames { WaterfallTagsOverlay(columns: columns, size: size) }
        PointerOverlay(columns: columns, size: size, point: pointer)
    }
}

/// The waterfall's time gutter: `now` at the top and a tick every `Theme.Layout.gutterTickSeconds`
/// down it, relative only, in `valueSmall` `inkFaint`, and the kept bars at its left edge. A row is
/// one device pixel (the shader's `rowsPerPixel`), so ten seconds are `10 × rowsPerSecond /
/// displayScale` points. Nothing is drawn but the ground while there is no capture, since the rows
/// would be nobody's. The ticks are the rows' nominal rate; the bars are placed by each held row's
/// own sample index, so a row the daemon dropped (latest-wins) moves the bars with the rows rather
/// than off them.
struct WaterfallGutter: View {
    @Environment(AppSession.self) private var session
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            if session.capture != nil {
                let every = CGFloat(
                    Double(Theme.Layout.gutterTickSeconds) * SpectrumFeed.rowsPerSecond
                        / Double(max(displayScale, 1)))
                let ticks = every > 0 ? Int(geo.size.height / every) : 0
                ZStack(alignment: .topLeading) {
                    KeptBars(displayScale: displayScale)
                    ZStack(alignment: .topTrailing) {
                        Text("now").padding(.top, 4)
                        ForEach(0..<ticks, id: \.self) { i in
                            Text("−\((i + 1) * Theme.Layout.gutterTickSeconds) s")
                                .offset(y: CGFloat(i + 1) * every - 6)
                        }
                    }
                    .font(Theme.Font.valueSmall).foregroundStyle(Theme.inkFaint)
                    .padding(.trailing, 8)
                    .frame(width: geo.size.width, alignment: .topTrailing)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
        }
        .background(Theme.panel)
        .clipped()
        .allowsHitTesting(false)
    }
}

/// The tuned channel's kept bars: a `keptBarWidth` `accentRec` bar against each run of held rows
/// a closed part of any of its recordings holds (`WaterfallBuffer.keptRuns`, from the manifests'
/// parts on the capture clock; `AppSession.keptParts`). Its own view so that only it is
/// re-evaluated as rows arrive: reading the feed's `rows` is what subscribes it to each row.
struct KeptBars: View {
    @Environment(AppSession.self) private var session
    let displayScale: CGFloat

    var body: some View {
        let feed = session.spectrum
        let parts = session.keptParts
        let runs = feed.rows > 0 && !parts.isEmpty ? feed.waterfall.keptRuns(parts) : []
        let scale = max(displayScale, 1)
        Canvas { ctx, size in
            for run in runs {
                let y0 = CGFloat(run.lowerBound) / scale
                let y1 = min(size.height, CGFloat(run.upperBound) / scale)
                guard y0 < size.height, y1 > y0 else { continue }
                let bar = CGRect(x: 0, y: y0, width: Theme.Layout.keptBarWidth, height: y1 - y0)
                ctx.fill(Path(bar), with: .color(Theme.accentRec))
            }
        }
    }
}

// MARK: - Metal

struct WaterfallMetalView: NSViewRepresentable {
    let feed: SpectrumFeed
    let rangeDB: Float
    /// The frequencies across the view; nil shows each row's whole span.
    let view: ClosedRange<UInt64>?
    let onPointer: (ChartPoint?) -> Void
    let onClick: (ChartPoint) -> Void
    let onDrag: (ChartPoint, ChartMouse.Phase) -> Void
    let onScroll: (CGFloat) -> Void
    /// Called once, off the update pass, if the renderer could not come up.
    let onProblem: (String) -> Void

    func makeCoordinator() -> WaterfallRenderer { WaterfallRenderer() }

    func makeNSView(context: Context) -> InteractiveMetalView {
        let view = InteractiveMetalView(frame: .zero, device: context.coordinator.device)
        view.delegate = context.coordinator
        view.colorPixelFormat = WaterfallRenderer.pixelFormat
        view.clearColor = Theme.groundClearColor
        view.preferredFramesPerSecond = Int(SpectrumFeed.rowsPerSecond)
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = true
        apply(to: view, context: context)
        return view
    }

    func updateNSView(_ view: InteractiveMetalView, context: Context) {
        apply(to: view, context: context)
    }

    private func apply(to view: InteractiveMetalView, context: Context) {
        let r = context.coordinator
        r.buffer = feed.waterfall
        r.viewRange = self.view
        r.rangeDB = rangeDB
        view.mouse.onPointer = onPointer
        view.mouse.onClick = onClick
        view.mouse.onDrag = onDrag
        view.mouse.onScroll = onScroll
        if let problem = r.problem, !r.problemReported {
            r.problemReported = true
            let report = onProblem
            Task { @MainActor in report(problem) }
        }
    }
}

/// An MTKView that handles the mouse through `ChartMouse`, every event handed up as a point in
/// the view's coordinates (origin top-left, points).
final class InteractiveMetalView: MTKView {
    let mouse = ChartMouse()
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds, options: ChartMouse.trackingOptions, owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) { mouse.cursorUpdate() }
    override func mouseMoved(with event: NSEvent) {
        mouse.moved(chartPoint(event))
    }
    override func mouseExited(with event: NSEvent) { mouse.exited() }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouse.down(chartPoint(event))
    }
    override func mouseDragged(with event: NSEvent) {
        mouse.dragged(chartPoint(event))
    }
    override func mouseUp(with event: NSEvent) {
        mouse.up(chartPoint(event))
    }
    override func scrollWheel(with event: NSEvent) { mouse.scroll(event) }
}

/// Uniforms the shader reads; scalars only, so the two layouts cannot disagree. The fields and
/// their order are `Uniforms` in WaterfallShader.swift: change both together.
struct WaterfallUniforms {
    var head: UInt32 = 0
    var rowsWritten: UInt32 = 0
    var capacity: UInt32 = 0
    var bins: UInt32 = 0
    var rangeU8: Float = 1
    var width: Float = 1
    var height: Float = 1
    var rowsPerPixel: Float = 1
    /// `Theme.recording`, the colour of a clipped row's mark.
    var markR: Float = 0
    var markG: Float = 0
    var markB: Float = 0
}

/// Fills a byte texture from the feed's ring and draws it through the ramp, each row by its own
/// geometry and level epoch (`WaterfallBuffer.slotTerms`). The client half of the
/// antenna-to-pixel measurement: a signpost interval around each draw, matched by seq with the
/// row's arrival.
@MainActor
final class WaterfallRenderer: NSObject, MTKViewDelegate {
    /// The pipeline's colour format, which the view's drawable and a picture's target share.
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm

    let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var texture: MTLTexture?
    private var uploaded = 0
    private var lastTextureFailure: CFAbsoluteTime = 0
    private var lastSlowDrawableLog: CFAbsoluteTime = 0
    private var stops: [SIMD4<Float>] = Theme.levelStopsRGB.map { SIMD4($0, 1) }
    private let mark = Theme.recordingRGB

    var buffer: WaterfallBuffer?
    var viewRange: ClosedRange<UInt64>?
    var rangeDB: Float = AppSession.rampRangeDB
    /// The slots' terms, filled each frame; 32 KB, so a buffer rather than `setFragmentBytes`,
    /// which takes 4 KB.
    private var terms: [SIMD4<Float>] = []
    /// Why there is no pipeline, as the compiler's or Metal's error text; nil when it came up.
    private(set) var problem: String?
    var problemReported = false
    private(set) var frames = 0

    override init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        super.init()
        guard let device else {
            fail("The waterfall shader did not load: there is no Metal device.")
            return
        }
        do {
            let library = try device.makeLibrary(source: WaterfallShader.source, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "waterfall_vertex")
            desc.fragmentFunction = library.makeFunction(name: "waterfall_fragment")
            desc.colorAttachments[0].pixelFormat = Self.pixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
            log("waterfall", "shader compiled on \(device.name)")
        } catch {
            fail("The waterfall shader did not load: \(error)")
        }
    }

    /// The first failure is the one that explains the dark panel, so it is the one kept, and it
    /// goes to the log as well as to the window.
    private func fail(_ what: String) {
        guard problem == nil else { return }
        problem = what
        log("waterfall", what)
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { render(in: view) }
    }

    private func render(in view: MTKView) {
        guard let device, let queue, let pipeline, let buffer, buffer.bins > 0 else { return }
        // `currentDrawable` blocks the main actor, for up to a second, when every drawable is
        // still with the compositor, and every click and popover waits behind it. Long waits
        // are logged, at most one line a second.
        let asked = CFAbsoluteTimeGetCurrent()
        let drawable = view.currentDrawable
        let waited = CFAbsoluteTimeGetCurrent() - asked
        if waited > 0.05, asked - lastSlowDrawableLog >= 1 {
            lastSlowDrawableLog = asked
            log("waterfall", String(format: "waited %.0f ms for a drawable", waited * 1000))
        }
        guard let drawable, let pass = view.currentRenderPassDescriptor else { return }
        guard let texture = ringTexture(device: device, buffer: buffer, view: view) else { return }
        upload(from: buffer, into: texture)

        let state = signposter.beginInterval("draw", "seq=\(buffer.newestSeq)")
        guard let cmd = queue.makeCommandBuffer(),
            let enc = cmd.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        encode(enc, pipeline: pipeline, texture: texture, buffer: buffer, size: view.drawableSize)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
        frames += 1
        signposter.endInterval("draw", state)
    }

    /// The ring texture for `buffer`'s width, made again (and uploaded from the start) when the
    /// row width changed since the last one, which a zoom or a rate change does.
    private func ringTexture(device: MTLDevice, buffer: WaterfallBuffer, view: MTKView)
        -> MTLTexture?
    {
        if let texture, texture.width == buffer.bins { return texture }
        guard let made = makeRingTexture(device: device, bins: buffer.bins) else { return nil }
        texture = made
        uploaded = 0
        log(
            "waterfall",
            "texture \(buffer.bins)×\(WaterfallBuffer.capacity), drawable \(Int(view.drawableSize.width))×\(Int(view.drawableSize.height))"
        )
        return made
    }

    /// One frame's draw: the ring through the ramp, at `size` pixels.
    private func encode(
        _ enc: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState, texture: MTLTexture,
        buffer: WaterfallBuffer, size: CGSize
    ) {
        var u = WaterfallUniforms()
        u.capacity = UInt32(WaterfallBuffer.capacity)
        u.bins = UInt32(buffer.bins)
        u.rowsWritten = UInt32(min(buffer.count, WaterfallBuffer.capacity))
        u.head = buffer.count > 0 ? UInt32((buffer.count - 1) % WaterfallBuffer.capacity) : 0
        u.rangeU8 = max(rangeDB, 1) * DBU8.scale
        u.width = Float(size.width)
        u.height = Float(size.height)
        u.rowsPerPixel = 1
        u.markR = mark.x
        u.markG = mark.y
        u.markB = mark.z

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<WaterfallUniforms>.stride, index: 0)
        stops.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        // The clipping flags, one byte a ring slot, sent whole every frame
        // rather than uploaded by the slots a reading touched: a reading flags rows already
        // drawn, and 2048 bytes is under the 4 KB `setFragmentBytes` takes without a buffer.
        buffer.clipped.flags.withUnsafeBytes {
            enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2)
        }
        guard let terms = slotTerms(buffer) else { return }
        enc.setFragmentBuffer(terms, offset: 0, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    /// The slots' terms against the view as it is now, in a buffer the shader reads; without a
    /// view range, the newest row's span. A new buffer each frame, 32 KB, because a frame still on
    /// the GPU reads the one before and writing over it would race the draw.
    private func slotTerms(_ buffer: WaterfallBuffer) -> MTLBuffer? {
        let newest = buffer.count > 0 ? (buffer.count - 1) % WaterfallBuffer.capacity : 0
        let range =
            viewRange
            ?? buffer.rows.geometry[newest].flatMap { g in
                g.spanHz > 0
                    ? UInt64(max(0, g.loHz))...UInt64(max(0, g.loHz + Double(g.spanHz))) : nil
            }
        if let range {
            buffer.slotTerms(view: range, headroomDB: SpectrumFeed.noiseHeadroomDB, into: &terms)
        } else {
            terms = [SIMD4<Float>](repeating: .zero, count: WaterfallBuffer.capacity)
        }
        return terms.withUnsafeBytes {
            device?.makeBuffer(
                bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
    }

    #if LEYLINE_STAGING
        /// The waterfall as the next frame would draw it, rendered into a texture of the view's
        /// drawable size and read back, for a staged run's picture (`WindowPicture`): a
        /// `CAMetalLayer` draws nothing through `cacheDisplay`. nil before the first row, when the
        /// view shows only its clear colour, which `cacheDisplay` draws as the ground anyway.
        func picture(of view: MTKView) -> CGImage? {
            guard let device, let queue, let pipeline, let buffer, buffer.bins > 0,
                let texture = ringTexture(device: device, buffer: buffer, view: view)
            else { return nil }
            upload(from: buffer, into: texture)
            let w = Int(view.drawableSize.width)
            let h = Int(view.drawableSize.height)
            guard w > 0, h > 0 else { return nil }
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.pixelFormat, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget]
            d.storageMode = .managed
            guard let target = device.makeTexture(descriptor: d) else { return nil }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = view.clearColor
            pass.colorAttachments[0].storeAction = .store
            guard let cmd = queue.makeCommandBuffer(),
                let enc = cmd.makeRenderCommandEncoder(descriptor: pass)
            else { return nil }
            encode(
                enc, pipeline: pipeline, texture: texture, buffer: buffer, size: view.drawableSize)
            enc.endEncoding()
            if let blit = cmd.makeBlitCommandEncoder() {
                blit.synchronize(resource: target)
                blit.endEncoding()
            }
            cmd.commit()
            cmd.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            target.getBytes(
                &bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            // The layer's own colour space when it has one; else the window's, which is what a
            // layer without one is composited as.
            let space =
                (view.layer as? CAMetalLayer)?.colorspace ?? view.window?.colorSpace?.cgColorSpace
                ?? CGColorSpace(name: CGColorSpace.sRGB)
            guard let space, let provider = CGDataProvider(data: Data(bytes) as CFData) else {
                return nil
            }
            // `pixelFormat`, `bgra8Unorm`, is BGRA in memory: 32-bit little-endian with alpha first.
            let info =
                CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedFirst.rawValue
            return CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    #endif

    /// The ring texture, or nil while Metal is refusing one. A refusal is reported in the window
    /// once and is retried at most once a second: `draw(in:)` runs at the row rate, so an
    /// ungated retry would ask thirty times a second and the panel would stay dark without an
    /// error.
    private func makeRingTexture(device: MTLDevice, bins: Int) -> MTLTexture? {
        guard CFAbsoluteTimeGetCurrent() - lastTextureFailure >= 1 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Uint, width: bins, height: WaterfallBuffer.capacity, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .managed
        guard let texture = device.makeTexture(descriptor: d) else {
            lastTextureFailure = CFAbsoluteTimeGetCurrent()
            fail(
                "The waterfall has no texture: Metal refused \(bins)×\(WaterfallBuffer.capacity) bytes on \(device.name)."
            )
            return nil
        }
        return texture
    }

    /// Copies the rows appended since the last draw; after a long stall the whole ring.
    private func upload(from buffer: WaterfallBuffer, into texture: MTLTexture) {
        let count = buffer.count
        guard count > uploaded else { return }
        let capacity = WaterfallBuffer.capacity
        let from = max(uploaded, count - capacity)
        for row in from..<count {
            let slot = row % capacity
            buffer.withRow(slot: slot) { ptr in
                texture.replace(
                    region: MTLRegionMake2D(0, slot, buffer.bins, 1), mipmapLevel: 0,
                    withBytes: ptr, bytesPerRow: buffer.bins)
            }
        }
        uploaded = count
    }
}
