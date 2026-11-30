// SPDX-License-Identifier: Apache-2.0

// The window's regions: chrome above and below a body of two panels, and a third on the right,
// the inspector, with the assistant's column beside the whole body when it is open
// (`AssistantPanel`). The sidebar, the inspector and the transport bar are fixed; the waterfall
// takes what is left. The inspector can be closed, and the window works without it. Three places
// share the toolbar: the Radio is that window, the Library replaces the
// whole body under the toolbar with what has been kept (`LibraryView.swift`), and Decoders with
// what the decoders hear (`DecodersView.swift`), while the radio keeps
// running, because the capture, the channel and the feeds are the session's, not the body's. The
// first window opens under a splash (`SplashView.swift`) that clears into it, its mark
// landing on the toolbar's.

import LeylineClient
import SwiftUI

struct MainWindow: View {
    @Environment(AppSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Whether no window has played the splash yet this launch. The first window's `playSplash`
    /// clears it; a window opened later starts with the splash `done`. A launch by URL would skip
    /// it too (the spec's clause), but the app opens no URLs yet. A staged run
    /// (`Staging.swift`) has no splash, so a screenshot never catches it.
    private static var splashPending = !stagedLaunch
    @State private var splash: SplashPhase = MainWindow.splashPending ? .before : .done
    @State private var flight: SplashFlight?
    @State private var splashMark = WindowFrameAnchor()
    @State private var toolbarMark = WindowFrameAnchor()

    /// The toolbar's items appear as the splash leaves.
    private var chromeShown: Bool { splash == .leaving || splash == .done }
    /// The toolbar's mark appears when the splash's has landed on it and been removed, or with
    /// the rest when the splash's mark does not fly.
    private var toolbarMarkShown: Bool {
        splash == .done || (splash == .leaving && (reduceMotion || flight == nil))
    }

    var body: some View {
        // One container for both places, so the toolbar and the alert stay put across a switch.
        VStack(spacing: 0) {
            if session.engineUpdatePending { EngineUpdateStrip() }
            // The assistant's column is beside both places rather than inside each body, so a
            // switch of place (⌘1, ⌘2, ⌘3, or the assistant's own `show_place`) leaves the
            // conversation, its scroll and its field where they are.
            HStack(spacing: 0) {
                switch session.place {
                case .radio: RadioBody()
                case .library: LibraryBody().stageRegion(.library)
                case .decoders: DecodersBody().stageRegion(.decoders)
                }
                AssistantColumn()
            }
        }
        .background(Theme.ground)
        // A staged run draws no animation, so two pictures of one scene match
        // (`DeterministicFrames`).
        .transaction { t in
            if stagedLaunch {
                t.disablesAnimations = true
                t.animation = nil
            }
        }
        .stageRegion(.window)
        .overlay {
            if splash != .done {
                SplashView(phase: splash, flight: flight, markAnchor: splashMark)
            }
        }
        .task { await playSplash() }
        #if LEYLINE_STAGING
            .task { await session.staging?.run(session) }
        #endif
        .toolbar {
            // The toolbar's glass is a capsule, a shape nothing else in the window has, so it
            // is hidden and each item draws the pop-ups' ground instead. The items are hidden
            // while the splash covers the window and fade in as it leaves.
            // Left to right: the switch beside the traffic
            // lights, then the mark and `Leyline`, then the gap, then the radio and the
            // inspector toggle at the right. Without the title, nothing separates the two
            // groups on its own, so a flexible spacer holds the gap.
            ToolbarItem(placement: .navigation) { PlaceSwitch().shown(chromeShown) }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .navigation) {
                BrandTitle(
                    markShown: toolbarMarkShown, wordShown: chromeShown, markAnchor: toolbarMark)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { DeviceChip().shown(chromeShown) }
                .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { InspectorToggle().shown(chromeShown) }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .primaryAction) { AssistantToggle().shown(chromeShown) }
                .sharedBackgroundVisibility(.hidden)
        }
        // `Leyline` is drawn by `BrandTitle`, so the window's own title is removed from the
        // toolbar. The window keeps its title (`WindowGroup("Leyline")`), which the Window menu
        // and the Dock's menu list; an empty `navigationTitle` would have left them blank.
        .toolbar(removing: .title)
        .toolbarBackground(Theme.chrome, for: .windowToolbar)
        // Hidden under the splash, so its ground and its flying mark reach the top of the window;
        // the splash draws `chrome` there as it leaves. Reduce Motion's cross-fade has no flight
        // and leaves the ground alone.
        .toolbarBackgroundVisibility(
            splash == .done || reduceMotion ? .visible : .hidden, for: .windowToolbar
        )
        .preferredColorScheme(.dark)
        // Before a band switch, a rail drag's release or a narrower width moves the radio off a
        // running recording. The buttons answer it; the binding's setter does nothing, because
        // SwiftUI may set it before or after the button's action runs, and an answer given there
        // would pre-empt Move anyway.
        .alert(
            "Move the radio?",
            isPresented: Binding(get: { session.retuneQuestion != nil }, set: { _ in }),
            presenting: session.retuneQuestion
        ) { q in
            Button("Cancel", role: .cancel) { session.answerRetune(moveAnyway: false) }
            Button(q.proceedLabel, role: .destructive) { session.answerRetune(moveAnyway: true) }
        } message: { q in
            Text(q.words)
        }
    }

    /// The splash's clock: fade in, hold until the daemon is live or `splashMinHold` has
    /// passed, whichever is later and `splashMaxHold` at most, then the exit and removal. Every
    /// step's length is `Theme.Motion`'s.
    private func playSplash() async {
        guard splash == .before else { return }
        // Two windows restored together are both made before either appears.
        guard MainWindow.splashPending else {
            splash = .done
            return
        }
        MainWindow.splashPending = false
        let clock = ContinuousClock()
        let start = clock.now
        let fadeIn = Animation.easeOut(duration: Theme.Motion.splashFadeIn)
        withAnimation(reduceMotion ? nil : fadeIn) {
            splash = .shown
        }
        try? await Task.sleep(for: .seconds(Theme.Motion.splashMinHold))
        while !session.isLive, !Task.isCancelled,
            clock.now - start < .seconds(Theme.Motion.splashMaxHold)
        {
            try? await Task.sleep(for: .seconds(Theme.Motion.splashLivePoll))
        }
        let exitSeconds = reduceMotion ? Theme.Motion.splashReducedFade : Theme.Motion.splashExit
        withAnimation(.easeInOut(duration: exitSeconds)) {
            flight =
                reduceMotion
                ? nil
                : SplashFlight(from: splashMark.frameInWindow, to: toolbarMark.frameInWindow)
            splash = .leaving
        }
        try? await Task.sleep(for: .seconds(exitSeconds))
        splash = .done
    }
}

/// The toolbar's first item: the mark and `Leyline`, in place of the window's title.
/// The mark is measured for the splash's flight and stays hidden until that mark has landed.
struct BrandTitle: View {
    let markShown: Bool
    let wordShown: Bool
    let markAnchor: WindowFrameAnchor

    var body: some View {
        HStack(spacing: Theme.Layout.brandTitleGap) {
            BrandMark()
                .background(WindowFrameProbe(anchor: markAnchor))
                .opacity(markShown ? 1 : 0)
            Text("Leyline").font(Theme.Font.label).foregroundStyle(Theme.ink)
                .opacity(wordShown ? 1 : 0)
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// A toolbar item under the splash: invisible and not clickable until it leaves.
    fileprivate func shown(_ shown: Bool) -> some View {
        opacity(shown ? 1 : 0).allowsHitTesting(shown)
    }
}

/// The Radio: bands and bookmarks, the canvas, the inspector and the transport bar, with the
/// recording switch and kept rows. Switching to the Library and back makes the
/// Metal view again; the waterfall's rows are the feed's, so it comes back with its history.
struct RadioBody: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                SidebarView()
                    .frame(width: Theme.Layout.sidebarWidth)
                    .stageRegion(.sidebar)
                Rectangle().fill(Theme.border).frame(width: 1)
                canvas
                if session.inspectorShown {
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                    // Offered the height left above the transport bar and no more: an inspector
                    // taller than that (a short window, a tall identity) is cut at its foot
                    // rather than pushing the bar out of the window.
                    InspectorView()
                        .frame(width: Theme.Layout.inspectorWidth, alignment: .top)
                        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                        .clipped()
                        .stageRegion(.inspector)
                }
            }
            Rectangle().fill(Theme.border).frame(height: 1)
            TransportBarView()
                .frame(height: Theme.Layout.transportHeight)
        }
    }

    /// Band rail, spectrum and waterfall, or the message explaining why there is nothing to draw.
    private var canvas: some View {
        VStack(spacing: 0) {
            BandRailView()
                .frame(height: Theme.Layout.bandRailHeight)
            Rectangle().fill(Theme.border).frame(height: 1)
            ZStack {
                VStack(spacing: 0) {
                    // The spectrum's level legend is in the gutter's column, over the
                    // waterfall's times, and is the spectrum's region with it: its numbers move
                    // with the floor.
                    HStack(spacing: 0) {
                        SpectrumView()
                        SpectrumGutter()
                            .frame(width: Theme.Layout.waterfallGutterWidth + 1)
                    }
                    .frame(height: Theme.Layout.spectrumHeight)
                    .stageRegion(.spectrum)
                    HStack(spacing: 0) {
                        // The seam between them is drawn by the waterfall, over its Metal view:
                        // a line laid here sat under the hosted view's rounded-out frame.
                        WaterfallView()
                            .stageRegion(.waterfall)
                        gutterColumn
                    }
                }
                if let words = session.emptyWords {
                    EmptyWords(
                        headline: words.headline, detail: words.detail,
                        action: emptyAction)
                }
                VStack {
                    Spacer()
                    NoticeStrip().stageRegion(.notice)
                }
            }
        }
    }

    /// The empty state's button while the daemon cannot be reached: Login Items, a restart, or
    /// none (`DaemonAgent.unreachableActionTitle`).
    private var emptyAction: EmptyWords.Action? {
        guard let unreachable = session.emptyUnreachable,
            let title = DaemonAgent.unreachableActionTitle(unreachable)
        else { return nil }
        return EmptyWords.Action(title: title, run: { session.runEmptyAction(unreachable) })
    }

    /// The waterfall's time gutter, at its right. The spectrum above has its own gutter of the
    /// same width (`SpectrumGutter`), so the spectrum narrows with the waterfall and the two keep
    /// one frequency axis (the tuned band, the pointer's hairline and a peak line up across the
    /// seam), and the two legends, levels over times, keep one column. The screens draw the
    /// spectrum full width over a narrower waterfall; with one axis that would put every
    /// frequency at two x positions.
    private var gutterColumn: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Theme.hairline).frame(width: 1)
            WaterfallGutter()
        }
        // The seam the waterfall draws over its Metal view, continued across the gutter.
        .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
        .frame(width: Theme.Layout.waterfallGutterWidth + 1)
    }
}

/// The toolbar's `Radio | Library | Decoders` switch, a segmented control beside the traffic lights at the
/// toolbar's `navigation` placement: two segments in
/// `label` on the toolbar's own dark ground (`chrome`) inside a 1 pt `border` stroke with 6 pt
/// corners. The place showing is raised on a `border` ground `placeSwitchInset` inside the stroke,
/// in `ink`; the other has no ground and `inkTertiary` text, because a control all on `border`
/// makes the unselected segment as light as the selected one. ⌘1, ⌘2 and ⌘3 are the View menu's. Plain buttons
/// rather than a segmented `Picker`, because the system draws a segmented control's selected
/// segment and its text in its own colours, which `Theme`'s inks cannot set.
struct PlaceSwitch: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        let outer = Theme.Layout.placeSwitchRadius
        let inset = Theme.Layout.placeSwitchInset
        HStack(spacing: 0) {
            ForEach(WindowPlace.allCases) { p in
                let shown = session.place == p
                Button {
                    session.place = p
                } label: {
                    Text(p.title).font(Theme.Font.label)
                        .foregroundStyle(shown ? Theme.ink : Theme.inkTertiary)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(
                            shown ? Theme.border : Color.clear,
                            in: RoundedRectangle(cornerRadius: outer - inset)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: "\(p.title) (⌘\(p.shortcut))"))
                .accessibilityAddTraits(shown ? .isSelected : [])
                .accessibilityIdentifier("toolbar.place.\(p.rawValue)")
            }
        }
        .padding(inset)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: outer))
        .overlay(
            RoundedRectangle(cornerRadius: outer).strokeBorder(Theme.border, lineWidth: 1)
        )
    }
}

/// The empty-state message, worded as in the guide, when there is nothing to draw: no daemon, no
/// radio, no capture, and what to type. A state with something to click (Login Items having the
/// daemon switched off, the app's daemon not answering) carries a button under the words.
struct EmptyWords: View {
    struct Action {
        let title: String
        let run: @MainActor () -> Void
    }

    let headline: String
    let detail: String
    var action: Action? = nil

    var body: some View {
        VStack(spacing: 6) {
            Text(headline).font(Theme.Font.title).foregroundStyle(Theme.ink)
            Text(detail).font(Theme.Font.label).foregroundStyle(Theme.inkTertiary)
                .multilineTextAlignment(.center)
            if let action {
                Button(action.title) { action.run() }
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
            }
        }
        .padding(20)
        .background(Theme.raised.opacity(0.92), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border))
    }
}

/// The line under the toolbar after an update that found a job running: the daemon still runs the
/// old build until it restarts, and a restart ends the job, so the person chooses when. Above both
/// places, because the Library has no notice strip and a recording is often watched from there.
struct EngineUpdateStrip: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        HStack(spacing: 10) {
            Text(DaemonAgent.updatedWords).font(Theme.Font.label).foregroundStyle(Theme.ink)
                .lineLimit(1)
            Spacer()
            Button(DaemonAgent.restartTitle) { Task { await session.restartEngine() } }
                .buttonStyle(.bordered).controlSize(.mini)
                .help("Restarts the engine onto this build; running recordings and decoders stop")
            Button {
                session.dismissEngineUpdate()
            } label: {
                Image(systemName: "xmark").font(Theme.Font.closeGlyph)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.inkFaint)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }
    }
}

/// One line about the last thing that happened or the last thing that went wrong, over the
/// bottom of the waterfall; a click dismisses it. Clipping is not shown here but on the device
/// chip and in its menu, and a channel out of capture is a line in the inspector's identity.
struct NoticeStrip: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        if let e = session.lastError {
            line(e.message.isEmpty ? e.code : e.message, colour: Theme.recording) {
                session.clearError()
            }
        } else if let n = session.notice {
            line(n, colour: Theme.inkTertiary) { session.clearNotice() }
        }
    }

    private func line(_ text: String, colour: Color, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(Theme.Font.label).foregroundStyle(colour).lineLimit(2)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark").font(Theme.Font.closeGlyph) }
                .buttonStyle(.plain).foregroundStyle(Theme.inkFaint)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Theme.chrome.opacity(0.94))
        .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 1) }
    }
}
