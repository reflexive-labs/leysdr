// SPDX-License-Identifier: Apache-2.0

// The app's colour and type tokens: every value in docs/dev/app.md ("Palette and type"), and
// nothing a view invents. The names are the ones that section uses, so the doc and the code use the
// same names. The level ramp shares hue order with the terminal's (docs/dev/cli-style.md, "3a. The
// level ramp") and nothing else: this one runs from near-black to cream and assumes the app's own
// dark ground.

import AppKit
import Metal
import SwiftUI

enum Theme {
    // Grounds and chrome.
    static let groundHex: UInt32 = 0x0B0D0F
    static let ground = Color(hex: groundHex)
    /// `ground` for the waterfall's Metal view, which clears to it before the first row arrives.
    static var groundClearColor: MTLClearColor {
        let c = rgb(groundHex)
        return MTLClearColor(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: 1)
    }
    static let chrome = Color(hex: 0x17191C)
    static let panel = Color(hex: 0x101315)
    static let panelHeader = Color(hex: 0x0E1113)
    static let raised = Color(hex: 0x14181B)
    static let selected = Color(hex: 0x1A1E21)

    // Lines.
    static let hairline = Color(hex: 0x1C2125)
    static let border = Color(hex: 0x23282C)
    static let borderStrong = Color(hex: 0x2A3034)
    static let borderFocus = Color(hex: 0x3A4044)

    // Inks, brightest first.
    static let ink = Color(hex: 0xE7E9EA)
    static let inkSecondary = Color(hex: 0xC5CACD)
    static let inkTertiary = Color(hex: 0x9BA1A6)
    static let inkMuted = Color(hex: 0x7A8185)
    static let inkFaint = Color(hex: 0x6B7276)
    static let inkFaintest = Color(hex: 0x63696E)
    static let inkDisabled = Color(hex: 0x4A5054)
    /// A plan channel's tick on the band rail: fainter than a bookmark's `good` and than the
    /// tuned `accent`, so a plan reads as a grid under the marks and never as marks. No
    /// palette token is dimmer than `inkFaint` without being the disabled ink, so it is
    /// `inkFaint` at half strength; a guess until the Mac.
    static let planTick = inkFaint.opacity(0.5)
    /// A sweep hit's tick on the band rail (docs/design/channels.md, "Scan the band"): a mark,
    /// so brighter than the plan grid, and neither `good`, which is a bookmark, nor `accent`,
    /// which is the tuned channel and nothing else. `inkSecondary` is the brightest ink that is
    /// not a colour; a guess until the Mac.
    static let sweepTick = inkSecondary

    /// The tuned channel, and nothing else: the ramp's fifth stop is the same orange, so a second
    /// use of it would make the tuned channel unfindable.
    static let accent = Color(hex: 0xE8814A)
    /// Squelch open, a connected device, a bookmarked frequency.
    static let good = Color(hex: 0x2FB6A3)
    /// The device dot for an unplugged radio or no daemon; the waterfall's clipped-row marks and
    /// the gain slider's knob while the radio clips. The name is older than
    /// `accentRec`, which is the recording's colour; the two are never on one element
    /// (docs/dev/app.md, "Palette and type").
    static let recordingHex: UInt32 = 0xB8483C
    static let recording = Color(hex: recordingHex)
    /// `recording` as an RGB triple in [0, 1], for the waterfall shader's row marks.
    static var recordingRGB: SIMD3<Float> { rgb(recordingHex) }
    /// `accent-rec`, what is being kept: the Record transmissions switch's track while on, the
    /// log's live-row dot while a part is written, a recording bookmark's dot, the time gutter's
    /// kept bars and the Library rows' running dot. Nothing else, so red always means kept.
    static let accentRecHex: UInt32 = 0xE5484D
    static let accentRec = Color(hex: accentRecHex)
    /// A reading that needs attention but is not an alarm: off tune, overdeviating, the radio
    /// clipping, a channel outside the capture. The ramp's fourth stop, so it never competes
    /// with `accent` for the tuned channel.
    static let caution = Color(hex: 0xC9C06A)
    /// Where the daemon dropped samples inside a Library part (docs/design/recording.md, "Gaps"):
    /// the row's faint mark and the ticks on its level graph. `caution` at half strength, since a
    /// gap is worth seeing and is not an alarm; a guess until the Mac.
    static let gapMark = caution.opacity(0.5)
    /// The left end of the squelch meter's container, which fades from it to the ramp's first
    /// stop. Pure black, darker than `ground` and outside the palette's greys.
    static let meterWell = Color(hex: 0x000000)

    /// The level ramp's stops, cold to hot: floor to full scale. `level(_:)` interpolates for
    /// SwiftUI-drawn meters; the waterfall shader gets the same stops as floats.
    static let levelStopsHex: [UInt32] = [
        0x10262B, 0x14555A, 0x2FB6A3, 0xC9C06A, 0xE8814A, 0xF6E6DA,
    ]
    static let levelStops: [Color] = levelStopsHex.map { Color(hex: $0) }

    /// The ramp as RGB triples in [0, 1], for the shader's uniforms.
    static var levelStopsRGB: [SIMD3<Float>] { levelStopsHex.map(rgb) }

    private static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(
            Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255,
            Float(hex & 0xFF) / 255)
    }

    /// The ramp at `frac` in [0, 1], interpolated between stops. A chart sets its own cold end
    /// (the noise line) and hot end.
    static func level(_ frac: Double) -> Color {
        // A meter with nothing measured yet hands over NaN, which clamps to itself and traps in
        // `Int(_:)`; a missing reading is drawn at the cold end.
        guard frac.isFinite else { return levelStops[0] }
        let stops = levelStopsRGB
        let x = frac.clamped(to: 0...1) * Double(stops.count - 1)
        let i = min(Int(x), stops.count - 2)
        let t = Float(x - Double(i))
        let c = stops[i] + (stops[i + 1] - stops[i]) * t
        return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
    }

    // Type. SF for the interface, SF Mono for anything compared digit by digit; every number
    // that changes while you watch it is tabular.
    enum Font {
        /// The tuned frequency in the transport field.
        static let frequency = SwiftUI.Font.system(size: 29, weight: .medium, design: .monospaced)
            .monospacedDigit()
        /// The channel's name at the top of the inspector: the only text in the window that is
        /// a name rather than a number, tracked by `Theme.nameTracking`. The design sets it in
        /// Space Grotesk; no font is bundled (docs/dev/app.md, "Palette and type"), so it is
        /// SF at the same size and weight.
        static let name = SwiftUI.Font.system(size: 21, weight: .medium)
        static let body = SwiftUI.Font.system(size: 13)
        /// The assistant's reply and your message in its panel, with `Theme.replyLeading` between
        /// lines.
        static let reply = SwiftUI.Font.system(size: 13)
        static let label = SwiftUI.Font.system(size: 12.5)
        /// `label` in mono: a frequency standing where a name would, the Library's title
        /// for a channel with no bookmark.
        static let labelMono = SwiftUI.Font.system(size: 12.5, design: .monospaced)
            .monospacedDigit()
        /// A view's own headline: the band rail's band name, the empty-state headline.
        static let title = SwiftUI.Font.system(size: 15, weight: .medium)
        /// A popover's header: the device menu's, smaller than `title` because it sits over a
        /// control rather than the window.
        static let menuTitle = SwiftUI.Font.system(size: 13, weight: .medium)
        /// A value beside a label.
        static let value = SwiftUI.Font.system(size: 11, design: .monospaced).monospacedDigit()
        static let valueSmall = SwiftUI.Font.system(size: 10.5, design: .monospaced)
            .monospacedDigit()
        /// A section header: uppercase, tracked (`Theme.sectionTracking`).
        static let section = SwiftUI.Font.system(size: 9.5, weight: .medium, design: .monospaced)
        /// A table's column head over mono rows: the inspector's log.
        static let columnHead = SwiftUI.Font.system(
            size: 8.5, weight: .medium, design: .monospaced)
        static let footnote = SwiftUI.Font.system(size: footnoteSize)
        /// `footnote`'s size, for measuring a column of it (`Layout.decoderKindColumn`).
        static let footnoteSize: CGFloat = 10.5
        /// A clause under a sentence, or a condition line under the identity's frequency.
        static let aside = SwiftUI.Font.system(size: 11.5)
        /// The play and stop glyphs in a kept row's ring, the player's ⏮ and ⏭, and a disclosure
        /// or pop-up chevron.
        static let glyph = SwiftUI.Font.system(size: 8, weight: .semibold)
        /// The glyph in the transport bar's 44 pt circle: the speaker in the Radio, the player's
        /// ▶ and ⏸.
        static let transportGlyph = SwiftUI.Font.system(size: 16, weight: .bold)
        /// The arrows on the band rail that point at a band off its edge.
        static let arrowGlyph = SwiftUI.Font.system(size: 6)
        /// The × that dismisses a banner or a note.
        static let closeGlyph = SwiftUI.Font.system(size: 9)
        /// The spectrum's max hold checkbox.
        static let checkGlyph = SwiftUI.Font.system(size: 9)
        /// The magnifying glass at the head of a search or filter field.
        static let fieldGlyph = SwiftUI.Font.system(size: 10)
        /// The symbol in a small square button: add a bookmark, zoom the band rail.
        static let buttonGlyph = SwiftUI.Font.system(size: 10, weight: .semibold)
        /// The symbol at the head of an open band's action row in the sidebar (Scan band,
        /// Channels), centred where a bookmark row draws its dot.
        static let rowGlyph = SwiftUI.Font.system(size: 10)
        /// The pencil that edits the channel's name in the inspector.
        static let editGlyph = SwiftUI.Font.system(size: 11)
        /// A button in a panel's header: the assistant's new conversation.
        static let panelGlyph = SwiftUI.Font.system(size: 12)
        /// A toolbar button that shows or hides a panel: the inspector, the assistant.
        static let toolbarGlyph = SwiftUI.Font.system(size: 13, weight: .medium)
        /// ⏸ or ▶ in the Library's playing row's 28 pt circle.
        static let playingGlyph = SwiftUI.Font.system(size: 10, weight: .bold)
    }

    /// `0.14em` at 9.5 pt.
    static let sectionTracking: CGFloat = 9.5 * 0.14
    /// `-0.02em` at 29 pt.
    static let frequencyTracking: CGFloat = 29 * -0.02
    /// `-0.015em` at 21 pt, the channel's name.
    static let nameTracking: CGFloat = 21 * -0.015
    /// The extra leading between the lines of `Font.reply`.
    static let replyLeading: CGFloat = 3

    // Layout, from the design's window: ratios of a 1360×820 design, fixed where it says so.
    enum Layout {
        /// A plain text field's height in `Font.label` and in `Font.value`: their lines' heights,
        /// set rather than left to the field. Left to themselves the heights swapped on some
        /// launches, the filter field 13 pt and the inspector's Tone and Note 15 pt, as if an
        /// AppKit field made for one font had been reused for the other and kept its height, and
        /// the rows under them moved.
        static let labelFieldHeight: CGFloat = 15
        static let valueFieldHeight: CGFloat = 13
        static let sidebarWidth: CGFloat = 236
        static let bandRailHeight: CGFloat = 40
        static let spectrumHeight: CGFloat = 150
        static let transportHeight: CGFloat = 88
        /// The transport bar's circle, the speaker in the Radio and ▶/■ in the Library's player.
        static let transportButton: CGFloat = 44
        /// The player's words beside its buttons: wide enough for `GMRS CH3 · Yesterday` in
        /// `Font.label` and `14:03:20 · part 11 of 11` in `Font.value` (a guess until the Mac); a
        /// longer title truncates.
        static let playerWordsWidth: CGFloat = 220
        /// The inspector, fixed on the right; the window works without it.
        static let inspectorWidth: CGFloat = 312
        static let inspectorHeaderHeight: CGFloat = 36
        /// The window's narrowest, with the sidebar and the inspector; the assistant's column
        /// adds its own width to it while it shows.
        static let windowMinWidth: CGFloat = 900
        /// The assistant's panel, fixed beside the inspector; the window works without it. Wide
        /// enough for a step's tool, its arguments and its state word at `Font.value`; a guess
        /// until the Mac.
        static let assistantPanel: CGFloat = 320
        /// The column's one left edge, and its right: the header, the transcript, a step and its
        /// opened body, a card, the token line and the field all start this far in.
        static let assistantInset: CGFloat = 16
        /// The automations docked in the assistant's column: past this many rows they scroll,
        /// in a box this tall (three rows and part of a fourth).
        static let assistantAutomationRows = 3
        static let assistantAutomationsHeight: CGFloat = 190
        /// The space between two exchanges: after the assistant's reply, before your next message.
        static let assistantTurnGap: CGFloat = 14
        /// The space inside an exchange: your message to the steps, a step to the next, the steps
        /// to the reply.
        static let assistantInTurnGap: CGFloat = 6
        /// Your message's bubble at its widest: about 80 % of the 288 pt between the insets.
        static let assistantBubbleMaxWidth: CGFloat = 230
        /// The text inside your message's bubble, from its edges.
        static let assistantBubblePaddingH: CGFloat = 10
        static let assistantBubblePaddingV: CGFloat = 6
        /// The corners of your message's bubble, a question card and the field.
        static let assistantRadius: CGFloat = 6
        /// Inside the field's box and an opened step's.
        static let assistantBoxPadding: CGFloat = 8
        /// The corners of an opened step's box.
        static let assistantBoxRadius: CGFloat = 4
        /// An opened step's box at its tallest: twelve lines of `Font.valueSmall` (13 pt each)
        /// and its padding. A longer body scrolls inside it.
        static let assistantStepBodyMaxHeight: CGFloat = 172
        /// Inside a question card.
        static let assistantCardPadding: CGFloat = 12
        /// The field's block above and below: the token line, the field and the line under it.
        static let assistantFooterPadding: CGFloat = 12
        /// The filled button's text from its edges, and its corners: a card's Allow.
        static let assistantButtonPaddingH: CGFloat = 10
        static let assistantButtonPaddingV: CGFloat = 3
        static let assistantButtonRadius: CGFloat = 5
        /// The inspector's reading rows are four fixed columns (label, meter, word, number), so
        /// no meter or number moves when a word beside it changes. The label column is 62 pt,
        /// narrower than the design's 74, to make room for the number; `Deviation`, the longest
        /// label, is about 54 pt at `Font.label`.
        static let readingLabelWidth: CGFloat = 62
        static let readingMeterWidth: CGFloat = 72
        /// The gap between a reading's meter and its word.
        static let readingWordGap: CGFloat = 10
        /// Wide enough for `+1.2 kHz` in `Font.value`, the longest number a reading prints.
        static let readingNumberWidth: CGFloat = 54
        /// The heard tone beside a bookmark's Tone field, wide enough for `heard DCS 023N` in
        /// `Font.valueSmall`, and that wide with no tone heard, so the field does not change width
        /// when the first one is.
        static let heardToneWidth: CGFloat = 104
        /// The day over the transmissions log, wide enough for `yesterday` and `Wednesday` in
        /// `Font.columnHead`.
        static let logDayWidth: CGFloat = 64
        /// A meter's track (`MeterTrack`), and the height of its ticks and needle, which is the
        /// meter's own height.
        static let meterTrackHeight: CGFloat = 6
        static let meterMarkHeight: CGFloat = 10
        /// The log's fixed columns; signal fills the rest.
        static let logTimeWidth: CGFloat = 52
        static let logLengthWidth: CGFloat = 40
        /// The least space between the length and the signal or entry's name, which a long name
        /// is cut to keep (`3.4 s  Club repeater · PL 127.3`).
        static let logColumnGap: CGFloat = 8
        /// One log row, fixed so the log can count how many fit in the height it is given.
        static let logRowHeight: CGFloat = 19
        /// The log's trailing column: a kept row's ring, the live row's dot, or nothing.
        static let logPlayWidth: CGFloat = 20
        /// The ring round a kept row's play or stop glyph.
        static let logRingSize: CGFloat = 18
        /// The line along a playing row's bottom, as far as the clip has played.
        static let logProgressHeight: CGFloat = 2
        /// The `accentRec` bar at the left edge of a row a recording's switch cut, in the row's
        /// leading padding, and how far in from the row's edge it sits.
        static let logMarkerWidth: CGFloat = 2
        static let logMarkerInset: CGFloat = 2
        /// The `accentRec` dot: the live row's while a part is written, a recording bookmark's.
        static let recordingDot: CGFloat = 6
        /// A sidebar row's dot, the size the bookmark rows draw theirs.
        static let sidebarDot: CGFloat = 6
        /// A recording bookmark's dot to the frequency beside it.
        static let bookmarkDotGap: CGFloat = 6
        /// How far a band row's contents (its bookmarks, `Channels…`) sit in from the band's
        /// name (docs/design/channels.md, "Bands are the spine of the sidebar"); a guess until
        /// the Mac.
        static let sidebarIndent: CGFloat = 12
        /// The plan picker (the same design section): its width, one row's height and how many
        /// rows show before it scrolls (about twelve, the design's number).
        static let pickerWidth: CGFloat = 300
        static let pickerRowHeight: CGFloat = 24
        static let pickerRows = 12
        /// A plan tick on the rail is 1 pt wide; the pointer gets this much either side of it.
        static let planTickHit: CGFloat = 7
        /// The waterfall's time gutter at its right, on `panel`, about 64 pt in the design. The
        /// 1 pt hairline beside it is extra.
        static let waterfallGutterWidth: CGFloat = 64
        /// The kept bars at the gutter's left edge, and the tick spacing down it.
        static let keptBarWidth: CGFloat = 3
        static let gutterTickSeconds = 10
        /// A waterfall tag (DA-9): the dot on its frequency and the name's height.
        static let waterfallTagDot: CGFloat = 4
        static let waterfallTagHeight: CGFloat = 14
        /// The store footer's bar at the sidebar's foot.
        static let storeBarHeight: CGFloat = 3
        /// The Library's channel page: its header is 56 pt, as the design specifies; the page's
        /// side and bottom inset and the gap above a day's head were read off the design's
        /// picture (1.31 device pixels a point there).
        static let pageHeaderHeight: CGFloat = 56
        static let pageInset: CGFloat = 24
        static let pageDayGap: CGFloat = 20
        /// The page's rows. The design gives the ring (18 pt), the playing circle (28 pt), the
        /// bracket's 12 pt column, the 10 pt gap between recordings, the level graph's 14 pt, the
        /// strip's 6 pt track and its 2 pt marks; the row's height and inset, the column widths,
        /// the bars' width and pitch and the strip's mark height are read off the design's picture
        /// and are guesses until the Mac. The ring column is the playing circle's width, so the
        /// times do not move when a row starts playing.
        static let partRowHeight: CGFloat = 30
        static let partRowInset: CGFloat = 8
        static let partRowRadius: CGFloat = 6
        static let playingRingSize: CGFloat = 28
        static let ringColumnWidth: CGFloat = playingRingSize
        static let bracketColumnWidth: CGFloat = 12
        /// The bracket's line, and how far below the row's top (and above its bottom) it starts
        /// on a recording's first and last rows: the top of the words in `Font.value` in a 30 pt
        /// row.
        static let bracketWidth: CGFloat = 2
        static let bracketTextInset: CGFloat = 8
        static let recordingGap: CGFloat = 10
        /// Wide enough for `14:03:03` and `part 11` in `Font.value`, and for `25 s`.
        static let startsWidth: CGFloat = 72
        static let lengthWidth: CGFloat = 52
        /// Wide enough for `−60.0 dBFS` and `372 KB`, right-aligned.
        static let peakWidth: CGFloat = 84
        static let sizeWidth: CGFloat = 64
        /// A level graph's bar and the distance from one to the next: 40 columns are 160 pt.
        static let levelGraphHeight: CGFloat = 14
        static let levelBarWidth: CGFloat = 2
        static let levelBarPitch: CGFloat = 4
        /// A column at the floor is still drawn, so a silent stretch shows the part's length.
        static let levelBarMinHeight: CGFloat = 2
        /// A part's dropped-samples mark beside its length, the space before it, and the tick
        /// across its level graph at each gap.
        static let gapMarkSize: CGFloat = 4
        static let gapMarkGap: CGFloat = 4
        static let gapTickWidth: CGFloat = 1
        /// The day's 24-hour strip: the track, a part's mark (the track is centred on it), the
        /// gap to the hour labels under it, and the whole strip with the labels.
        static let stripTrackHeight: CGFloat = 6
        static let stripMarkWidth: CGFloat = 2
        static let stripMarkHeight: CGFloat = 10
        static let stripLabelGap: CGFloat = 3
        static let stripHeight: CGFloat = 24
        /// An EARLIER line's day name column, wide enough for `Wednesday` and `12 Sep`.
        static let earlierDayWidth: CGFloat = 120
        /// A part's speech lines: indented to the row's `STARTS` column, the gap between two
        /// lines and inside one, a line's corners when it is selected or playing, and a callsign
        /// chip's padding and corners. Guesses until the Mac.
        static let speechIndent: CGFloat = partRowInset + ringColumnWidth + bracketColumnWidth
        static let speechLineGap: CGFloat = 2
        static let speechLinePaddingY: CGFloat = 4
        static let speechLinePaddingX: CGFloat = 6
        static let speechLineRadius: CGFloat = 4
        static let chipPaddingX: CGFloat = 5
        static let chipPaddingY: CGFloat = 1
        static let chipRadius: CGFloat = 3
        /// The Transcribe again sheet's width.
        static let transcribeSheetWidth: CGFloat = 380
        /// The Notify Me… sheet's width, and its radius field's beside the place.
        static let watchSheetWidth: CGFloat = 420
        static let watchRadiusWidth: CGFloat = 90
        /// The player's progress track, and the inspector's tables' label column at the reading
        /// rows' 62 pt so the two panels line up.
        static let partProgressHeight: CGFloat = 3
        static let partTableLabelWidth: CGFloat = readingLabelWidth
        /// The place switch: the control's 6 pt corners, and how far inside its stroke the selected
        /// segment's ground sits, its corners smaller by the same amount so the two curves stay
        /// parallel and the segment reads as raised.
        static let placeSwitchRadius: CGFloat = 6
        static let placeSwitchInset: CGFloat = 2
        /// The inspector's audio ladder: a 64 pt plot beside a 22 pt dB gutter, eleven 14 pt bars
        /// in 22 pt slots with a gap before rms and peak, 272 pt in all inside the panel's 280. The
        /// rows under the plot are the labels and the meter's two numbers.
        static let audioPlotHeight: CGFloat = 64
        static let audioGutterWidth: CGFloat = 22
        static let audioBarWidth: CGFloat = 14
        static let audioSlotWidth: CGFloat = 22
        static let audioPairGap: CGFloat = 8
        static let audioCapHeight: CGFloat = 1.5
        static let audioLabelHeight: CGFloat = 14
        static let audioNumberHeight: CGFloat = 13
        static let defaultWindow = CGSize(width: 1360, height: 820)
        /// The Settings window: wide enough for the usage table's nine columns at `value`'s size,
        /// tall enough for the three AI groups without a scroll on a 13-inch display.
        static let settingsWindow = CGSize(width: 680, height: 640)
        /// The gap between two groups of a Settings pane, and between two rows inside one.
        static let settingsGroupGap: CGFloat = 22
        static let settingsRowGap: CGFloat = 10
        /// The Add form's labels sit in one column this wide, so the fields line up.
        static let settingsLabelWidth: CGFloat = 72
        /// The feature rows' two pickers.
        static let settingsPickerWidth: CGFloat = 190
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

/// A section header in the design's style: uppercase, small, tracked, faint.
struct SectionHeader: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(Theme.Font.section)
            .tracking(Theme.sectionTracking)
            .foregroundStyle(Theme.inkFaint)
    }
}

// The brand: the two files in docs/design/brand, drawn in code
// by `BrandMark` and `SplashView`. Every size below is read off those SVGs.
extension Theme.Font {
    /// `leyline` on the splash: Space Grotesk 62 medium in `leyline-splash.svg`, SF here because
    /// no font is bundled (docs/dev/app.md, "Palette and type"), tracked by
    /// `Theme.wordmarkTracking`.
    static let wordmark = SwiftUI.Font.system(size: 62, weight: .medium)
    /// `SOFTWARE DEFINED RADIO` under it: Space Mono 11 in the SVG, SF Mono here, tracked by
    /// `Theme.taglineTracking`.
    static let tagline = SwiftUI.Font.system(size: 11, design: .monospaced)
}

extension Theme {
    /// The SVG's `letter-spacing="-2.48"`: `-0.04em` at 62 pt.
    static let wordmarkTracking: CGFloat = 62 * -0.04
    /// The SVG's `letter-spacing="4.62"`: `0.42em` at 11 pt.
    static let taglineTracking: CGFloat = 11 * 0.42

    /// How long each step of the first window's splash takes, in seconds.
    enum Motion {
        /// The mark, the wordmark and the line fading in.
        static let splashFadeIn: Double = 0.4
        /// The splash stays at least this long from its first frame, then until the daemon is
        /// live, and never longer than `splashMaxHold`.
        static let splashMinHold: Double = 1.2
        static let splashMaxHold: Double = 2.0
        /// How often the hold looks at whether the daemon is live.
        static let splashLivePoll: Double = 0.05
        /// The exit, ease-in-out: the words fade, the ripple, the mark's flight to the title bar
        /// and the sweep that reveals the window.
        static let splashExit: Double = 0.7
        /// The whole exit with Reduce Motion on: a cross-fade.
        static let splashReducedFade: Double = 0.3
    }
}

extension Theme.Layout {
    /// The mark in the toolbar (`leyline-mark.svg`, a 13-unit box: ring r 5.9 with a 1.2 stroke,
    /// dot r 1.5), and the gap from it to `Leyline`.
    static let brandMarkSize: CGFloat = 13
    static let brandMarkLine: CGFloat = 1.2
    static let brandMarkDot: CGFloat = 1.5
    static let brandTitleGap: CGFloat = 7
    /// The splash's mark (`leyline-splash.svg`, a 26-unit box: ring r 12.25 with a 1.5 stroke,
    /// dot r 3, the dot at the toolbar mark's proportion).
    static let splashMarkSize: CGFloat = 26
    static let splashMarkLine: CGFloat = 1.5
    /// The mark to the wordmark (x 171 to 189 in the SVG), and the mark's centre above the
    /// wordmark's baseline (y 87 against 97).
    static let splashMarkGap: CGFloat = 18
    static let splashMarkRaise: CGFloat = 10
    /// The tagline's baseline below the wordmark's (y 140 against 97).
    static let splashLineDrop: CGFloat = 43
    /// The two rules beside the tagline: 56 long, their centres 167 either side of the
    /// composition's centre (x 61 to 117 and 395 to 451 about 256), 4 above the tagline's
    /// baseline (y 136 against 140).
    static let splashRuleLength: CGFloat = 56
    static let splashRuleOffset: CGFloat = 167
    static let splashRuleRaise: CGFloat = 4
    /// The soft edge of the sweep that reveals the window, as a fraction of its height. A guess
    /// until the Mac.
    static let splashSweepEdge: CGFloat = 0.2
}

extension Theme.Layout {
    /// The Decoders place (`DecodersView.swift`). A sidebar row's symbol column, and a running
    /// job's line indented under it.
    static let decoderSymbolWidth: CGFloat = 18
    static let decoderJobIndent: CGFloat = 26
    /// The page header's icon buttons, the bell and Stop: their symbol's square, a line of the
    /// header's words high, so each is as tall as Start beside them whatever its symbol.
    static let decoderHeaderIcon: CGFloat = 16
    /// The log's rows: the time, the transmitter and the kind columns before the summary.
    static let decoderRowHeight: CGFloat = 22
    /// A log row that continues the one above it (`DecoderPages.continuations`): the line's
    /// own height and a little, so the pieces of one transmission sit as lines of a paragraph.
    static let decoderContinuationRowHeight: CGFloat = 17
    static let decoderTimeWidth: CGFloat = 64
    static let decoderNameWidth: CGFloat = 132
    /// The kind column's widest: a kind longer than this is cut.
    static let decoderKindWidth: CGFloat = 96

    /// The kind among `kinds` that is widest in `Font.footnote`, and the kind column's width:
    /// that kind's, so the summary starts where the longest kind ends, up to `decoderKindWidth`.
    /// An empty kind is not measured: with no other, there is no column (nil and 0).
    static func decoderKindColumn(_ kinds: Set<String>) -> (widest: String?, width: CGFloat) {
        let font = NSFont.systemFont(ofSize: Theme.Font.footnoteSize)
        let measured = kinds.filter { !$0.isEmpty }.map { k in
            (k, (k as NSString).size(withAttributes: [.font: font]).width)
        }
        guard let widest = measured.max(by: { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 > $1.0 }) else {
            return (nil, 0)
        }
        return (widest.0, min(decoderKindWidth, widest.1.rounded(.up) + 1))
    }
    /// The transmitter table's columns: the name, one per display column, how often and when.
    static let decoderTableNameWidth: CGFloat = 150
    static let decoderTableColumnWidth: CGFloat = 96
    static let decoderTableCountWidth: CGFloat = 52
    static let decoderTableTimeWidth: CGFloat = 70
    /// More than the column gap before a flush-left column after a flush-right one (the clock
    /// after `SEEN`'s count), so the two do not run together.
    static let decoderTableTimeGap: CGFloat = 12
    /// The inspector's labels, in a column as wide as the widest a shipped manifest gives
    /// ("Centre frequency", 102 pt in `label`) and the gap after it, and the least gap between
    /// a label and its value: a longer label is cut in the middle short of it.
    static let decoderFieldLabelWidth: CGFloat = 110
    static let decoderFieldNameGap: CGFloat = 8
    /// The transmitter's name box's inner padding, taken off its label so the field starts in
    /// the inspector's value column.
    static let decoderNameBoxInset: CGFloat = 8
    /// An alert in effect above the log: its padding and corners.
    static let decoderAlertPadding: CGFloat = 10
    static let decoderAlertRadius: CGFloat = 6
    /// The tab switch's row under the page's header.
    static let decoderTabBarHeight: CGFloat = 40
    /// The map: a transmitter's marker, the selected one's ring, a trail's width, the gap from the
    /// marker to its name, and the staged canvas's margin round the transmitters it frames.
    /// Guesses until the Mac.
    static let mapMarkerSize: CGFloat = 14
    static let mapSelectedRing: CGFloat = 22
    static let mapTrailWidth: CGFloat = 1.5
    static let mapLabelGap: CGFloat = 4
    static let mapCanvasInset: CGFloat = 48
    /// Room on the canvas's right for a name drawn beside the rightmost marker.
    static let mapLabelRoom: CGFloat = 72
    /// The staged map's graticule: a line every this many degrees.
    static let mapGraticuleDegrees: Double = 0.1
    /// Fit All in the map's corner, as Apple Maps sizes its controls: its side, corners, and its
    /// inset from the map's edges.
    static let mapControlSize: CGFloat = 28
    static let mapControlRadius: CGFloat = 6
    static let mapControlInset: CGFloat = 10
}

extension Theme {
    /// The Decoders place's map: a transmitter's marker, the selected one's, a trail, and the
    /// staged canvas's graticule; an alert in effect is `caution` on `alertGround`.
    static let mapMarker = inkSecondary
    static let mapSelected = accent
    static let mapTrail = inkFaint.opacity(0.7)
    static let mapGraticule = hairline
    /// A transmitter quiet for half its silence window: its marker and name at this opacity, its
    /// trail in `mapTrailFaded`.
    static let mapFadedOpacity: Double = 0.4
    static let mapTrailFaded = inkFaint.opacity(0.3)
    /// The camera's move when the map zooms out to hold a transmitter, or on Fit All.
    static let mapCameraMove = Animation.easeInOut(duration: 0.6)
    static let alertGround = caution.opacity(0.12)
}

extension Theme.Font {
    /// The map's transmitter names, and its marker glyph.
    static let mapLabel = SwiftUI.Font.system(size: 10.5, weight: .medium)
    static let mapGlyph = SwiftUI.Font.system(size: 12, weight: .semibold)
    /// Fit All's glyph in the map's corner.
    static let mapControl = SwiftUI.Font.system(size: 12, weight: .medium)
    /// A decoder's symbol in the sidebar, and in the page's header.
    static let decoderGlyph = SwiftUI.Font.system(size: 13)
    static let decoderTitleGlyph = SwiftUI.Font.system(size: 18)
}
