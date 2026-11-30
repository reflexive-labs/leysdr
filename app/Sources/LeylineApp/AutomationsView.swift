// SPDX-License-Identifier: Apache-2.0

// The Radio sidebar's automations (docs/plans/automation.md, AU-4), under the running decoders'
// rows: a head, then a row per automation the daemon keeps, whoever made it. A row is its name,
// what it waits for and what it does in one line, and how often it has fired and when it fires
// next, with a stop that cancels it in the daemon. A row whose conversation waits on a question
// says so in `caution`, and a click opens the assistant's panel on that conversation. One that
// ended in the last few minutes stays, dim, with why, then drops out; a periodic redraw moves the
// times on and lets it go. The words are `AutomationRow`'s; nothing shows while there are none.

import LeylineClient
import SwiftUI

struct AutomationRowsView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        // Every 15 s: the next and last times are to the minute, and an ended row's few minutes
        // run out with no event to redraw it.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let rows = session.automationRows(now: context.date)
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    SectionHeader(text: "Automations")
                        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                        AutomationRowView(row: row, identifier: "sidebar.automation.\(i)")
                    }
                }
                .padding(.bottom, 6)
                .identifiedGroup("sidebar.automations")
            }
        }
    }
}

/// One automation: its symbol, its name, its line, and its counts or what it is waiting on, with
/// Stop at the right while it runs. Its Stop is `<identifier>.stop`.
struct AutomationRowView: View {
    @Environment(AppSession.self) private var session
    let row: AutomationRow
    let identifier: String

    var body: some View {
        let asks = row.status == .asks
        let caution = asks || row.status == .radioWaits
        let content = HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Hidden from accessibility, as the row's label says what it is: an SF Symbol's own
            // label differs between macOS releases.
            Image(systemName: row.symbol)
                .font(Theme.Font.rowGlyph)
                .foregroundStyle(
                    row.isEnded ? Theme.inkFaintest : caution ? Theme.caution : Theme.good
                )
                .frame(width: Theme.Layout.decoderSymbolWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                // Stop sits on the name's line, so the lines under it run to the row's edge:
                // beside the whole column it wrapped "Every hour · wakes the assistant".
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(row.name).font(Theme.Font.label)
                        .foregroundStyle(row.isEnded ? Theme.inkFaint : Theme.inkSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !row.isEnded { stop }
                }
                Text(row.line).font(Theme.Font.footnote)
                    .foregroundStyle(row.isEnded ? Theme.inkFaintest : Theme.inkTertiary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    // A recording running is kept, so its dot is the kept red.
                    if row.isRecording {
                        Image(systemName: "circle.fill").font(Theme.Font.arrowGlyph)
                            .foregroundStyle(Theme.accentRec)
                            .accessibilityHidden(true)
                    }
                    // Two lines, as the line above: "listening and recording on channel 1" cut
                    // to one lost the channel, the part that says where.
                    Text(row.statusWords ?? row.fired).font(Theme.Font.footnote)
                        .foregroundStyle(statusInk(caution: caution))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    if row.recordingsWords != nil {
                        Spacer(minLength: 4)
                        recordings
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        .help(asks ? "\(row.detail) Click to answer it in the assistant." : row.detail)
        if asks {
            content
                .contentShape(Rectangle())
                .onTapGesture { session.openConversation(of: row) }
                .pressableGroup(identifier) { session.openConversation(of: row) }
                .accessibilityLabel("\(row.name), \(row.line), \(AutomationRow.asksWords)")
        } else {
            content
                .identifiedGroup(identifier)
                .accessibilityLabel("\(row.name), \(row.line), \(row.statusWords ?? row.fired)")
        }
    }

    /// The status line's ink: caution while it waits on you or on the radio, `good` while it is
    /// on a carrier (live, as an open squelch is), dim once ended.
    private func statusInk(caution: Bool) -> Color {
        if caution { return Theme.caution }
        if row.isEnded { return Theme.inkFaintest }
        if row.carrier != nil || row.isRecording { return Theme.good }
        return Theme.inkFaint
    }

    /// How many recordings it made, as a small button that opens the Library on the newest:
    /// `<identifier>.recordings`.
    private var recordings: some View {
        Button {
            session.openNewestRecording(of: row)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "recordingtape").font(Theme.Font.rowGlyph)
                    .accessibilityHidden(true)
                Text("\(row.recordings.count)").font(Theme.Font.footnote)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.inkTertiary)
        .help("\(row.recordingsWords ?? ""): click to open the newest in the Library")
        .accessibilityLabel(row.recordingsWords ?? "")
        .accessibilityIdentifier("\(identifier).recordings")
    }

    /// An icon, as a watch's Stop is; the label and tooltip say Stop.
    private var stop: some View {
        Button {
            Task { await session.cancelAutomation(row) }
        } label: {
            Image(systemName: "stop.fill").font(Theme.Font.buttonGlyph)
                .frame(minWidth: 24, minHeight: 13).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.inkTertiary)
        .help("Stop: it fires no more")
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("\(identifier).stop")
    }
}
