# App internals

How the Mac app is structured and tested, for anyone changing it. The app is a
peer client of the daemon over the same contract `ley` speaks (`AGENTS.md`, invariant 1); this
page is the contract for the Swift side of that, as `engine-internals.md` is for the daemon and
`cli-style.md` for `ley`. The plan, with what is built and what is next, is
`../plans/app.md`; user-level acceptance criteria are in `../plans/user-stories.md`.

## Module map

One SwiftPM package at `app/`, beside the engine's and never inside it:

| target | what | builds on |
|---|---|---|
| `LeylineClient` | the client façade: identity, the connection, the state mirror, the write coalescer, the stream decoders, errors; the session's state machines, which hold no I/O so the Linux tests reach them (`HeldObject.swift`: the window's capture and channel until the mirror carries them; `RetuneQueue.swift`: one centre move at a time; `PartPlayback.swift`: the window's playback of a recorded part and Play all's queue); the bands seed file and the bookmarks store (`Bands.swift`, `Bookmarks.swift`); the folds over rows that `ley` already applies (`SpectrumFold.swift`: median floor, the peak rule, the auto squelch, max hold); the named failure states and the hold on them (`FailureState.swift`), and which waterfall rows were captured while the radio clipped and which a recording's parts hold (`ClippedRows.swift`); the transmissions log, one per frequency for the session, and the sample clock (`Transmissions.swift`, `SampleClock.swift`); the audio ladder's bands, scale and ballistics (`AudioLevels.swift`); the view the charts show and the band rail's thumb, zoom steps, drag and nearest tick (`ViewWindow.swift`); recordings: the manifest reader, the part-to-transmission match, the window's `RecordConfig`, the switch's job and status line, the question before a move off a recording, a listing's summary, the Library's channel rows and search, the store footer's words and the day words (`Recordings.swift`); the channel page's cards, day groups and chips, the inspector's words for a part, the player's words and its previous and next part, the delete words and Play all's queue (`RecordingPages.swift`); a staged run's stage file and regions file (`ShotStage.swift`); the daemon's launch agent as the app owns it, which holds the decisions without ServiceManagement: what to do per `SMAppService` status, the Login Items words, and whether the daemon runs the bundle's build after an update (`DaemonAgent.swift`); the CLI link's path checks and restricted install command (`CommandLineTool.swift`); when the updater starts (`AppUpdates.swift`); Settings, AI as words: the key rows, the feature rows with what each choice sends to which host, the usage fold by UTC day and month, whether any AI feature can run, and the providers the pane offers (`AISettings.swift`); speech records folded onto a recording's parts and overs, one over's sample range, the search by words, the text and SRT exports and the transcription job (`SpeechRecords.swift`); the assistant panel's rows, usage line and failure words (`AssistantModels.swift`), its view tools and their parsing (`AssistantViewTools.swift`), its side of one conversation and the view tool executor's protocol (`AssistantController.swift`), and who changed the tuned channel last (`ChangeNote.swift`); the rule that has the window follow a channel another client makes on its capture (`ChannelFollow.swift`); decoders: the display template renderer and the client's own line for a record (`DisplayTemplate.swift`), the entity fold with its trails (`EntityTable.swift`), a decoder page's records and fold kept for the session (`DecoderFold.swift`) and the map's camera rule (`MapFraming.swift`), the daemon's plan for a decoder in words (`DecoderPlacement.swift`), and claims named for it and the inspector (`ClaimWords.swift`), the Decoders place's tabs, jobs, record log, alerts and inspector words (`DecoderPages.swift`), the Radio's rows of running decoders and the waterfall's tags of what they hear (`WaterfallTags.swift`), the Radio's rows of automations (`AutomationRows.swift`), the note card on an assistant's step (`NoteCard.swift`), the labels file (`Labels.swift`), a watch's predicate as `ley watch` builds it and its condition in words (`Watches.swift`), and Decode With's decoders, job and count (`RecordingDecodes.swift`) | macOS and Linux |
| `LeylineApp` | the SwiftUI app: `AppSession` (the composition root: the mirror copied, the selection, the façade's state machines it owns, every action), the feeds (`SpectrumFeed`; `ChannelTelemetryFeed`, the tuned channel's meter, squelch edges and tones; `CaptureLevelFeed`, the radio's clipping count; `AudioLevelsFeed`, the tuned channel's audio spectrum in octave bands), the views (sidebar, band rail, spectrum, the Metal waterfall with its shader as source, the mouse both charts share in `ChartMouse.swift`, transport bar, device menu), the inspector (`InspectorView.swift`, `InspectorGroups.swift`, `AudioLevelsView.swift`), recording from the window (the log's Record transmissions switch and kept rows, the bookmark dot, the waterfall's time gutter and kept bars, the volume caption, the retune question, the File items), the window's three places (`MainWindow.swift`: the toolbar's `Radio \| Library \| Decoders` switch and the three bodies; the Library in `LibraryView.swift`, its sidebar, store footer and inspector, with the channel page in `RecordingsPage.swift`, the inspector on a part in `PartInspector.swift`, the player in `PlayerBar.swift` and the speech lines and their actions in `SpeechViews.swift`; Decoders in `DecodersView.swift`, its state in `DecoderSession.swift`, the inspector in `DecoderInspector.swift` and the map in `DecoderMap.swift`; the Radio's decoder rows and waterfall tags in `DecodedNames.swift`), a staged run (`Staging.swift`, "Staged runs" below), the calls behind `DaemonAgent`'s decisions (`EngineAgent.swift`: `SMAppService` registration and status, opening Login Items, `launchctl kickstart -k`), the CLI link's administrator request and result dialogs (`CommandLineInstaller.swift`), Sparkle's updater and the Check for Updates… menu item (`Updater.swift`), the Settings window and its AI pane (`SettingsView.swift`, `AISettingsView.swift`; "Settings" below), the assistant's panel (`AssistantPanel.swift`; "The assistant panel" below), `Theme.swift` | macOS only; the manifest declares it, and its Sparkle dependency, under `#if os(macOS)` |
| `LeylineClientTests` | the façade's rules without a daemon: the fold, the coalescer and its write order, the session's state machines, the decoders, the bands and bookmarks files, the spectrum folds, the transmissions log and the clock, the audio bands and their ballistics, a hand-written recording manifest, the part match, the switch's job and status line and the retune question, the channel page's cards and day groups, a part's words and table, and Play all's order; the AI pane's rows, privacy sentences and usage fold | both |
| `LeylineClientDaemonTests` | the façade against a real `leylined --no-hardware` playing a fixture | both; skips itself without `LEYLINED_BIN` |

The package depends on the generated contract (`.package(path: "../swift/LeylineProto")`) and on
the same grpc-swift and swift-protobuf versions the engine pins; it does not depend on the engine
package at all. It never imports `EngineCore`, `CRTLSDR` or `LeylineDaemon`: the app is a separate
Apache-2.0 work beside the GPL daemon (`../decisions/D2-licensing.md`), and `make license-check` refuses
the import. DSP stays in the daemon (invariant 2); the app decodes bytes into pixels and nothing
more.

Why a package and not an Xcode project: `swift build` is the one build both CI hosts and the
container already run, a manifest diffs and merges, and Xcode opens `app/Package.swift` directly
(previews included). What a bundle needs beyond an executable, `scripts/bundle-app.sh` lays out.

## The façade

`LeylineClient` is the Swift counterpart of `go/pkg/leyline`: the same wire rules, so a feature
that works from the app works from `ley`, and the other way round.

**Identity** (`ClientIdentity`). Every RPC carries `leyline-client-id`, `-kind` and `-label`,
added by an interceptor on the connection. The id is an `app_` ULID minted once per process
(`ClientIdentity.process`), so the window and its coalescer are one client to the daemon and
`ley state` shows one row for the app. Tests mint their own with `.fresh(kind:label:)`.

**Connection** (`DaemonConnection`). One gRPC client over the Unix socket (`SocketPath.default()`:
`LEYLINE_SOCKET`, else the platform path the daemon uses), lazy like the Go client: nothing
connects until the first RPC, and a socket with no listener fails that RPC with `UNAVAILABLE`,
which maps to `LeylineError.daemonUnreachable`. The nine typed service clients are properties;
`state()` is a sorted daemon-scoped `GetState`; `events(sinceSeq:)` and `telemetry(_:)` are
server streams as `AsyncThrowingStream`s. Ending the consumer cancels the RPC. Holding
`events()` open is what keeps the client's non-persistent channels alive (5 s grace after the
last open stream ends, `engine-internals.md`, "Client identity and ownership").

**Errors** (`LeylineError`). The daemon's `ErrorDetail` from the `leyline-error-bin` trailer:
`code` is the stable string from the "Error codes" table, `message` the daemon's sentence,
`target` the id it concerns. A call that never reached the daemon gets its status's name
(`UNAVAILABLE`, `CANCELED`), the same spellings as the Go library. Every façade call maps to it;
the generated clients throw `RPCError`, and `LeylineError(error)` converts either.

**The mirror** (`DaemonMirror`, `MirrorState`). `run()` takes a snapshot, subscribes with
`since_seq` set to the snapshot's `event_seq` and folds every event; on any failure it reports
`connection = .unavailable(error, retryIn:)` and retries after a backoff that stops at 5 s, so
a daemon that is not running is polled, not hammered, and the view has a state to show. The
fold is `ley`'s (`go/internal/session/session.go`): replace by id, because every event carries the
whole object (invariant 6); an object whose `state` is unset is the tombstone and leaves the
mirror; `CAPTURE_DETACHED` stays, because the radio rebinds on replug; a device is never
removed, only `DISCONNECTED`; a job is never removed, it finishes; an event at or below the
held `seq` is skipped, except a `WriteRejected`, which no snapshot could have carried. A `seq`
gap means the snapshot fell out of the daemon's 256-event window, and the mirror takes another
snapshot without leaving the stream (`snapshots` counts them, so a test can check that a resync
happened). The fold also keeps, for each capture and channel, the newest event with a
`caused_by` that moved a setting, together with the object before it (`changes`; a tombstone
removes the entry), because an event carries the whole object and a
change is a diff of two copies, as `ley`'s change lines are (`go/internal/cli/change.go`). An
activity-clock stamp moves no setting, so the squelch write that caused it stays the newest
change. `MirrorState` is a value with no daemon in it, and that is where the rules are tested.
The class is `@MainActor` because control events are a few a second, the mirror exists to be
rendered, and one actor means no hop per event. It imports no UI framework; `onChange` fires
after every change and the app's `@Observable` `AppSession` copies `state` and `connection` out
of it, so views hold one render's value and the façade serves AppKit, SwiftUI and the Linux tests
alike (Linux's Observation library does not link into a test bundle, which is how this rule was
found). Bulk rows and telemetry never pass through it.

**The coalescer** (`WriteCoalescer`, `PendingWrites`). A drag produces a frequency per frame;
the daemon keeps the last value per `(target, parameter)` every 20 ms, and so does this side:
`set` records the write and kicks a flush one tick (16 ms) later, so a frame's worth of writes
is one message and an idle coalescer sleeps on the kick, not a timer. The setters are
synchronous and take a lock, so a write is recorded before the call returns and the last value
is the last one the caller asked for; a write wrapped in its own `Task` would not be, because
Swift does not run two unstructured tasks in the order they were made. Writes are fire-and-forget
inside one `WriteParams` stream (`../design/control-plane.md`, "Parameter writes"); the
confirmation is the state event the mirror folds, and a refusal is a `WriteRejected` event
carrying the write's tag, which `set` returned. A view previews its own write and reconciles
on the event; it never treats the write as done.

**The session's state machines** (`HeldObject`, `RetuneQueue`, `PartPlayback`). `AppSession`
is the composition root: it owns these, does the I/O they describe, and forwards the names the
views already read. Each is in the façade so it is tested on Linux. A type a view renders through
is a value stored as one property of the observable session, so Observation sees each change;
`RetuneQueue`, which no view reads, is a main-actor class. `HeldObject` holds the capture or
channel the window made as its RPC returned it, from the response until the mirror's event, and
lets the id go only once the mirror had the object and lost it, or after 3 s when it never
arrives. `RetuneQueue` keeps one centre move in flight: a move asked for meanwhile waits, the last
one wins, and a superseded move's offset is never written. `PartPlayback` is the window's
playback of a recorded part, its end on the tombstone (or after 3 s unseen), Play all's queue,
and whether the live sink goes back on after the last part.

**The window follows the radio** (`ChannelFollow`, `AppSession.followOtherClients`). One radio,
one picture: when another client makes a channel on the capture the window shows (the assistant,
in the window's own panel or another client's conversation, a terminal's `ley tune`), the window
holds that channel, so the readout, the inspector, the rail's selection, the transmissions log and
the audio read it. The mirror keeps, for each channel, the event that first put it in the mirror
when that event named its cause (`MirrorState.made`: the client and the `seq`, for the channel's
life; a snapshot starts it empty, because it says who made a channel but not when). "Another client"
is any client id other than the window's (`ClientIdentity.id`), both as the creation's `caused_by`
and as the channel's `owner`, and never a job: a recording's or a scan's channel is not a tune. Of
several, the newest by `seq` wins, and only channels made after the window's own last tune count
(`floor`: raised by every frequency the window asks for, every channel it makes and every channel it
follows), so a channel the window moved away from is not followed again. The window does not take
ownership. It ends its own channel, unless a recording runs on it (a running record job that
borrowed the channel, or one on its frequency and mode, the frequency read before the move that took
it out of the capture): then the channel stays, the window's sink leaves it, the inspector says
`Still recording 162.550 MHz WX1 · Stop` (the bookmark on the frequency, else its plan channel;
`ChannelFollow.keptRecording`), and the window ends the channel when the recording stops. The
line's Stop (`inspector.kept.stop`) is `CancelJob` on that recording, as the Record switch's off
is, so nothing else in the window has to reach a recording it no longer shows. A recording counts only when it rides the window's capture or asks for its device;
one on another radio at the same frequency does not. The audio moves by sink, not by channel. A
`Sink` names no owner, so the window holds the id of the sink it attached (`heldSink`, a
`HeldObject` like the capture and channel), and mute, volume, a sweep's pause and a part's playback
act on that sink only, never on another client's. A sink the mirror says this client attached
(`sinkAttachedBy`) is the window's own whether or not it is held: one on the held channel is held
again when none is and the window is not muted, and any other is detached (`ChannelFollow.ownSink`,
`strayOwnSinks`), so a reply that came after the never-seen limit, an attach that overlapped
another, or a detach that failed never leaves a sink nothing can mute; a held sink is let go on its
tombstone, never before its detach, and one attach runs at a time. Mute is an intent the session
holds (`muted`, set by Mute and cleared by any attach), not the absence of a sink, because a channel
playing through another client's sink, a part playing and a channel just reconnected to have no sink
of the window's either. The window wants audio on the followed channel when it is not muted and no
recorded part holds the audio. It then waits `ChannelFollow.attachSettle` (1 s) and attaches its
sink, at the window's volume, only if it was not muted meanwhile and nothing plays the channel by
then, because the maker may attach its own a moment after making the channel: `ley tune` makes the
channel, measures the squelch from one spectrum row and then attaches, usually well inside the
second. A client that attaches its sink later than that doubles up only until the window sees it,
because two sinks on the held channel make the window detach its own (`redundantSink`), so the
channel plays through the other. While another client's sink plays the held channel and the window
has none, the inspector says so (`The audio plays through another terminal.`, named from the
mirror's `sinkAttachedBy`, the `caused_by` of each sink's first event), and the mute button and the
volume slider are disabled. A muted window stays muted. When the maker ends the channel (a
terminal's 5 s after its presence goes; `ley stop`), the held channel's `.lost` path makes the
window a channel of its own with the last copy's offset, mode, width and squelch. A capture another
client moved with no new channel is not followed: the out-of-capture caution under "Failure states"
covers it. Nothing is followed while the window makes a channel itself, sweeps, or has stopped
listening. A restarted daemon counts its `seq` from 0 again, so on every snapshot the mirror takes
(a connect, or a resync after a `seq` gap, which a fast restart can look like) the floor becomes the
snapshot's `seq`; `DaemonMirror` counts `snapshots` before it replaces the state, so the session
tells a replaced state from a folded event. A snapshot says who made a channel but not when, so a
channel another client made while the window was away is not followed by `seq`; instead `adopt()` on
reconnecting, when the window's own channel is gone or out of capture, takes the newest active
channel on the capture that is not a job's, newest by id because channel ids are ULIDs
(`ChannelFollow.stepOnConnect`, `adoptable`), and treats it as a follow. The first adoption at
launch prefers the same channel. The rule is tested in `ChannelFollowTests` and against the daemon
in `AssistantDaemonTests`.

**Streams** (`Streams.swift`). `subscribe(_:)` is `Bulk.Subscribe` then `Bulk.Stream`;
`fft(capture:bins:rowsPerSecond:)` is the FFT of a band decoded to dBFS per bin against the
descriptor the daemon *answered* (the daemon may not grant what was requested, and DB_U8 decoded
as DB_F32 does not look obviously wrong). `fft(channel:tap:bins:rowsPerSecond:)` is the same
stream with a channel as its source: the spectrum of the channel's audio on the tap named, from
0 Hz to half the audio rate, DB_F32 by default because its bins are summed into bands
(`../design/audio-meters.md`, "The stream"). The client-side buffer keeps the newest few
frames, which is the plane's own latest-wins policy: a renderer that falls behind skips to the
newest frame. `BulkDecode`
holds the payload rules (`DB_U8` is `round((dB + 120) · 2)`; floats are little-endian; S16
divides by 32768) and they match `go/pkg/leyline/bulk.go` bit for bit, tested on both sides.
The shared-memory ring is not implemented. The app reads bulk rows over gRPC and uses the returned
`StreamDescriptor` as the transport authority.

**Decoders** (`DisplayTemplate.swift`, `EntityTable.swift`, `DecoderPlacement.swift`,
`DecoderPages.swift`, `Labels.swift`; `../plans/decoders-app.md`, DA-7). The client side of the
decoder tier, ported from `go/pkg/records` because interpretation state lives in the client
(`../design/decoders.md`, section 3) and the app does not link Go. `DisplayTemplate` renders a
manifest's `DecoderDisplay` templates by `go/pkg/records/template.go`'s rules, and
`RecordSummary` is `records.Summary`, the line printed when no template renders; `EntityTable` is
`records.Table`, one row per `device_id` with the newest value of every field, aged by the
manifest's `entity_silence_s` on a clock the caller passes (when a record reached the window, or a
stored record's own wall time), and each row keeps its last 50 positions as a trail. Both pass every
case in `testdata/decoders/` (`DecoderVectorsTests`, reading the files `go/pkg/records` reads), so
the app and `ley decode` print the same line. `DecoderPlacement` words the daemon's
`Control.Plan` answer for a decoder (share, open, retune with what it pauses, or decline, with the
plan for the same request with `take_over` after a decline) and says whether Start asks first; the
app keeps no copy of the allocator's rules (`../design/claims.md`, "Decisions"). `ClaimWords`
names a claim, for a retune's pause list and the Radio inspector. The frequency is the first
recipe frequency inside the window's capture, else the first, else, for a decoder with none
(speech), the tuned one. The plan is advice; the job's state and `status_detail` are what the page
shows once it runs. `DaemonConnection.records(scope:sinceSeq:)` is `Decoders.SubscribeRecords` through
`pump`, unbounded as `events` is. `RecordLog` keeps a page's records once each by `record_id`,
newest first, whichever of the history and the live stream lands first; `RecordEntry` dates a
record through the page's `RecordAnchor`s or, live, through its capture's anchor in the mirror,
else by when it arrived. `LabelStore` is `labels.json` (`LEYLINE_LABELS`, else beside
`bookmarks.json`), in `go/pkg/labels`' shape and on `BookmarkStore`'s rules: read whole, written
whole through a rename, never written before a read succeeded, and an empty name removes the label
as `ley label` does.

**Transmissions and the clock** (`Transmissions.swift`, `SampleClock.swift`). `TransmissionLog`
is one channel's last fifty transmissions, newest first, folded from the telemetry plane's
squelch edges and nothing else: the daemon summarises a transmission on the close edge of a
`SquelchTransition` (`duration_samples` in *capture* samples, the peak SNR and audio level), so
the log times nothing itself and a client that subscribes mid-transmission still logs the one it
joined, its start read back from the close edge the way `ley mcp`'s `listen` does. The rules are
`ley tune`'s (`go/internal/cli/transmission.go`, `subaudible.go`): a close edge with no duration,
or one under a quarter second (a squelch near the floor opening on noise), is ignored, the CTCSS tone or DCS code reported while a transmission ran stays with it (`SubAudibleTone`, printed ` · PL 100.0` or ` · DCS 023`; a later report of the other kind replaces it), the 1 Hz heartbeat
that repeats a tone is not a new one, and a measurement between two standard tones is not reported
as a tone. `onAir` is the open transmission and `timeOnAir(at:)` its length at a `SampleTime`, so the
view asks with the newest time it has rather than a clock of its own. `TransmissionLogs` keeps
one such log per frequency and mode for the window's session, 32 at most with the least recently
tuned dropped, so a retune switches to the new frequency's log and coming back finds the rows
heard there; edges fold into the current log only, and a log left while its transmission was
open takes the next close edge, which is the daemon's close on retune arriving after the
retune's event (an open edge first drops the old transmission instead). A record job on the
tuned log's frequency and mode
starting or ending is a manual marker (`mark`, `Transmission.startMarker` and `endMarker`): the
open transmission closes there, with its tone and the peaks its meters reached, and a new one
opens at the same sample with no tone yet, because the squelch is still open. A continuous carrier
(an FM station) holds the squelch open for as long as it is on the air, so without the cut its
one transmission began before the recording and never ended, no part held it, and nothing got ▶.
A squelch the meters report open with no open edge seen (a carrier on air before the log was
listening, a channel with its squelch off) is cut too, with nothing to close; a closed squelch has
nothing to cut, and a piece under a quarter second is dropped like any opening. The session cuts
from the job's state, not the click, so `ley record` from a terminal cuts the log as well
(`AppSession.markRecordToggles`), at the feed's newest telemetry time. That time is when the job's
event arrived, not the sample the gate opened at: over `nfm_tone.cf32` the cut came 20 ms before
the recording's first part began, so `RecordingParts.match` lets a piece that began at a
recording-on cut start before the recording's first part when that part begins inside it, and one
that ended at a recording-off cut end after the last part when that part ends inside it. A cut row
has a 2 pt `accentRec` bar at its left edge. `SampleClock` is the Swift
mirror of `leyline.AnchorWallTime` and `RecordWallTime`: a `SampleTime` becomes a `Date` through
a dated `CaptureAnchor` on the same capture that applies from a sample not past it, drift
applied as the anchor states it, and nil otherwise (a capture's anchor has host time 0 until its
first block), because without an anchor the daemon has no wall-clock time to give (invariant 5). The
mirror keeps each capture's newest anchor on the capture, and the daemon-backed tests fold
`nfm_keyed.cf32` into transmissions as long as the fixture keyed them and cut `nfm_tone.cf32`'s
carrier at a recording's on and off into a row its part holds.

**Failure states** (`FailureState.swift`). Problems the radio's numbers show, stated in words
rather than left as a dark waterfall (`../plans/user-stories.md`, V1a): the radio clipping, read from
the daemon's `CaptureLevel` (samples at the converter's rails, one in ten thousand raises it, half
that clears it; `CaptureLevelFeed` subscribes it per capture), with the gain as the suggested fix
(on auto, take it by hand; above the lowest, lower it, naming the stages above their lowest on a
radio with several, "Lower the LNA or VGA gain."; at the lowest, move the antenna). "The lowest"
means every continuous or table stage set by hand to its lowest; a two-value stage, the HackRF's
AMP, does not count. A measured fact
with its number and one action; not a detector (invariant 12). `ley tune` reports the same state
from the same count and words (`go/internal/cli/failure.go`), held by the same rule
(`cliphold.go`) and said once when raised, and also warns once, in its banner at tune, when
nothing on the band is 15 dB above the floor. The window does not show that warning, because
repeating it every few seconds on a quiet band distracts more than it helps. The daemon not
running, no radio and an unplugged radio are the mirror's states and live in
`AppSession.emptyWords`. The session folds every level reading, and every mirror change for the
gains, through `FailureHold`: clipping is raised after 1 s at or over the floor and cleared after
2 s under the exit fraction, on the capture's clock, because clipping comes in bursts of half a
second to two seconds and without the hold each burst would show and clear the words. Each
change is logged
after the hold. Clipping is drawn in three places and written in none.
While the state holds, the toolbar's device chip has a `caution` dot with the headline and detail
as its tooltip, and the gain slider's knob is `recording`. The waterfall marks every row captured
during a reading at or over the floor, the raw reading rather than the held state, with 2 px of
`recording` at its left edge: readings arrive after the rows they cover, so
`WaterfallBuffer` keeps each row's sample index in `ClippedRows` and the reading flags the held
rows inside its interval, and the shader reads the flags as one byte per ring slot. A channel the capture no longer covers (`OUT_OF_CAPTURE`: another client narrowed or
moved the capture) is a `caution` line under the frequency in the inspector's identity, with the
width and centre the radio is capturing and a `Tune inside` button, which moves the centre the
way `AppSession.setSampleRate` places it (the channel keeps its absolute frequency, so only the
centre is written). It shows only once the mirror has reported the state for 1 s, because the
window's own retune writes the centre before the offset and the channel event between the two
reads out of capture for about 90 ms. Neither has a close control: each goes when its cause
clears. The window's own rate change never causes out of capture, because `setSampleRate`
re-places the centre for the tuned frequency at the new width and writes centre and rate in one
tick.

**The view** (`ViewWindow.swift`; `AppSession`'s `visibleRange`, `BandRailView.swift`,
`SpectrumView.swift`). The spectrum and waterfall show a window of the capture, the view, which
is the window's own presentation state and never the radio's (`../design/channels.md`, "The band
rail"). `ViewWindow.shown` derives it from the capture, the band, and the two values the session
keeps, `viewSpanHz` and `viewCentreHz`: with neither the view fits the band inside the capture
(the whole capture when the capture is narrower, or between bands), padded by half the band's
channel width past each edge (`Band.channelWidthHz`: its plan's spacing, else its step) so a
channel on the band's edge shows whole, NOAA's WX2 and WX1 included, and a span without a centre
centres on the tuned frequency. The span lies between the capture and 64 of the spectrum's 2048
bins (`ViewWindow.narrowest`: 656 kHz at 21 MSPS, 90 kHz at 2.88), because a narrower view would
need a narrower FFT, which is the daemon's (invariant 2). − and + double and halve it, centred on
the tuned channel while the view shows it, and their help names the span (`2 MHz across now`).
Picking a band (`moveToBand` with no frequency, or a band other than the one tuned) sets both
back to nil. After every mirror change `keepView` follows a tune that leaves the view, centring it
on the tuned frequency, and leaves the view alone for one inside it; while a rail drag is
pushing the capture (`panCentre`) it follows nothing. The band rail draws the view as its thumb
on the band's scale, over a faint underlay for the capture with an arrowhead at a cap the capture
runs past. The track is one `DragGesture`: a press that moves 3 points drags the thumb
(`ViewWindow.dragged`), which moves `viewCentreHz` inside the band and the capture with no
retune, and once the view's edge meets the capture's, pushes the capture through `pan`, its
push and ask rules unchanged; a release that did not move tunes the nearest bookmark, plan
channel or hit within 5 points (`RailTicks.nearest`, in that order on a tie), else the
frequency under the pointer on the band's grid. To accessibility the thumb is an adjustable
element labelled `View`, its value the view rounded to what tells it apart
(`ViewWindow.valueWords`: `144.0 to 148.0 MHz`); its increment and decrement move the view a
tenth of its span by a drag's rules (`ViewWindow.stepped`), so only a step past the capture's
edge pushes the capture, released at once. Ticks under 3 points apart draw as a strip of
their colour (`RailTicks.denseRuns`). While the tuned channel is off the view the spectrum draws
the edge marker (`EdgeMarker`, `146.520 ▸` on the side it lies), whose press centres the view
on it and tunes nothing.

**The transport bar** (`TransportBarView.swift`). The tuning field shows four decimals of MHz,
cut from the hertz and never rounded (`FrequencyEntry`): a radio on 146.940186 MHz reads
`146.9401`, and its tooltip and the inspector's line give `146.940186 MHz`. Two digits more may be
typed past the fourth, and the radio tunes to the hertz typed. A narrow bar first drops the three
words under the squelch track, then takes the short caption (`open · 33 dB`, `SquelchCaption`);
the track keeps its size and no word or pop-up label is cut or wrapped.

**The inspector** (`InspectorView.swift`, `InspectorGroups.swift`). The panel on the window's
right describes the tuned signal in words, and every word is a presentation of a number the
daemon measured: signal from `AppSession.overNoiseDB` through `SignalWord`, tuning and deviation
from the meter's `freq_error_hz` and `deviation_hz` through `TuningWord` and `DeviationWord`
(`Reading.swift`, where the thresholds live and are tested), time on air and the log of recent
transmissions from `ChannelTelemetryFeed`, which subscribes one channel's meter, squelch edges
and sub-audible reports and folds the last two into the tuned frequency's `TransmissionLog` in the
façade's `TransmissionLogs`, switching logs when `ChannelFrequencyWatch` reads a new frequency or
the channel's mode changes. The number is one click away
under each word, and a row whose measurement is NaN is hidden rather than dashed. Wall clock in
the log comes through `SampleClock` from the capture's anchor and is relative otherwise. The panel
keeps no state of its own; its one write is a bookmark's name, through `BookmarkStore`. The
signal readout is the panel's, not the transport bar's. Under Measurements, the Claims group
(collapsed and remembered like it, its hint the count) lists the tuned capture's claims
(`../design/claims.md`), read-only, as `ley state` lists them under the capture: who holds each
(`the app`, `a terminal`, `an agent`, `job: APRS`) and what it needs (`channel on 144.390 MHz`,
`listening`, `spectrum view ×2`, `IQ centred on 1.090 GHz`), and under a displaced one who moved
the radio and when, from its `displaced_by` and `displaced_since_ns`, in `caution` (`paused by the
app at 14:05`, `ClaimWords.paused`);
everybody else's first, people before jobs before views, then the app's own
(`ClaimWords.rows`, tested in `ClaimWordsTests`).

**Bookmarks that share a frequency** (`BookmarkGroup.swift`, `../plans/app.md`, MC-5). Leyline
has no tone squelch, so one frequency is one channel, and two bookmarks on it with different
tones (a CHIRP export's repeater and its net) are two names for who is talking there. The file
keeps every entry; the app draws them merged. `BookmarkGroup.grouped` makes one group per
frequency, whatever the entries' modes, its entries in the file's order (by id, so the order they
were added in, a CHIRP import's top to bottom), with the first entry leading. The sidebar draws
one row per group, the lead's name and identifier with a faint `+1` after the name, so one row
reads tuned; its click tunes the lead's settings, and its Remove
removes the lead alone. `AppSession.tunedGroup` is the tuned frequency's group and
`tunedBookmark` its lead, which the inspector's title (`Club repeater +1`), the volume caption and
`state`'s `bookmark` name. On a merged frequency the inspector lists each entry
(`BookmarkEntryView`) with its own pencil, Remove, Tone and Note, and the title has no pencil. A
new bookmark (⌘D) that joins a frequency after its lead is named in place in that list. The
heard tone names the speaker: `Tone.matches` holds a CTCSS tone to the standard tone the daemon
classified and a DCS code to the wire's code and its polarity (an inverted code's normal alias is
not matched), `BookmarkGroup.speaker` takes the first entry with the heard tone, and the heard
words sit beside that entry's tone, else the lead's, reading `on air PL 127.3` in `good` while
the open transmission carries it. The log names each over by its entry, else the lead, in place
of the signal word, which moves to the row's tooltip. The change note names no bookmark, so it
has nothing to merge.

**The bookmarks' order** (`BookmarkSort` in `Sidebar.swift`, `../plans/app.md`, MC-6). The
control beside the sidebar's `+` (`sidebar.sort`) switches the bookmark rows under every band and
under `Other` between frequency (the default, ties by name) and name (A to Z without case, ties
by frequency); a merged row sorts by its first entry. It is a view preference,
`AppSession.bookmarkSort` under the defaults key `bookmarkSort`, never written in a staged run.
The Channels picker keeps the plan's order and the filter's matches their own.

**Recording** (`Recordings.swift`; `AppSession`'s "Recording" and "Moving the radio over a
recording" sections). A recording is a record job's output
(`../design/recording.md`), and one rule decides every surface: a transmission is heard, a
recording is kept, and nothing offers to play what is not on disk. The log's head row is the
Record transmissions switch. On starts `Jobs.StartJob` in the frequency form of `RecordConfig`,
gated by squelch, with the tuned channel's frequency, mode, width and squelch copied
(`Recordings.config`) and a hang and pre-roll of 500 ms each (`windowHangMs`, `windowPreRollMs`),
so each transmission is its own part, as `ley record`'s default hang now makes each
one too; off is `CancelJob`; the job owns its channel and outlives the window. A squelch that is
off goes as NaN, and the daemon then measures an automatic squelch, the noise floor plus 10 dB, on
the job's own channel and cuts parts there while the window's channel stays open; so before the
switch is on, the line under it says `With the squelch off, a transmission is cut at an automatic
level: the noise floor plus 10 dB.` (`Recordings.autoSquelchWords`), and the empty log under it
says `Nothing is logged while the squelch is off.`, one line, since that squelch never closes; and while it runs the status
line names the level measured, the job's channel's `SQUELCH_AUTO` squelch from the mirror
(`Recordings.autoSquelchDBFS`), in place of its tune-away sentence. The
switch shows `Recordings.activeJob`, the running or degraded record job on the tuned channel's
frequency and mode in the mirror's `jobs`, whoever started it, and keeps only a click until that
job's event arrives (`recordSwitchOn`); File ▸ Record Transmissions (⌘R) is the same switch.
Its track is tinted `accentRec` only while it is on; off it has no tint, the system's own dark
track.
While it is on, the line under it is `Recordings.statusLine` (`Since 09:12 · 3 parts · 1.1 MB.
Keeps going if you tune away.`, or `… 1.1 MB. Cut at −62 dBFS, an automatic squelch.`, from the
job's `created_at_ns` and the manifest), or the job's
`status_detail` in `caution` while it is degraded. The store is read, not mirrored: a manifest
is `recording.json` read through `ResolveLocalPath`, because the window is local as `ley
recordings show` is, into one cache by job id (`AppSession.manifests`) that the channel page
shares. For the tuned channel every recording on its frequency and mode is read
(`Recordings.recordingIDs`: the running job first, then the listing, newest first), each once
and again on each of its job's events. The log's rows are the live transmissions only and never
back-fill from a recording. A closed row whose transmission lies inside a part of any of those
recordings (same capture, the part's start at or before the transmission's start, its end at or
before the part's end, with the allowance for a piece a recording's switch cut described under
"Transmissions and the clock"; `RecordingParts.match` and `keptPartURI`) is kept, so a row an earlier
recording kept keeps its ▶ after the switch goes off and on: its time and length in `ink`, ▶ in
a ring that plays the part through `Control.StartPlayback` while the live sink is detached, the
progress line from the mirror's `playbacks` (the daemon publishes a playing playback four times a
second), and Show in Finder on its context menu. ■ and the progress line are on the clicked row
only (`playingRowStart`, its start sample, cleared when the playback ends), since rows a short
gap apart share a part. A heard row is `inkTertiary` with no glyph. The
`now` row has an `accentRec` dot while the job runs and the squelch is open, a bookmark whose
frequency and mode are recording has one 6 pt left of its frequency in the sidebar. The
waterfall's time gutter (`WaterfallGutter`, 64 pt on `panel` at its right; the spectrum has a gutter of the same width,
`SpectrumGutter`, holding its top and bottom levels over the times, so the spectrum narrows with
the waterfall, they keep one frequency axis and the two legends one column) prints `now` and a tick
every 10 s, and draws 3 pt `accentRec` bars at its left edge against the rows a part holds:
`ClippedRows.keptRuns` walks the ring's own sample indices for the parts on each row's capture and
returns runs of row age, one device pixel a row, re-evaluated on each row the feed counts
(`KeptBars`). The shader draws only the clipping marks. A person's move of the capture that
would pause a job (a decoder, a watch, a recording, a scan: any JOB claim) asks once first
(`../design/claims.md`, "In the clients"): a click or typed frequency outside the span, a band
switch, a narrower width, Scan band, and a drag on the chart or the rail. Whether a move needs
asking is read from the capture's job claims (`RetuneAsk.pauses`), so a move inside what every
job needs costs nothing; one that does asks `Control.Plan` and words its displaced job claims as
the question, "This pauses the APRS decoder on 144.390 MHz and the recording on 146.520 MHz."
(`RetuneAsk.words`), the same list `ley tune` refuses with. Views, people's claims and the
window's own are never asked about, and a plan that pauses no job after all moves without
asking. A drag asks once, on the first frame that would leave the jobs' span (`RetuneDrag`): the
radio holds at the span's edge while the question is open and after Cancel, Move anyway lets the
rest of the drag go, and a drag that has ended by the answer moves where it was going. One
question is open at a time (`RetuneGate`): from the plan's request to the answer, another click,
band, width or drag is ignored. A drag's answer lasts for that drag only, which ends on its
release or when the next drag begins, so a release the alert swallowed does not carry Move
anyway into the next. Move anyway reads the plan again, and a job that started while the
question was open is asked about with the new list rather than paused unnamed
(`RetuneAsk.grew`). The daemon pauses the job and records the gap if the move goes ahead. The transport
bar's button is the mute (`toggleMute`, the sink detached), and the caption under the volume
slider says what is heard (`playing GMRS CH3`, `muted · GMRS CH3`, `playing a part · GMRS CH3
held`) with the output device as its tooltip. File ▸ Show Recordings in Finder opens the store.
Tune ▸ Stop Listening removes the channel and destroys the capture only when this window made it
and no other channel rides on it. The window was written in the container and is unverified until
it runs on a Mac; the façade's rules are tested in `RecordingsTests` and
`ClippedRowsTests`, and against the daemon's own manifest by the daemon-backed suite.

**Three places: the Radio, the Library and Decoders** (`MainWindow.swift`, `LibraryView.swift`,
`PlayerBar.swift`, `DecodersView.swift`). The toolbar's leading edge has a `Radio | Library |
Decoders` switch (`PlaceSwitch`, plain buttons on the toolbar's `chrome` inside a 1 pt `border`
stroke, styled as a segmented control: the place showing raised on a `border` ground 2 pt inside
the stroke in `ink`, the others on none in `inkTertiary`; View ▸ Radio ⌘1, Library ⌘2 and
Decoders ⌘3), which
sets `AppSession.place`, remembered in the defaults. `MainWindow` switches its whole body under
the toolbar on it: `RadioBody` is the window above, with the sidebar holding only bands and
bookmarks, `LibraryBody` is what has been kept, and `DecodersBody` what the decoders hear ("The
Decoders place" below). The radio runs the same in all three, because the
capture, the channel, the sink and the feeds are the session's; the Radio's Metal view is made again
on the way back and draws the feed's rows, and the audio ladder unsubscribes while the Library
shows. The Library's sidebar (`LibrarySidebar`, 236 pt) is a search field, one row per frequency
with no section header (`Recordings.channels` over `AppSession.recordings`, the
`ListResources(RECORDING)` listing re-read on every record job change and on adoption; a mode or
width change does not split a channel, and the row takes the newest recording's mode), titled by the
matching bookmark or the frequency, running rows first and then by most recent activity, and the
store footer, which draws the used fraction of the daemon's cap (`DaemonInfo.recordings_cap_bytes`)
and `3.3 GB of 20 GB · oldest go first` (`Recordings.storeWords`). With nothing kept its body is
one sentence. The first row is selected on arrival and whenever the listing arrives with none
selected, and a click on a row always selects it, so the centre is never blank. The centre is
that channel's page (`RecordingsPage`): a header with a Record transmissions switch on the
page's frequency and mode (one job state with the log's switch, the click in flight keyed by
frequency and mode) and Tune, which goes to the Radio by the bookmark path; then the transmissions as
rows by the day each started (`Recordings.dayRows`): `today`, `yesterday` and the day before by
name, each with its head, `Play day` (the day oldest first, through `PlayQueue.start(parts:)`) and
a 24-hour strip (`DayStrip`, a `Canvas`), then `EARLIER` with one line a day that opens in place
(`AppSession.openedDays`). A row is a transmission, not a file (`Recordings.transmissions`): a
part, or, in a part that holds several overs (one recorded with a long hang, as everything before
0.2.1 was), one row per segment the speech decoder would cut from its `squelch_opens`
(`SpeechRecords.segments` with the decoder's pre-roll and hang), so a row, its transcript line and
what its click plays are the same audio; a part with no openings read (continuous, WFM, IQ) is one
row. A row (`PartRowView`) is the ring, the gutter's bracket for a recording of several
transmissions, the start (the over's opening on a split row), the length (what plays), a level
graph (`LevelBars` over `LevelGraph.columns`, the part's WAV read once off the main actor through
`ResolveLocalPath` and cached in `AppSession.levelGraphs`; a split row draws its share,
`PartRow.levels`), the peak (the part's, since levels are measured per file; `accentRec` when
`clipped_ms` > 0) and the size (`—` on a split row; `PartRow.words`). Its context menu holds the
recording's speech actions, Decode With and Show in Finder for the part's file. Decode With
(`DecodeWithMenu`, DA-11) lists the installed decoders whose input is the recording's kind (audio
decoders on an audio recording, IQ decoders on an IQ one), not `test_only` and not the speech
decoder Transcribe uses (`RecordingDecodes.offered`), its items off while the recording is still
being made; a choice starts a kept job with `source_uri`, as `ley decode --recording` does, and a
refusal is the session's notice. Its records reach the decoder's page with the rest of the
protocol's, and each such job's records are counted with `QueryRecords` by `job_id` whenever its
job changes (`AppSession.followRecordingDecodes`, beside `followTranscriptions`, whose jobs are now
the speech decoder's alone); a failed one is the session's notice. The rows come from each
recording's manifest, read through `ResolveLocalPath` into the session's `manifests` and read
again on each of its job's events; a recording with no parts, or no manifest read yet, has no
row. A row's click selects the transmission and plays it by the log's playback path (a split
row's sample range through `AppSession.play(part:over:)`), and on the playing row pauses or
resumes it (`AppSession.clickRow`, `pausePlayback`, `Control.SetPlaybackPaused`; `isPaused` is the mirror's
`Playback.paused`); Play all and Play day queue parts and start each on the tombstone of the one
before (`PlayQueue`), with the live sink held detached until the last ends. The page has no
notice line of its own: a refusal made there is the session's notice, which the Radio shows. The
inspector (`LibraryInspector`) is the transmission selected or playing (`PartInspector`, its
words from `Recordings.partInspectorWords`: `TRANSMISSION 2 OF 20`, its time and length, Peak and
Mean, `File peak` and `File mean` on a split row, and the clipped sentence; the recording's Span,
Ended, Radio, Gain, Squelch and Files with `Play all 20`, then in the same label and value grid
a row per decoder that ran over it, labelled `Decoded` on the first (`DecodedRow`; its newest
job's value in `accent`, `APRS · 7 records`, `APRS · decoding · 3 records so far`;
`RecordingDecodes.line`) that opens the Decoders place on that decoder, its transcription line,
its speech actions and Decode With, and Delete recording…, `Resources.DeleteResource` on the whole recording, disabled with
the daemon's refusal while its job runs), else the channel's lines (`ChannelSummary`: name,
frequency and mode, recordings and size). The player
(`PlayerBar`) takes the transport bar's place: ⏮, the circle and ⏭. The circle pauses and
resumes the window's playback while one exists and otherwise plays `AppSession.player` (the part
playing, else the selected one, else the page's first row); ⏮ and ⏭ move within that recording
(`Recordings.neighbourPart`, disabled at the ends; while a part plays the neighbour starts, and a
Play all walks on from it through `PlayQueue.start(_:at:)`); the two lines (`GMRS CH3 · Today`,
`14:03:20`) and the track's ends are `Recordings.playerWords`, and the volume
caption reads `GMRS CH3 · live` between parts and `live radio held while this plays` while one
plays or is paused. The Library menu puts Play, Pause or Resume on space, Previous/Next on ←
and →, and Stop with no key; the Tune menu's bare arrows and space are disabled in the Library,
both menus act through `pressSpace`/`pressArrow` for the place showing, and a text field being
typed into gets the key back (`TextFieldKeys`). Unverified until the Mac; the façade's rules are
tested in `RecordingPagesTests` and against the
daemon's manifest in the daemon-backed suite.

**The Decoders place** (`DecodersView.swift`, `DecoderSession.swift`, `DecoderInspector.swift`,
`DecoderMap.swift`; the façade's `DecoderPages.swift`, `DecoderPlacement.swift`,
`DisplayTemplate.swift`, `EntityTable.swift` and `Labels.swift`; `../plans/decoders-app.md`,
DA-8). Every decoder the daemon has installed, drawn from its manifest and never from its name,
so a decoder added later needs no app change. `DecoderSession`, an `@Observable` the session owns
beside the feeds, holds the `ListDecoders` list (read once per live connection; the Library's
speech decoder is read from it too), the decoder selected, its tab, the transmitter or record the
inspector shows, the page's records and transmitters, and `LabelStore`; it copies none of the
mirror, so a view reads the jobs and captures from `AppSession` as the other places do. The
sidebar (`DecodersSidebar`, 236 pt) lists each decoder once by name: its SF Symbol and title from
the manifest's `display`, under it `Running` in `good`, `Degraded` in `caution`, or its name and
first frequency, and under a running decoder one line per job, its frequency and `status_detail`
(`12 records, last 3 s ago`). The first decoder is selected on arrival. The page's header has the
symbol and title, Notify Me… (a `bell` icon), and Start (in words) or Stop (a `stop.fill` icon;
each icon's tooltip and label are its name, and a watch's Stop in the sidebar is one too). Start is `Jobs.StartJob` with a kept `DecodeConfig` (`keep:
true`, so it runs until Stop, after the window closes and across a daemon restart) on the
frequency `DecoderPlacement.frequency` picks, explicitly; the line under the title is, before it
starts, the daemon's plan for that `DecodeConfig` (`Control.Plan`, `../design/claims.md`), asked
for by `DecoderSession.replan` 0.2 s after the decoder, the page or a state event changes and on
the page's 5 s clock (a person's claim ends a minute after their last write with no event of its
own), never per spectrum row, and worded in `ley --dry-run`'s shapes (`DecoderPlacement.words`):
`Runs alongside what you are listening to.` for a share of the window's capture, `Shares the
NESDR SMArt v5's capture at 144.000 MHz; nothing is retuned.`, `Opens the NESDR SMArt v5 at
1090.000 MHz, 2.4 MSPS; nothing else is using it.`, `Retunes the NESDR SMArt v5 to 144.390 MHz,
pausing: your channel on 146.520 MHz.`, `Would not start: NESDR SMArt v5 cannot tune to 1090.000
MHz (a file radio plays what it recorded).`, and for a decline the plan with `take_over` turns
into a retune, `Would not start: a terminal is listening on 146.520 MHz; Start asks to take the
radio.`; `Asking the daemon where it would run.` until the first answer. The app keeps no copy of
the allocator's rules. Once a job runs it is the job's state and frequency (`Running · 1090.000
MHz`), in `caution` while degraded, because the prediction is advice and the job is the truth; its
`status_detail` is the sidebar's job line and this line's tooltip, not said twice. A sentence of
the place writes every frequency in MHz (`DecoderPages.frequencyWords`), 1090 MHz too, so one that
names two names them in one unit; the sidebar keeps the Radio's spelling (`1.090 GHz`). A plan that
retunes a radio from a person's claim, or a decline `take_over` would turn into a retune, makes
Start ask (`Take the radio?`, the daemon's reason and what taking it retunes and pauses, Cancel
and Take the radio), and Take the radio sends `take_over`. Stop is `CancelJob` on every running job of the decoder.
Start, Stop and the header concern the plain runs: a decode job whose config carries a predicate
is a watch (`Watches.isWatch`), whoever started it, and is listed apart. Notify Me… beside Start
(`DecoderWatchSheet.swift`, DA-10) opens a sheet that builds one: a field from `device_id` (`Transmitter`) and
the manifest's TEXT and INTEGER hints, each by its `label` else its name (`Watches.label`), `is` or `contains` for text and `is`, `is over` or `is under`
for an integer, and a value; and, once a record on the page carries a position, a place and a
radius. The predicate is the one `ley watch` sends for the same input (`--where field=value`,
`field~value`, `--near`, `--radius`; `Watches.predicate`, pinned with Go by
`testdata/decoders/watch-cases.json`), so SAME's county is `fips contains 06009`, with no case for
any decoder; the condition is written with the labels (`County contains 06009`, `Callsign
contains K6`, `Altitude is over 10000`). Start Watching is the sheet's default action (Return; filled in `inkSecondary` as
the assistant's Allow is, `ActionButtonStyle`) and Cancel its cancel action (Escape). It starts it as a kept job on the frequency Start would use, with a macOS
notification as `notify` and never `take_over` (a radio somebody is using disables it, with the
placement's words). A watch is listed under its decoder in the sidebar, after the running jobs,
with a bell, its condition in words read back from the job's predicate (`Transmitter is N0CALL-3`,
`within 10 km of 37.7600N 122.4200W`) and Stop, `CancelJob` on that job alone; a watch that fails
is the page's notice.
After a failed job the header says `Failed:` and the daemon's reason; a refused start is the
page's own notice. The click on Start is held as `Starting…` until the job's event, or 5 s. Under
the header, the tabs the output shapes call for (`DecoderTab.available`): Log always, Table for a
decoder that declares `SHAPE_ENTITIES`, Map once a record on the page carries a position, or
from the start for a decoder whose display sets `positions`, disabled in `inkFaint` with the
tooltip `No positions yet` until a record has one (`DecoderTab.enabled`); a tab
the decoder lacks shows the log. The page's records are `QueryRecords` for the protocol over the
last day (1000 at most, `(older not loaded)` when the daemon cut them), dated through the page's
anchors, and then `SubscribeRecords` for the protocol, opened first so nothing falls between, each
record once by `record_id` (`RecordLog`), a live one dated through its capture's anchor in the
mirror and otherwise by its arrival, in `inkFaint`. They fold into `EntityTable` oldest first. The
records, the fold and the stream are each decoder's for the session (`DecoderFold`, opened on the
page's first showing and kept while another decoder or place shows): a tab switch, a job event,
the plan's clock and a selection never rebuild them, and a stream reopened after an error or a
daemon restart reads the history again and merges it by `record_id`, a record older than a
transmitter's newest adding its fields and trail point without overwriting (`EntityTable.merge`),
so nothing is cleared. A transmitter draws dimmed once it has been silent for half the manifest's
`entity_silence_s` and goes, trail and all, at `entity_silence_s`, both only while a job of the
decoder runs, because silence is news only while something listens, so a stopped decoder's page
keeps what it last heard. The log is the alerts in effect (records whose `validity` holds now, once per
transmitter and line, in `caution` on `alertGround` with `until 14:30`), then every record oldest
at the top and newest at the bottom, as `ley decode` prints them: its time, its transmitter (the
person's label, else the display's `entity_name`, else `device_id`), its kind, in a column as wide
as the longest kind on the page, and its line through the display's template. The transmitter
and kind columns are left out while no record on the page has one (`DecoderPages.logColumns`:
speech's lines start beside their time) and come back with the first that does. The log follows its
newest record (`LogFollowing`, the rule `MapFraming` keeps for the map): it opens at the bottom,
on each decoder and each return to the tab, and keeps each record that arrives in view, the
scroll view's own size-change anchor at the bottom (`defaultScrollAnchor(_:for: .sizeChanges)`),
so no scroll of the log's own can cut short a gesture that starts as a record lands. A scroll up
by hand (a scroll phase of `interacting`, or, for a wheel that reports none, a move of more than
two rows with the content as it was; never the coast or bounce of `decelerating`) stops it: what arrives waits
below, counted on a chip in the log's corner (`↓ 12 new`, `↓ Latest` with nothing new), and the
rows read stay put, the scroll view holding its top row by id (`scrollPosition` over a
`scrollTargetLayout`) when the oldest drop off at the 1000-record limit. The chip, or a scroll
back to the bottom, follows again, the scroll position given the bottom edge back once the hand
lifts so it stops holding the row by id; selecting a record changes nothing. The page's `RecordLog`
stays newest first, so the alerts, the inspector's "newest of the transmitter" and the counts
read it as before; only the log draws it the other way up. The
table has `ley track`'s columns, its rows by name and not newest first, so a decoder heard many
times a second does not reorder them every second: the name, the display's `columns` headed as `ley track` heads them (the hint's `label`, else the
field's name, with its unit: `GROUND SPEED (kn)`; `DecoderPages.columnHead`, pinned with Go by
`testdata/decoders/head-cases.json`; on two lines when it is long) and printed at each entry's precision (`ground_speed_kn:0`)
less one the name already shows (ADS-B's `callsign`), how many records, the clock time it was last
heard (its age in the tooltip) and its newest line under LATEST (whole in the tooltip). The map (`DecoderMap`) is MapKit, north up and never rotated. Its camera follows the decoder's
`MapFraming`: every transmitter with a position is framed once, when the page first has
positions; after that the map only zooms out, animated, when a transmitter would fall outside
the region (within 5 % of its edge), never zooms in by itself, and never moves because a
transmitter went quiet. Once the person pans or zooms (MapKit's camera marked
`positionedByUser`), the map stops framing itself; Fit All, in its top-right corner, frames
everything once and has the rule follow again. The camera is each decoder's for the session, so
the Map tab and another decoder come back to it as the person left it. Each transmitter is a marker turned to its `track_deg`, `course_deg`,
`cog_deg` or `heading_deg` when it sent one, else a dot, with its name and its trail of the last 50
positions as a line, the selected one in `accent`. It asks for no location and draws no user
annotation, so macOS asks for no permission. A staged run (`stagedLaunch`) draws the same markers,
names and trails on a plain equirectangular canvas of the same `MapFraming` region with a 0.1°
graticule, because Apple's tiles
would make two pictures differ, unless its stage sets `real_map` (the site's pictures); the real
map is checked by hand. A click on a row, a marker or an
alert selects it. The inspector (`DecoderInspector`) on a transmitter or a record: its name, id and
protocol, a Name field whose Return writes `labels.json` through `LabelStore` (an empty name
removes the label), how often and when it was heard, its position, altitude and heading (the
altitude in the decoder's own unit when it sends a field `altitude_<unit>`, ADS-B's
`altitude_ft`, else the promoted metres); then the record's line, time, the signal the daemon
measured and its job, every field by the hint's `label` (else its name) with the hint's unit
(hinted fields in the manifest's order, then the rest by name; a number to six decimals; a label
too long for its column cut in the middle; its tooltip the field's name, which `ley watch
--where` takes, then the hint's description: `model: the model that produced the text`), less a
field whose printed value is the record's whole line (speech's `text`, under the summary
`{text}`; `DecoderPages.fieldRows`), the group gone when none is left; and the raw payload as hex,
eight bytes a line, behind `▸ Raw · 54 bytes`, a disclosure in the Radio inspector's look, closed
at launch and then as the person left it whatever record shows (`DecoderSession.rawOpen`); open,
it shows eight lines and "Show all N bytes" for the rest of that record. Raw is left out when
the bytes are the UTF-8 of exactly the line or a field's value shown above (speech's transcript;
`DecoderPages.showsRaw`). With nothing selected it describes
the decoder. Space and the arrows do nothing in Decoders but type into a field. The assistant's
`show_place` takes `decoders`. Unverified until the Mac; the façade's rules are tested in
`DecoderVectorsTests`, `DecoderPlacementTests` and `DecoderPagesTests`, and the check scenes
`decoders-aprs` and `decoders-adsb` drive the page. A decoder whose manifest is `test_only`
(`speech-scripted`, `iqstat`) is listed only by a `--no-hardware` daemon, which the check scenes
run, so they still show it and a person's daemon does not.

**Decoding, seen from the radio** (`DecodedNames.swift`; the façade's `WaterfallTags.swift`;
`../plans/decoders-app.md`, DA-9). The Radio sidebar's top has a row per decoder with a running
or degraded job on a radio (`DecodingRow.rows`, the Decoders sidebar's rule): its symbol in
`good` (`caution` while degraded), its title in `label` and its newest job's count in
`footnote`: while the tags below follow the records, the newest `seq` the window holds of that job
(a job's records are numbered from 1 without a hole; `WaterfallTags.lastSeq`), else out of the
job's `status_detail` (`12 records`, `no records yet`; the age is left out, because the daemon
refreshes the detail every 2 s at most), the whole detail as its tooltip. A click selects
the decoder and shows Decoders. With nothing running there is no row. While the Radio shows,
View ▸ Show Decoded Names is on (the default, remembered under `showsDecodedNames` as the
inspector's toggle is) and a decode job runs on a radio, `DecodedNamesFeed` holds one
`SubscribeRecords` for every protocol, live only. A record tags the waterfall when its job reads
AUDIO (an IQ decoder's records have no frequency of their own inside the capture), its channel
rides the window's capture and the job's frequency (else its channel's) lies inside the capture
(`WaterfallTags.frequency`). The tag is the display's `entity_name` over the record, else the name
it last rendered for that transmitter (an AIS position report has no vessel name), else
`device_id`, and sits on the waterfall's newest row when the record arrived: at most one per
transmitter in 10 s, 32 at most, gone once its row is past the waterfall's height in device pixels
or the capture changes. Each time the subscription opens (the Radio shows, the names come on, a
job starts, the stream comes back), the last minute of every running decoder's records is read
with `QueryRecords` (`AppSession.backfillDecodedNames`; a kept job's, since only those are
stored), and an audio decoder's are tagged on the row their `time` fell in
(`ClippedRows.row(atSample:captureID:)`) while that row still shows, under the same 10 s and 32
rules by the records' times (`WaterfallTags.backfill`), so a packet decoded before the window
subscribed still has its tag. The tags are SwiftUI over the Metal view, a dot in `ink` on the frequency
and the name in `valueSmall` on `ground`; `WaterfallTagLayer` is laid out once per change of the
tags and the overlay moves it by one offset per row, so a row costs no layout. They are hidden
from accessibility, and the waterfall is masked in pictures, so `state`'s `waterfall_tags` is
what the checks read. The check scene `radio-decoding` drives it; `WaterfallTagsTests` holds the
rules.

**Automations** (`AutomationsView.swift`; the façade's `AutomationRows.swift`;
`../plans/automation.md`, AU-4). Under the decoders' rows, an AUTOMATIONS head and a row per
automation the daemon keeps, whoever made it, from the mirror (`GetState` and `Event.automation`,
each whole): the active ones in the order they were made, then those that ended in the last
5 minutes (`AutomationRow.endedShownFor`), dim, with why (`stopped by the app`, `ended: its time
ran out`), after which they drop out; the daemon lists ended ones for 7 days and `ley automations`
shows them. A row is a symbol for its `when` (a clock for a schedule, the radio's waves for a
carrier or a kind this build does not know, `text.bubble` for a decoded record, `flag.checkered`
for a job; hidden from accessibility, as the row's label says what it is), the name, a line of what
it waits for and does, and its counts (`fired 3 times, last 14:00 · next 15:00`), with the limits,
what a carrier must clear, the daemon's words for the radio and the last result as its tooltip.
The line names a carrier by the narrowest name its trigger carries, the one plan channel, else the
band `ley` filled in, else the range (`A carrier on channel 18`, `A carrier in GMRS 462 MHz`, `A
carrier in 462.550–462.725 MHz`; `going down` and `up or down` for the other edges), a record by
its decoder (`An APRS record that matches`), a job by its kind and states (`A scan ending`, `A
recording failing`), and the actions in order (`wakes the assistant`, `listens`, `records`, `adds
to gmrs-log.md`, `notifies you`, `calls a webhook`), more than three folded after two (`listens,
records and 2 more`); a `when` or an action this build does not know is `On a radio event` or
`takes an action`, so a newer daemon's automation is still listed and can be stopped. A carrier
automation's line under it is its radio (`Automation.radio`): `watching · ` and the counts while
its monitor holds the range with nothing up; `carrier on channel 18`, `listening on channel 18`,
`listening and recording on channel 18 +1` (the carrier listen holds, else the strongest, and how
many more are up) in `good` while one is up or listen or record acts, with a dot in `accentRec`
while a recording runs; and `waiting for the radio` in `caution` while a person has the radio,
the daemon's `detail` in the tooltip. The record jobs it created (the daemon starts them under
the automation's id) that the Library lists are a count at the line's end, `.recordings`, which
opens the Library on the newest (`AppSession.selectRecording`). Stop sends `CancelAutomation`;
the row changes when the event says it ended. A row whose
conversation is `WAITING` on a question (not a view tool) in the turn it woke, or with its wake
held behind the question, says `waiting to ask you something` in `caution`, and a click shows the
panel on that conversation (`AssistantController.open`); a wake held behind a turn says `will
wake the assistant when its turn ends`; a question outranks the radio, a carrier outranks a
held wake. Each change of what a row says is a line in the app's log (`automation: auto_… GMRS
log: carrier on channel 1`). A periodic redraw every 15 s moves the times on. With none there is
no section. An automation's own writes come from a `job` client under its id, so the inspector's
change note names it: `The automation "GMRS log" moved this channel to 462.5625 MHz.`
(`ChangeNote.author`); the window still never follows a channel an automation makes of its own,
as it never follows a job's. The check scenes `automations` and `automations-radio` drive it;
`AutomationRowsTests` and `ChangeNoteTests` hold the rules.

**The Library's speech** (`SpeechViews.swift`, the façade's `SpeechRecords.swift`). The speech
decoder's records (protocol `speech`, one per over) are read with `Decoders.QueryRecords`, one
query for a channel's unread recordings: protocol `speech` over their span with a minute either
side, because a record query has no filter on `clip_uri`, and `SpeechRecords.byRecording` sorts the
records to the recordings their `clip_uri` names (`AppSession.loadSpeech`, for the page's channel
and again on each event of a transcription job of a recording, never twice at once; a failed read
waits for the next listing). A read the daemon cut at its limit keeps its lines and the page adds
`(more words not loaded)`. Each recording's `RecordingSpeech` is built once and dropped when its
lines or its manifest change. `RecordingSpeech`
folds them onto parts and overs by `clip_uri` and `over`, dated through the manifest's anchors;
each over shows its newest transcription's line (job ids are ULIDs, so the greatest is the
newest), and the earlier ones stay (`versions`, `shown(job:)`), because records are immutable and
transcribing again adds records. Under each row (`PartSpeechLines`) is its line, the shown line
of its part whose over the row holds (`PartRow.holds(over:)`)
(`SpeechLineView`: the text in `body`, the model and confidence in `footnote` `inkFaint`, the
callsigns as chips), each a button beside the row's, not inside it; a click plays that over alone
(`AppSession.play(part:over:)`): `RecordingManifest.read(at:reusing:)` reads, off the main actor,
the sidecar of each part whose squelch opened for its openings (`RecordingPart.squelchIntervals`),
and on a re-read only the sidecars of parts it did not have; `SpeechRecords.range` cuts the over's
segment by the daemon's own `Segmenter` rule with the speech decoder's pre-roll and hang (half a
second each unless its manifest says otherwise), not the recording's gate pre-roll, so what plays is
what was transcribed; `StartPlayback` takes it as a sample range, and `PartPlayback.playingOver`
marks the line playing. A part whose openings were not read plays whole and marks no line. On a recording's first row, and in the inspector, a running transcription shows `Transcribing · 3
transmissions so far`, a held-up one the daemon's `status_detail` in `caution`, a failed one its
reason in `accentRec`; once none runs and the recording no longer records, transmissions without
a line are counted, `12 of 20 transmissions transcribed` (`SpeechRecords.coverageLine`), with
Transcribe again… beside it on the page, which runs the whole recording again (the newest line of
each over wins). A row's context menu and the inspector hold Transcribe, Transcribe again…
and Export words… (`SpeechActions`). Transcribe asks `ley transcribe`'s question in a confirmation
dialog (the minutes from `squelch_open_ms`, else the sidecars, and the decoder's hosts), then starts
the kept decode job with `source_uri`; Transcribe again… first offers the speech model (the one in
use, then the catalogue's, or Custom… and typed), sets it as the speech feature's model, and puts
it back if the daemon refuses the job, clearing it when none was set before. Transcribe is absent while no speech decoder is installed or it needs a key and
none is set (`SpeechRecords.canTranscribe`), and on a recording with no openings. Export words…
writes the shown lines through `NSSavePanel`: plain text, `[14:03:20] text (W6ABC)` a line, or SRT
timed from the recording's first sample through each part's capture's anchor, so the gaps between
parts are kept; a line nothing dates is left out of the SRT and counted in the log. The sidebar's
search also matches what was said: while the field holds words each channel's unread speech is
read, one query a channel, and a channel matches when one of its shown lines holds the words
(case-blind), and a row's click or Return selects the part and the over, opens its day if it is
under EARLIER, and scrolls the page to the line (`selectedOver`). Unverified until the Mac; the fold, the ranges, the search and both exports
are tested in `SpeechRecordsTests`.

**The audio ladder** (`AudioLevelsView.swift`, `AudioLevelsFeed`). Between the reading and the
log, the panel draws the meter `ley levels --watch` draws:
the demod tap's spectrum at 1024 bins and 20 rows a second, one subscription per channel and only
while the panel is shown, summed into nine octave bands by the façade's `BandLevels` and moved by
`LevelBar`'s ballistics on the capture's sample clock. Its rms and peak are the meter's
`audio_dbfs` and `audio_peak_dbfs`, numbered under the pair with an en dash for a silent interval
(the daemon's −200) and an em dash before the first meter, and a closed squelch leaves every bar
unlit, because the
demod tap carries the discriminator's noise between transmissions. The view was written in the
container and is unverified until it runs on a Mac.

## Settings

The app menu's Settings… (⌘,) is SwiftUI's `Settings` scene, which `LeylineApp` declares beside
the window with the same `AppSession` in its environment. `SettingsView` is the window: a tab per
pane, one today, AI. It is forced dark with `.preferredColorScheme(.dark)`, as the main window is,
whatever the system's appearance: `Theme`'s colours are literals drawn for a dark ground, and a
Settings window that followed a light system would put that ink on a light ground. Giving every
token a light value is the larger change and waits for a pane that needs it. The pane's controls
take the palette by role rather than the system's blue: a text field is `raised` with a `border`
edge that is `borderFocus` while it has the focus, and no system focus ring; the usage period is
two plain buttons drawn as the toolbar's `Radio | Library` switch, because a segmented `Picker`'s
selected segment is the system's accent; and anything the system still tints takes `inkTertiary`,
as the volume slider does. The tab above the pane is the system's and stays as macOS draws it.

**The AI pane** (`AISettingsView`) renders the mirror's `ai` and `usage` through the façade's rows
in `AISettings.swift` and writes through four session calls, each one unary RPC as recordings and
bookmarks write (the coalescer carries parameter writes only): `addKey`, `checkKey`, `removeKey`
and `setFeatureModel`. A row changes when the daemon's `ai` or `usage` event arrives, so a key
`ley ai add` stored appears at once and one the pane added appears the same way. The outcome of
each call is one line, `settingsNotice`, at the top of the pane; the window's own `notice` shows
over the waterfall, where a person in Settings would not see it. The key typed into the
`SecureField` is held in the form's state until the daemon has it and in `addKey`'s request,
and nowhere else: not in the session, not in a log line. The field clears the moment Add is
pressed and gets the key back only if the daemon did not store it, so a mistyped key can be
corrected. It also clears when a window closes, on `NSWindow.willCloseNotification`, because
`onDisappear` is not reliably sent to a `Settings` scene's content when its window closes. The
field opts out of AutoFill with a content type of the app's own (`com.leysdr.api-key`), which no
AutoFill source answers: as a plain secure field it read as a password one, the system opened its
password list at it (1Password's among them), and closing Settings with the field focused brought
the window straight back to show the list.

The pane has three groups. **Keys** lists each key with its provider, label, last four characters,
when it was added, last used and last checked, the check's outcome (`good` accepted, `recording`
rejected, `caution` unavailable) and the provider's words, with Check and Remove; Remove asks
first, because the daemon ends every job and conversation using the key. The Add form takes the
provider from `ProviderCatalog`, a label, the key and, for an OpenAI-compatible server, its
endpoint. **Features** has a provider picker and a model picker per feature (a field for a
provider whose models are typed), and under them what the shown choice sends to which host, so a
choice is read before it is made: for the assistant, the conversation and the tool results,
which include frequencies, decoded records and speech text; for speech, the squelch-open audio;
the endpoint's host when the key has one; and "nothing leaves the Mac" for an on-device engine.
**Usage** is a table by UTC day since the day 30 days back (`ley ai usage`'s default) or by month
over the whole ledger, summed over jobs and conversations as `ley ai usage` sums them, its empty
columns left out, with a total row and the note that the numbers are what the workers reported.
The pane names a provider as its rows do, in its sentences too (`Anthropic key …0042 added`,
"Remove the Anthropic key?", "No OpenAI-compatible key is set yet"; `ProviderCatalog.name`);
`ley ai` keeps the ids (`anthropic`, `openai`), which are what `ley ai add` and `ley ai use` take.

With no key and no on-device engine set, the pane shows what each feature does and would send,
and the Add form, and nothing else; `AppSession.hasAnyAI` is that flag, and any AI control
outside Settings shows only while it holds (`../design/ai.md`, "Context"). The catalog lists
Anthropic with its three models and an OpenAI-compatible server; no speech provider is listed
until one is chosen by measuring the candidates on receiver audio (`../design/ai.md`,
"Providers").

On Linux the rows, the privacy sentences, the flag and the usage fold are tested in
`AISettingsTests`, and the calls the session makes against the daemon in
`AISettingsDaemonTests`; the pane itself and the scene are never compiled there.

## The assistant panel

The assistant's conversation is daemon state (`../design/ai.md`, "The assistant"), and the panel
is one client of it, as the test harness `ley ask` is another: it renders the conversation and moves
it only through the `Assistant` RPCs. It is a column of `Theme.Layout.assistantPanel` on the
window's right, beside the inspector, shown while `AppSession.assistantShown` (the toolbar's toggle
beside the inspector's, and View ▸ Show Assistant, ⇧⌘A; remembered in the defaults) and `hasAnyAI`
both hold, so the panel and its toggle appear only once a key or an on-device engine is set; the
menu item is disabled until then rather than left out, because a `Commands` body is not
re-evaluated. The window's minimum width (`Theme.Layout.windowMinWidth`) grows by the column's while
it shows, so the canvas keeps its room beside the sidebar, the inspector and the column. The column
is in `MainWindow` beside both places' bodies rather than inside each, so a switch of place, the
assistant's own `show_place` included, leaves the transcript, its scroll and the field alone.

**The conversation** (`AssistantController`, in the façade, with the RPCs behind `AssistantCalls` so
its rules are tested without a daemon). The window starts a conversation with `StartConversation`,
declaring the app's view tools and naming no provider or model, so the daemon uses the assistant
feature's; the first message starts one when none is going, and New Conversation ends the one shown
and empties the panel. `SendMessage`, `ResolveAction` (Allow, Allow in this chat, Decline),
`StopTurn` and `EndConversation` are the other calls. The controller holds the newest copy of the
conversation by `seq`, from the replies, from a `WatchConversation` stream that resumes from the
`seq` it holds after a drop, and from the mirror's `conversation` events, which the session passes
on. A refusal is a notice: `CREDENTIAL_MISSING`, `CREDENTIAL_REJECTED` and a start's
`FAILED_PRECONDITION` (no model chosen) point to Settings with an Open Settings button; a
`FAILED_PRECONDITION` on any other call means the conversation moved on first and says nothing; an
unknown id marks the conversation gone, deleted by another client or dropped by the daemon's
retention; a daemon restart does not, because the daemon keeps conversations on disk. A deleted
conversation stays in the mirror, last seen `ENDED`, until the next `GetState` snapshot, since the
contract sends no event for the deletion itself. The session copies the controller's state out on
every change, as it copies the mirror's.

**The rows** (`AssistantModels.swift`, `AssistantStepDetail.swift`). `ConversationView` turns the
conversation into turns. Your message sits at the right on a `raised` bubble, at most
`Layout.assistantBubbleMaxWidth` (about 80 % of the column) wide; the assistant's reply runs the
column's width with no bubble, under its steps. Both are `inkSecondary` in `Font.reply` with
`replyLeading` between lines (`ink`, the brightest, is kept for the field's typing). The header,
the transcript, a step and its opened body, a card, the token line and the field share one left
edge, `Layout.assistantInset`; your message and the turn that answers it are one exchange,
`assistantInTurnGap` apart inside and `assistantTurnGap` from the next. Each tool call is a step:
a chevron, the tool and its arguments (a single argument is its value alone, several are
`name value` pairs, cut at 80 characters; `ley ask`'s line without its arrow) and a state word at
the right (`running`, `done`, `failed`, `asks`, `in the app`, `declined`, `stopped`). Opened, the
step lays out its `StepDetail`: the gate's reason when it asked, the arguments as `key value`
lines, and the result as a table when its JSON is rows (an array of objects, or an object holding
one: the name, the frequency and the mode, eight rows and `… 179 more`), else as its prose with the
blank lines folded. The box is at most twelve lines tall and scrolls inside, and `JSON` beside it
shows the indented JSON instead (`Readable` puts the lines back). While the assistant is on a turn and no step of its newest
turn is `running` (`ConversationView.isWaitingOnModel`), the model is thinking, and a waiting row
under the turns says so: a small spinner and `thinking…`, with the seconds from three on
(`thinking… 4s`), counted from the conversation's `last_turn_at_ns`, so the count starts again
after each step (`cli-style.md`, "A wait says so, and leaves nothing behind"). As that rule asks,
it is drawn only once the wait has gone on for 300 ms, so an answer that comes straight back does
not flicker it; unlike a terminal's progress line, it has a spinner, which a window can draw
without redrawing text. A running step is its own sign, so the row is absent then, and
nothing of it stays once the turn moves on. A stopped turn ends with `Stopped.` in `inkFaint`,
after any steps it took (`TurnRow.stopped`): a turn whose `stop_reason` is `STOPPED`, which the
worker sets on a turn a stop ended and the daemon on one it closes for a stop, an empty one
included (`assistant.md`, "The loop"). A turn that ended at the step bound or the output limit
says so in its own text and is not `Stopped.`. A call waiting for approval is a card with the
question, a line in `inkSecondary` under it when the gate's reason (`assistant.md`, "The gate")
says something the question does not, and a button per answer the call offers
(`PendingQuestion.offers`): Decline, Allow in this chat when the call can be granted for the rest
of the conversation (never a delete or a cancel of another client's job), both plain text, and
Allow, the one filled button, none on Return. The three sit on one line in that order, which they
fit in the column's 320 pt; Allow in this chat goes on a line of its own over the other two only
when they do not. The question says what
the call would do in words and never shows a tool's name or an id ("The assistant wants to remove
the APRS bookmark."): the daemon's question carries the tool, its arguments and the reason, and
no sentence, and the reason says why it asks rather than what, so `AssistantWords.action` builds
the words from the tool and its arguments, names an id by its kind (`delete a recording`) and
reads a tool it does not know as `use the list presets tool`. The reason is written for the model
too, one clause per gate row joined by `; `, and names arguments and ids, so
`AssistantWords.cardReason` turns it into the line: a clause that restates the question (a
bookmark's removal, a CHIRP import) goes, a take-over says whom it takes the radio from by the
kinds of client the refusal before it named ("It takes the radio from the window.", or "from
whoever is using it" with no refusal) and never shows `take_over`, the other rows say what they
add in a sentence (a delete's files, a kept job, a webhook), and a clause it does not know is
kept as the daemon wrote it. The step's opened body keeps the reason as the daemon wrote it. Once one is pressed all three are disabled, and a click meanwhile is dropped, until the
daemon replies to that answer, so a second click sends no second answer; a question still pending
after a failed answer can be answered again. The app starts every conversation in the default mode,
in which questions are asked; the panel has no switch for the mode that asks nothing. Stop shows
while the assistant thinks and while it waits on one of the app's view tools. The usage line under
the transcript is the mirror's usage lines whose scope is the conversation, summed: `3 requests,
1.2k in, 400 out`, with the tokens the provider's cache served when there were any; never a price.
The field is never disabled, so the next message can be written while the assistant thinks or
waits. Return sends only when the daemon would take the message: the conversation is idle, over
or lost (an over or lost one is replaced by a new one), and no message is on its way. Otherwise
Return does nothing and the text stays, and while the field holds text a line under it says what
Return waits for (`AssistantWords.returnWaits`): `Return sends once the assistant is done.`, or
`Return sends once you have answered.` while a question card shows. Return does not queue the
message: once the turn ends, Return sends it. The text is the session's `assistantDraft`, not the
field's own state, so it outlives the field being made again: what was typed while a card waited
is still the draft once the card goes. The field also keeps its own flag from Return until
the daemon replies, because `assistantSending` reaches the view only once the controller's change
is copied to the session, and a second Return in that gap would send the message twice. A message
the daemon did not take goes back into the
field, above anything typed while it was on its way. `TuningKeyGuard` keeps Space and the arrows
in the field.

**The view tools** (`AssistantViewTools.swift`). The app declares three, each named by the
worker's rule (1 to 64 letters, digits, `_` or `-`, no radio tool's name; `assistant.md`, "The
tools"): `show_band` (`{band}` by name or alias, or `{from_hz, to_hz}`), `select_recording`
(`{recording, part?}`, an id or a `ley://recordings/` URI) and `show_place` (`{place: radio |
library | decoders}`). The daemon routes each call to the app as a call awaiting the client; the controller
performs each call id once: the input is parsed, and a bad one is an error answer the model reads,
never a crash; the session performs the rest on the main actor (`ViewToolPerformer`) and the answer
goes back with `AnswerViewTool`, prose and JSON. An answer that does not reach the daemon is kept
and sent again after the watch's backoff, without performing the call again; a
`FAILED_PRECONDITION` means the conversation moved on and ends it. None of them moves the radio. `show_band` fits the
view to the part of the range inside the span the radio captures, as wide as that part and no
narrower than the spectrum's bins allow, centred on it (`ViewWindow.fit`; a band by name gets
the same half-channel padding as picking it), and its JSON gives the
`span_hz` shown. It sets the same view the band rail's thumb, zoom pair and edge marker set
("The view" below), so a later tune outside the view, from any client, brings the view to the
tuned frequency, and one inside it leaves the view where `show_band` put it; a
range the span does not reach is an error answer
saying to tune, because retuning goes through the radio tools and their don't-disturb check.
`select_recording` goes through `AppSession.selectRecording(id:part:)`, which sets the place, the
Library's channel row and the part URI as the Library's own clicks do, and is the one way to
select a recording from outside the Library's views. `show_place` sets the place.

**A note on a step** (`AssistantPanel.swift`'s `NoteCardView`; the façade's `NoteCard.swift`;
`../plans/automation.md`, AU-1). A `write_note` or `read_note` call that is done and did not fail
carries a card under its step, open or closed: the note's name, from the result's `name` (the
tool's contract), else the call's `name` argument, then Open and Show in Finder. The card finds the
file through `ResolveLocalPath` of `ley://notes/<name>` (the result's `uri` when it names a note)
when it is drawn and again before either button acts, so a note deleted since is not opened.
While there is no file on this Mac (no daemon, a deleted note, a daemon on another Mac whose path
is not here) both buttons are disabled and their tooltip says why (`NoteCard.unavailableWords`,
`NoteCard.missingWords`). The panel never shows what a note says: Open hands the file to the app
the system opens it with, and Markdown is not rendered.

**Attribution** (`ChangeNote.swift`). The inspector's identity has one line under the channel's
frequency and mode when another client changed the channel or its radio last, from the mirror's
`changes`: "The assistant set the squelch to -45 dBFS.", "Another terminal set the mode to AM and
the width to 25.0 kHz." A channel another client made, which the window follows, reads as a tune
from the mirror's `made`: "The assistant tuned to 162.400 MHz NFM.", and with a later change by
the same client, "… NFM and set the mode to AM." The squelch a tune sets right after making the
channel (from off) is named when it was a level, "The assistant tuned to 162.400 MHz NFM and set
the squelch to -42 dBFS.", and left out when the channel says it was measured
(`Channel.squelch_source` `AUTO`): a squelch measured on auto is not a level anyone chose. The
rule is the same for every client. A measured level set later is named with "(auto)" after it, as
`ley` names it. The words and the names are `ley`'s change lines (`whoChanged`): the
assistant is the MCP client labelled `assistant`, as the worker's tool server dials. A change is
shown only while the channel and its radio still hold the values it set, so an unattributed
change since (the daemon's own) never leaves the note naming a stale value, and the line goes as
soon as this window changes the channel.

On Linux the rows, an opened step's lines, the card's words, the view tools' parsing and answers,
the view window, the focus rule and the attribution fold are tested in `AssistantModelsTests`,
`AssistantStepDetailTests`, `AssistantViewToolsTests` and `ChangeNoteTests`; the controller's rules (the watch resuming from its `seq`, a forgotten
conversation, a call performed once and its answer sent again, another conversation ignored) in
`AssistantControllerTests` against a fake `AssistantCalls`; and the conversation against the
daemon in `AssistantDaemonTests`; the panel, the toggle and the session's
side are never compiled there.


## Palette and type

Every value below is in `Theme.swift`, under the names given here, and a view uses no colour or
font that is not one of them. `make app-lint` runs `scripts/check-theme.sh`, which fails on a
colour, system font or hex value anywhere else in `LeylineApp`, a shorthand system colour
(`.black`, `.secondary`) passed to `foregroundStyle`, `fill`, `background` and the like or listed
in a gradient's `colors:` included. `PaletteTests` fails when the
palette table and `Theme.swift` disagree, and when an ink falls under its WCAG contrast floor on
`ground`, `chrome`, `panel`, `raised` or `selected`: 4.5:1 for `ink`, `inkSecondary` and
`inkTertiary`, 3:1 for the three fainter inks. `inkFaintest` is the lowest grey that clears 3:1
on all five; its closest is `selected`, at 3.02:1.

### Palette

| token | value | used for |
|---|---|---|
| `ground` | `#0B0D0F` | the window's ground, spectrum and waterfall backing |
| `chrome` | `#17191C` | titlebar and transport bar |
| `panel` | `#101315` | the sidebar |
| `panelHeader` | `#0E1113` | the band rail, and any strip that labels a panel |
| `raised` | `#14181B` | a control's ground inside the chrome; a selected row's ground |
| `selected` | `#1A1E21` | a selected sidebar row |
| `hairline` | `#1C2125` | a divider inside a panel |
| `border` | `#23282C` | a divider between regions, a control's edge; a pop-up's ground inside the chrome |
| `borderStrong` | `#2A3034` | a control that accepts a drag; a popover's ground edge |
| `borderFocus` | `#3A4044` | the tuning field, an open popover |
| `ink` | `#E7E9EA` | primary text, the tuned frequency |
| `inkSecondary` | `#C5CACD` | a row's label, the assistant's reply in its panel |
| `inkTertiary` | `#9BA1A6` | a value beside a label, a descriptive clause |
| `inkMuted` | `#7A8185` | a unit, a subtitle |
| `inkFaint` | `#6B7276` | a section header |
| `inkFaintest` | `#63696E` | a footnote under a control |
| `inkDisabled` | `#4A5054` | the tuning field's digits with nothing tuned |
| `accent` | `#E8814A` | the tuned channel, and nothing else |
| `good` | `#2FB6A3` | squelch open, a connected device, a bookmarked frequency |
| `caution` | `#C9C06A` | off tune, overdeviating, the radio clipping, a channel outside the capture; the ramp's fourth stop |
| `recording` | `#B8483C` | the radio clipping: the waterfall's clipped-row marks, the gain slider's knob |
| `meterWell` | `#000000` | the left end of the squelch meter's container, fading to the ramp's first stop |
| `accentRec` | `#E5484D` | what is being kept: the Record transmissions switch, the live row's dot, a recording bookmark's dot, the time gutter's kept bars |

`recording` and `accentRec` are never on one element, so red on a control always means kept and
red on the waterfall's edge always means clipped.

The level ramp keeps the terminal's hue order (`cli-style.md`, "3a. The level ramp") and runs
cold to hot for the app's dark ground, six stops from near-black to cream:

```
#10262B  #14555A  #2FB6A3  #C9C06A  #E8814A  #F6E6DA
 cold end                          cold end + 40 dB
```

**The hot end is 40 dB over the cold end, fixed**, not the loudest level on the band: a hot end
that moved with the band's peak dimmed a transmission already drawn when something louder keyed
up anywhere in the capture, off screen included. Six stops over 40 dB is about 8 dB a stop;
anything 40 dB over the cold end is cream. The cost is that a weak band no longer stretches to
reach the last stop.

**History never changes under the person reading it.** The owner reported on 2026-11-29 that
the waterfall "changes unpredictably: changing mode; changing frequency; during and after a
transmission". Every row was coloured on every frame from one floor, so each move of that floor
repainted all 2048 rows, and the rows were placed by the capture's current centre, so a centre or
rate move slid the whole history off the frequency it was heard on. The waterfall now keeps, with
each row of its ring, where the row was captured and the level terms it was drawn with
(`WaterfallRows`, in `LeylineClient`):

- **A row is drawn at the frequency it was captured at.** Each row keeps its frame's `center_hz`,
  `span_hz` and `tuning_generation`, and the shader projects each row by its own geometry
  (`RowProjection`), so after a move of the centre or the rate the older rows stay under the
  frequencies they were heard on and scroll sideways or narrow with the axis; the pixels a row
  does not reach are `ground`. Zoom and pan re-project every row, because the ring holds raw dB.
  The rows of the first quarter second after a move are drawn as `ground`, a gap: a radio goes on
  delivering samples taken at the old centre after the new one is set (218 ms on an RTL-SDR at
  2.4 MSPS, `../design/scan.md`, "Settling"), and the daemon labels them with the new one, so
  drawing them would put the old band at the new frequency.
- **A row keeps the floor it was coloured from.** Each row belongs to a level epoch
  (`LevelEpochs`), and its cold end is its epoch's floor plus 6 dB (`SpectrumFeed.noiseHeadroomDB`:
  noise spreads a few dB either side of the median, and with the cold end on the median half of
  it had colour and the picture was a teal haze). An epoch's floor is the median of its rows'
  medians over its first second on the capture's clock, rounded to 1 dB, and is then frozen.
  Until it settles the epoch's rows are drawn with the floor the epoch before ended on, so there
  is no flash at an epoch's start, and when it settles that second of rows takes the settled
  floor; the first epoch, with none before it, is drawn with the medians so far.
- **An epoch begins** when the rows' tuning changes (a centre move, a rate change or another
  capture: `retune`, `rate`, `capture`), at a gain change (`gain`) and at View ▸ Re-level
  Waterfall (`relevel`), for when the band's noise has moved and the epoch's floor no longer suits
  it. Nothing else moves the floor: a transmission, however strong or long, a mode, a bandwidth
  and a squelch change are all inside one epoch.
- **The squelch is not the cold end any more.** Until 2026-11-29 the cold end was the squelch
  converted to a level per bin, so that dragging the marker darkened the noise, and "only a
  squelch change recoloured" the history. That tied the waterfall to the channel: the per-bin
  squelch depends on the channel's bandwidth, so a mode change recoloured every row, and so did a
  squelch drag. The squelch is shown on the spectrum and the inspector's meter, which are about
  the channel; the waterfall is about the band.
- **Rows are `ROW_MAX`**: each is the loudest of the looks across its 33 ms (up to 64, one per
  capture block; `state.waterfall.looks_per_row`), so a transmission is drawn whole rather than
  speckled by one 2048-point transform per row (`../design/signal-views.md`, "The snapshot
  problem"). The floor is taken from the same rows, so the upward bias of a maximum over looks is
  in the floor as in the rows and cancels. The spectrum keeps its own `ROW_SNAPSHOT` subscription,
  the rows `ley spectrum` reads, so its trace, its peaks and the auto squelch measured from it
  agree with the terminal's.

The spectrum's floor, the dashed rule and the readings' "over the floor", is held another way
(`HeldFloor`): it falls as soon as the smoothed snapshot median is 4 dB under it, rises only
after the median has stayed 4 dB over it for 5 s on the capture's clock, and is re-taken at once
after a move of the capture, by this window or any other client, or a gain change, as is the max
hold. The rise waits because a keyed handheld that clips the radio lifts the whole band's median
with overload spurs for as long as it transmits.

What sits over the waterfall is the present, not the history: the tuned band is drawn the whole
height at the channel's frequency and width now, and the decoders' tags at the frequency each was
decoded on, so after a centre move both stay with the rows heard there. The spectrum's live trace
is drawn at its own row's centre and span (`SpectrumFeed.latestSpan`).

`accent` and the ramp's fifth stop are the same orange, so the tuned channel matches the top of
the ramp. As a result **nothing else in the window may use orange**, or the tuned channel becomes
hard to find. Check on a real waterfall that a strong signal inside the tuned band is still
visibly inside it before treating the value as final; if the fill does not show it, the band's
1 pt edges must.

### Type

SF for the interface and SF Mono for anything a person compares digit by digit. **No font is
bundled**: Space Mono and Space Grotesk are not on macOS, and bundling a font for one small role
costs a package resource and a licence entry, so section headers are SF Mono and the channel's
name is SF, each at the size and tracking the role calls for.

| role | token | face | size | notes |
|---|---|---|---|---|
| tuned frequency | `frequency` | SF Mono | 29 | tabular figures, `-0.02em` tracking |
| the channel's name in the inspector | `name` | SF | 21 medium | `-0.015em` tracking |
| signal readout | | SF Mono | 21 | tabular |
| body, control labels | `body`, `label` | SF | 12.5–13 | |
| the assistant's reply, your message in its panel | `reply` | SF | 13 | 3 pt of extra leading (`replyLeading`) |
| a value beside a label | `value`, `valueSmall` | SF Mono | 10.5–11.5 | tabular wherever it changes |
| section header | `section` | SF Mono | 9.5 | uppercase, `0.14em` tracking |
| a table's column head | `columnHead` | SF Mono | 8.5 | the inspector's log |
| a clause under a sentence | `aside` | SF | 11.5 | |
| footnote under a control | `footnote` | SF | 10.5 | |
| an SF Symbol in a control | `glyph`, `transportGlyph`, `arrowGlyph`, `closeGlyph`, `checkGlyph`, `fieldGlyph`, `buttonGlyph`, `rowGlyph`, `editGlyph`, `panelGlyph`, `toolbarGlyph` | SF Symbols | 6–16 | one token per role: a chevron, the × on a banner, a search field's glass |

Every number that changes while you watch it uses tabular figures, without exception, so a
frequency does not change width while tuning.

## Brand

The mark and the splash are the SVGs in `../design/brand/`, drawn in code rather than loaded,
so they take `Theme`'s colours at any size. `BrandMark` is the
ring and dot at a `size` in `accent`, its ring's outer edge on the box; the toolbar's first leading
item is the 13 pt mark and `Leyline` in `label`, and the window's title is removed from the toolbar
with `.toolbar(removing: .title)` so the word is drawn once while the Window menu still lists the
window as Leyline. The first window of a launch opens under `SplashView`, whose clock is
`MainWindow.playSplash`: the 26 pt mark, `leyline` and `SOFTWARE DEFINED RADIO` fade in over
`Motion.splashFadeIn` (0.4 s); the splash holds until the daemon is live, at least `splashMinHold`
(1.2 s) from its first frame and at most `splashMaxHold` (2 s); then, over `splashExit` (0.7 s,
ease-in-out), the words fade, a ring grows from the mark to the window's diagonal while its line
thins to nothing, the mark flies to the toolbar's and shrinks to its size, the toolbar's items fade
in, and the splash's ground is swept away from the top down. The flight is an offset and a scale
measured in the window's coordinates (`WindowFrameProbe`), not a `matchedGeometryEffect`, because a
toolbar item is hosted outside the content's view tree; the toolbar's ground is hidden while the
splash shows so the mark can reach it. With Reduce Motion on, the exit is a `splashReducedFade` (0.3
s) cross-fade. Every size is a `Layout.splash*` or `brand*` token read off the SVGs. The icon is
drawn by `scripts/render-icon.swift` at bundle time (the mark on `ground` in the macOS icon tile, 16
to 1024 px, then `iconutil`), and `bundle-app.sh` puts `AppIcon.icns` in `Contents/Resources`, which
`Info.plist` names as `CFBundleIconFile`; `make app-run` runs no bundle and shows the generic icon.

## Building and running

On the Mac (Xcode 26, the same as the engine):

```sh
make app          # swift build in app/: the façade and the app
make app-run      # the window, straight from the package: no bundle, no signature
make app-bundle   # app/dist/Leyline.app, ad-hoc signed, with the check harness; --with-daemon via BUNDLE_ARGS
open app/Package.swift   # or: Xcode, with previews; Product > Run runs LeylineApp
```

`make app-run` runs the bare executable, which SwiftUI accepts (a window, the menu bar, the
process name in the Dock). The bundle adds `Info.plist` (identifier `com.leysdr.app`, the
version from `VERSION`), resource bundles beside the binary, and a signature; with
`--with-daemon` it carries what a distributed build ships: `leylined`, `ley` and the decoder
programs under `Contents/Helpers`, which holds code only (codesign refuses any other file there);
the decoder manifests under `Contents/Resources/decoders` and the licence texts under
`Contents/Resources/licenses`; the driver libraries under `Contents/Frameworks`, with
`drivers.json` in `Contents/Resources` (`../decisions/S3-usb-posture.md`); and the daemon's
launch agent, `com.leysdr.daemon.plist`, under `Contents/Library/LaunchAgents`. The agent's
source is `app/Sources/LeylineApp/com.leysdr.daemon.plist`, excluded from the target; it runs
`Contents/Helpers/leylined --log-file ~/Library/Logs/Leyline/leylined.log`, because launchd
expands no `~` and the daemon expands it itself. On launch the app registers it through
`SMAppService` unless `~/Library/LaunchAgents/com.leysdr.daemon.plist` exists (a source build's
`ley daemon install` owns the label) or `LEYLINE_SOCKET` is set (`DaemonAgent`).

The app links Sparkle 2, which SwiftPM downloads as a binary target only when the manifest is
evaluated on macOS; the committed `Package.resolved` is the macOS graph. A distributed bundle
carries `Sparkle.framework` in `Contents/Frameworks`. `Info.plist` names the feed (`SUFeedURL`,
`https://leysdr.com/updates/appcast.xml`) and the EdDSA public key (`SUPublicEDKey`), and the
updater starts only in a `.app` bundle with that key and without `LEYLINE_SOCKET` or a stage
file (`AppUpdates`), so `make app-run` and the screenshot runs check for nothing. Sparkle compares
`CFBundleVersion`, so it is a number that only grows; the `git describe` string is the
`LeylineBuild` key. `CODESIGN_IDENTITY` signs for real; `make release` signs with the hardened
runtime, notarizes and builds the disk image (`release-checklist.md`, "The signed build").

The waterfall's shader is Swift source compiled at launch, not a `.metal` resource: `swift
build` does not produce the `default.metallib` Xcode does, so the
source lives in `WaterfallShader.swift` and a compile failure is a sentence in the window rather
than a dark panel (`swift-style.md`, "AppKit and Metal").

In the container and on Linux CI, `make app` builds the façade and `make app-test app-e2e` runs
both suites against the Linux-built daemon; the SwiftUI target does not exist there. `make app-format` runs swift-format over the package with the
configuration in `app/.swift-format` (`swift-style.md`, "Files"); run it before a commit. Anything
under `#if canImport(SwiftUI)`, `Metal` or `AppKit` is never compiled on Linux, the same trap
`setup.md` records for Accelerate: a green Linux run does not compile any view.

## Staged runs

The harness behind this section (`Staging.swift`, `Control.swift`, `AccessibilityTree.swift`'s
walk, `WindowPicture.swift`, `DeterministicFrames.swift`, the region probes and the waterfall's
offscreen picture) is compiled only under the `LEYLINE_STAGING` condition.
`scripts/bundle-app.sh` builds with `-Xswiftc -DLEYLINE_STAGING`, so `make app-bundle`, `make
shots-bundle` and `make app-check` carry it; `scripts/release.sh` passes `--no-harness`, so a
notarized build has none of it and ignores `LEYLINE_APP_STAGE` and `LEYLINE_APP_CONTROL`, and
the release fails if its executable holds one of the harness's names. `make app`, `make app-run`,
the edit hook and Xcode build without it: a change to the harness is compiled by `make
app-check` (or `cd app && swift build -Xswiftc -DLEYLINE_STAGING`). The façade's side
(`ShotStage`, `AppControl`, `KeyChord`) is always compiled and tested. The flag reaches every
target, so a release build after a check recompiles the app's dependencies once.

`LEYLINE_APP_STAGE` names a stage file, and the app then sets its window to it for the site's
screenshots (`../plans/site-shots.md`, "App shots") and for check runs. `leyshots` writes the
file. A scene with a `clock` starts its daemon at that time today (`leylined --wall-clock`), and
`leyshots` gives the app the same time in `LEYLINE_APP_WALL_CLOCK`: a staged app reads the
daemon's dates against it (`daemonNow`), so a transmitter ages out and an ended automation drops
out at the same point of a scene at any hour. The stage file holds JSON that `ShotStage` decodes,
and every key is optional:

| key | what the app does |
|---|---|
| `window` | `{"width":1440,"height":820}`: sets the window's frame to this many points, toolbar included, keeping its top-left corner. The frame is not autosaved. `leyshots` launches the app with `-ApplePersistenceIgnoreState YES`, so no saved window is reopened. |
| `inspector` | shows or hides the inspector |
| `select_bookmark` | tunes the first bookmark with this name, as a click on its sidebar row does |
| `import_chirp` | an absolute path to a CHIRP CSV, imported through File ▸ Import CHIRP…'s code path, so the notice prints the import's real counts |
| `expanded_band` | opens this sidebar row (`2m`, the id in `bands.json`), as its chevron does |
| `place` | `radio`, `library` or `decoders`, as the toolbar's switch sets it |
| `decoder` | in Decoders, selects this decoder by name or alias as a click on its sidebar row does, once `ListDecoders` has answered, and waits up to 10 s for its last day's records |
| `decoder_tab` | the decoder page's tab: `log`, `table` or `map`, as its switch picks it; a tab the decoder lacks shows the log |
| `select_transmitter` | shows this transmitter, by `device_id`, in the Decoders inspector as a click on its row does, once a record of it has landed (10 s at most) |
| `real_map` | `true` draws the Decoders map with MapKit's tiles, as a launch that is not staged does, instead of the staged run's plain canvas. For the site's pictures only: the tiles differ from run to run, so `leyshots check` refuses it, and the window's own picture (`snapshot`) leaves them out, as it leaves out every Metal layer, so a scene that sets it is taken with `screencapture` |
| `select_part` | selects this row (a transmission) of the Library's selected channel without playing it, counted from 0 down the page's recent days |
| `decode_with` | runs this decoder, by name or alias, over the selected transmission's recording through its Decode With item's code path, once the decoders are listed and the item is offered (10 s at most); a context menu is out of the command file's reach |
| `play_part` | with `select_part`, plays that transmission for 0.4 s and pauses it, as a click and a second click do, because the Library draws only the playing row as current |
| `assistant` | shows or hides the assistant's panel, as its toolbar button does; the panel draws only while an AI provider is set up |
| `channels_picker` | opens this sidebar row's Channels… popover |
| `settings` | `true` opens the Settings window through the app menu's Settings… item, as ⌘, does, and waits up to 5 s for it; `false` closes it |
| `settle` | the seconds the window keeps drawing after the stage is applied, before the regions are measured |
| `on_air` | after `settle`, waits up to 30 s for an over to start and keep the tuned channel's squelch open through 1.5 s, so the readings and audio meters are live in the shot with the rest of the over to come; an over already on the air when the wait begins, or one that ends sooner, is passed over for the next. The scene needs a squelch level set |
| `focus_filter` | after `settle`, gives the sidebar's filter field the focus, as Go to… (⌘G) does |
| `hide_engine_label` | `true` leaves out the model and confidence after each over's words in the Library (`scripted · 100%` with the scripted speech engine), so a shot shows the words without naming a model that did not run; a launch that is not staged always shows them |
| `zoom` | the spectrum and waterfall's width in Hz, as the band rail's − and + set it, centred on the tuned frequency; held between the narrowest the spectrum's bins allow and the capture, and refused under 1000 (the factor 1 to 8 it once took) |
| `scan_band` | with `expanded_band`, presses that row's Scan band as a click does and waits up to 60 s for the sweep to end before `settle` starts, so its hits show |

A staged run shows no splash, so its first frame is the window. It writes nothing to
UserDefaults and does not reopen the last band, so a staged run neither changes nor depends on
the person's own settings. AppKit writes some keys of its own all the same (a window's frame
under `NSWindow Frame …`), so `leyshots` never launches the bundle it is given: it launches a
copy in `tmp/staged-app/` whose `CFBundleIdentifier` is `com.leysdr.app.staged`, ad-hoc signed
again and remade only when the source's executable or `Info.plist` changes. Its defaults, saved
state and window frames are that copy's, never the person's app's.

A launch of that copy by hand is not staged, so it remembers what it is left showing
(`place`, `assistantShown`, `lastBand`, `sampleRate`…) in `com.leysdr.app.staged`, and a run that
read those keys started in the Library with the assistant open. `leyshots` therefore launches the
copy with each key the app remembers given empty in the arguments domain (`-place ''`, the list
`stagedForgotten` in `go/cmd/leyshots/staged.go`), which the app reads before its own domain and
which reads as a key never set: every scene and shot starts as a first launch does. Nothing is
deleted, so what a launch by hand left is there for the next one by hand. `TestStagedForgetsAppDefaults`
fails when the app gains a remembered key (a `static let …Key = "…"`) the list lacks. Nothing in the app keys on the
identifier: Sparkle does not start in a staged run, the launch agent is not registered when
`LEYLINE_SOCKET` names a socket, and the CLI link is only made from its menu item. The stage is applied once, in the order of the table, after the daemon
is live and the window has its channel, or 5 s after that if no channel arrives. A scene
therefore starts with a capture already tuned (`ley tune`), as it would be for someone who has
the radio running. Without one, the app opens FM broadcast, as a first launch does. The stage changes only what the window's own controls
change, and the daemon's state is changed only by the tune a click would make (invariant 7).

A staged run puts its window on the screen with the menu bar (`NSScreen.screens[0]`), its top-left
corner 40 pt in from that screen's visible frame, before the stage sizes it, and draws it in sRGB,
and `window.png` is converted to sRGB before it is written. A window draws in its screen's colour
space, so the same frame on two displays differed in every pixel (7 % of a picture between two
Dell monitors), and macOS moves a popover to fit the screen it opens on. Forced onto the other
display once, the window gave the same picture to the pixel.

A staged run draws the same frame twice (`DeterministicFrames.swift`), so two pictures of a still
scene differ only where the radio moves them. SwiftUI's animations are disabled by a transaction
at the window's root; window and scroll animations are off and the text caret does not blink,
through registration defaults that are never written to disk; and the window draws as the key
window whatever has the focus, so its traffic lights are coloured even while the person at the
Mac works in another app. What still moves is the spectrum, the waterfall (which runs on), the inspector's live readings
(the signal, tuning and deviation figures, the time on the air and the audio ladder) and its
log's rows and their day, the tone last heard, and the squelch's words and the level in its
track; they are the regions `spectrum`, `waterfall`, `readings`, `transmissions`, `log_day`,
`heard` and `squelch`, and a check masks them all. The heard tone and
the day are laid out at their full width when blank, so their first appearance moves nothing.

`settle` seconds after the stage is applied (and, with `on_air`, once an over is on the air), the
app clears the text focus. Without a command file it then brings the window to the front and
waits 1 s, because Stage Manager draws a window that is not in front as a small tilted thumbnail
in its strip and `screencapture -l` takes the thumbnail; `leyshots` refuses a capture that is not
the window's size at 1×, 2× or 3×. It then writes `window.png` and `regions.json` beside the stage
file, the picture first, each replaced atomically:

```json
{"window_number": 4242, "scale": 2,
 "regions": {"window": {"x": 0, "y": 0, "width": 1440, "height": 820},
             "toolbar": {"x": 0, "y": 0, "width": 1440, "height": 52}, "sidebar": {…}}}
```

`window.png` is the whole window, title bar and toolbar included, drawn by the app itself at the
backing scale, so it needs no Screen Recording permission and does not depend on the focus. The
app draws the window's frame view with `cacheDisplay(in:to:)`. A Metal layer draws nothing
there, so the waterfall's renderer draws one more frame into an offscreen texture and that
image is laid over the Metal view for the draw, under what SwiftUI draws over the waterfall.
Against `screencapture -o -l` of the same window the picture differs at the window's four rounded
corners, which `screencapture` leaves transparent. A text field's system placeholder is dimmed
only by vibrancy, which `cacheDisplay` does not apply, so the sidebar filter and the assistant's
field draw their own placeholder in `inkFaint`.

`window_number` is the `NSWindow` number that `screencapture -l` takes, and `scale` is the
window's backing scale, the pixels per point in `window.png`. Each region is a rectangle
in points from the top-left corner of the window's frame, toolbar included, because
`screencapture -l` captures that whole frame. The regions are `window`, `toolbar`, `sidebar`,
`inspector`, `spectrum`, `waterfall`, `notice` (the one-line notice over the bottom of the waterfall, while one shows), `library` (the Library's whole body), `parts` (the Library's page of the selected channel), `decoders` (the Decoders place's whole body), `counts` (the Decoders page's record and transmitter counts beside its tabs), `map` (the Decoders page's map), `records` (the Decoders log's rows, without the jump chip in their corner),
`readings` (the inspector's Signal, Tuning, Deviation and On air rows and its audio ladder),
`transmissions` (the rows of the inspector's log, which gain one whenever an over ends),
`log_day` (the day over those rows, blank until the first), `heard` (the tone the channel last
heard, beside the bookmark's Tone, which shows once one has been measured) and `squelch` (the
transport's squelch block: the words over the track, the track, whose level follows the noise
between overs, and the words under it, whose marker follows an automatic level). In the Library, `sidebar` and
`inspector` are the Library's own. A region that is not on screen is left out of the file. Each
region except `window` and `toolbar` is measured by a `WindowFrameProbe` under its view. The
toolbar is hosted outside the content's view tree, so its region is the strip above the window's
`contentLayoutRect`. Every step is logged under `stage`. If the daemon is not live within 15 s,
or the stage file cannot be read, the app applies nothing and writes no regions, and the log
says why.

### The command file

`LEYLINE_APP_CONTROL` names a directory through which `leyshots check` drives the window
(`../plans/mac-loop.md`, "The protocol", has the client's side). It stages the run as a stage file does,
with or without one. It first removes what an earlier run left there (`ready.json` and `out/`)
and skips the lines `commands.jsonl` already holds, so a reused directory replays nothing; a
`commands.jsonl` that shrinks is read again from its start. Once a stage file given at launch has been applied and has settled, or
once the daemon is live and the window has its channel when there is none, the app writes
`ready.json` there:

```json
{"ok": true, "pid": 123, "window_number": 456, "scale": 2, "error": ""}
```

`ok` is false, with the reason in `error`, when the daemon was not live within 15 s; commands are
still taken. The client then appends one JSON object per line to `commands.jsonl`. The app reads
new complete lines every 100 ms and runs them one at a time, in order. Each has an integer `id`,
unique in the run, and a `cmd`, and each is answered in `out/<id>.json`, written to a temporary
file and renamed, so a reader never sees half an answer:

```json
{"id": 7, "ok": true, "error": "", "files": ["out/7.png"], "result": {…}}
```

Paths in `files` are relative to the directory, and `result` is `{}` for a command with nothing
to return. A line the app cannot parse or run is answered `ok:false` with the reason in `error`,
and the next line still runs; a line with no `id` has no answer file, so it is only logged.

| `cmd` | fields | answer |
|---|---|---|
| `stage` | `stage`: a stage object as above (`settle` is slept, `window` resizes) | `result.applied`: the steps, as the log lines give them |
| `snapshot` | `settle`: seconds to wait first, default 0; `window`: `main` (the default) or `settings` | `out/<id>.png`, with the popover and the sheet open over the window drawn in at their places (a menu that is open is not); `result`: `scale`, `width_pt`, `height_pt` and `regions`, as `regions.json` gives them, `{}` for `regions` of the Settings window |
| `state` | | `result`: `place`, `tuned_hz`, `mode`, `bandwidth_hz`, `channel_id`, `capture_id`, `band`, `bookmark`, `open_rows`, `filter_query`, `inspector_shown`, `assistant_shown`, `focused` (the focused control's identifier, else its role and label), `notices` (every message the window shows), `popover` (`channels:<row>`, `device_menu` or empty), `selected_recording_channel`, `selected_part`, `heard` (the tone the tuned channel last heard, as the inspector writes it: `PL 100.0`), `hits` (the last sweep's hits as its row lists them, strongest first), `muted` (the transport's speaker), `volume` (the window's own sink's, 0 to 1), `sink` (`own`, `other` when another client's sink plays the channel, `none`), `window` (`width`, `height`, `min_width`, `min_height` in points, toolbar included), `filter_caret` (the insertion point in the sidebar's filter while it has the focus), `settings_open`, `alert` (the sheet over the main window or Settings: `title`, `message`, `buttons` in order; a SwiftUI sheet's, Notify Me…'s, read from its elements: its first two static texts and its buttons), `view` (`lo_hz` and `hi_hz`, the frequencies at the charts' two edges, `span_hz` between them, `thumb_lo_hz` and `thumb_hi_hz`, the part of them the band rail's thumb covers, and `edge`, the spectrum's edge marker as drawn, `146.520 ▸`, null while the view shows the tuned channel), `capture` (`lo_hz` and `hi_hz`, what the radio captures), `assistant` (while its panel shows: `turns`, each `role`, `text` and `stopped`; `state`, the header's word; `thinking`; `input`, the field's text; `input_focused`; `stop_shown`; `buttons`, each `id`, `title` and `enabled`; `question`, the card's sentence as drawn, and `note`, the line under it; `notes`, the note cards on its steps by the note's name, oldest first), `tooltip` (the help of what the last `hover` rested on, else the frequency under the pointer while it is over a chart), `transport` (the bar's words as drawn: `tuning`, the field's digits; `squelch_caption`, and `squelch_caption_short` when it is the short one; `squelch_words`, the three under the track joined by ` · `, empty once a narrow bar drops them; `null` without a bar), `entries` (the bookmarks on the tuned frequency in the file's order), `tuned_rows` (how many sidebar bookmark rows read tuned) and `tuned_row` (the first as drawn: `Club repeater +1`), `on_air_entry` (the entry the inspector marks on air, on a frequency with several), `log_names` (the names the log's rows are logged under there, each once, sorted, joined by ` · `), `sort` (the sidebar's bookmark order, `frequency` or `name`), `bookmark_rows` (the bookmark rows under the open band rows as drawn, in that order), `library_rows` (the Library page's recent rows, one a transmission: `over 2` for one over of a part that holds several, `file` for a whole part, then `: ` and its transcript line when it has one), `decode_with` (while the Library shows, the Decode With items of the selected transmission's recording, by title, in order), `decoded` (its inspector's row for each decoder that ran over it, each `label`, `Decoded` on the first and empty after it, `decoder` and `value`: `APRS · 7 records`), `decoding_rows` (the Radio sidebar's rows of running decoders, each `decoder`, `title` and `count` as drawn; null when there are none), `automations` (the automation rows in their order, as the assistant's column draws them, or the Radio sidebar while no AI feature can run, each `name`, `line` (`Every hour · wakes the assistant`), `fired` (`not fired yet · next 20:42`), `status` (`waiting to ask you something`, `will wake the assistant when its turn ends`, or why it ended: `stopped by the app`; for a carrier `when` its radio, `watching · not fired yet`, `listening on channel 18`, `waiting for the radio`; null for one that only waits), `ended`, `symbol` (`clock`, `dot.radiowaves.left.and.right`, `text.bubble`, `flag.checkered`), `radio` (`watching`, `live` while a carrier is up or listen or record acts, `waiting`; null for a `when` that is not a carrier and once ended), `carrier` (what it is on while live: `channel 18`, `462.5625 MHz`; else null) and `recordings` (how many of its recordings the Library lists); null when there are none), `waterfall_tags` (the tags the waterfall draws, newest first, each `name` and `hz`; null unless the Radio shows with View ▸ Show Decoded Names on), `waterfall` (what the waterfall holds, while there is a capture: `rows` held, `gap_rows` among them drawn as a gap after a move of the capture, `epochs` begun since the feed started, `epoch_reason` and `settled` of the newest, `floor_db` the newest rows are coloured from, `centers_hz` the capture centres the held rows were captured at, newest first, each once, `accumulation` and `looks_per_row` of its subscription; "Palette"), `claims` (the tuned capture's claims as the inspector's Claims group lists them, in its order, each `who`, `what`, `displaced`, `paused` (`paused by the app at 14:05`, null while satisfied) and `count`; null with none), `decoders` (while Decoders shows: `decoder`, the selected manifest's name; `listed`; `tab` drawn and `tabs` offered; `state` and `detail`, the newest job's word and `status_detail`; `placement`, the line under Start while no job runs; `start_shown` and `start_enabled`; `record_count`; `rows`, the log's newest twenty, newest first (the bottom row first, as `decoders.record.<n>` counts), as `N0CALL-3 position: <line>`; `continuations`, how many of the log's rows are drawn as continuations of the row above (a long transmission's pieces after the first: no time, a shorter row); `log_following`, whether the log follows its newest record, false once the person scrolled up until they are back at the bottom; `log_jump`, the jump chip's words while it shows (`12 new`, `Latest`), else null; `transmitters`, the table's names in order (by name); `transmitter_count`; `selected_transmitter`; `map_following`, whether the map frames the transmitters itself, false once the person moved it until Fit All; `alerts`; `notice`; `header`, the header's line while a job runs; `table_heads`, the table's heads as drawn; `table_rows`, each transmitter's name and its display columns as printed, `LEY303: 36000 · 470 · 135 · 2761`; `kind_column`, the kind the log's kind column is sized to, null while no record has a kind and the log has no kind column; `name_column`, whether the log has a transmitter column, true while some record in it has a `device_id`; `raw_bytes`, the size of the inspected record's Raw group, null with no record inspected or when Raw is left out because its bytes are the UTF-8 of a line the inspector shows; `watches`, the selected decoder's live watches as the sidebar words them, newest first: `Transmitter is N0CALL-3`); every key is present, `null` when it has no value |
| `ax` | `window`: `main` (the default; its popovers and sheets are in its tree), `settings` (the Settings window, while it is open: the stage's `settings` or the key `cmd+,` opens it), `popover` (the main window's open popover alone) or `sheet` (the sheet over the main window, else over Settings, alone) | `out/<id>.ax.txt`: the window's accessibility tree, one element per line indented two spaces a level: role, `id=` and the identifier when there is one, the label, `value=` when there is one (its value description where it gives one, as VoiceOver reads a slider's, the rail's thumb's `144.0 to 148.0 MHz`; quoted, with `\`, `"` and newlines escaped), the frame in points from the window's top-left corner as the regions are measured (a text field's left edge and width only, `(38,– 161×–)`, because the AppKit field's height follows its text, 14 pt empty and 13 with text in the inspector's fields, while the row it sits in keeps its height; a group whose frame is the union of its children's and that holds a field spans what its other children span, top to bottom, for the same reason), `enabled` or `disabled`; `result`: as `snapshot`'s, so a reader can tell which elements lie in which region, and `{}` for the Settings window or a sheet over it; a popover or a sheet alone is framed from its window's corner |
| `key` | `keys`: `cmd+g`, `shift+cmd+left`, `escape`, `return`, `down`… | a key down and up |
| `type` | `text` | a key down and up for each character |
| `increment`, `decrement` | `identifier` | AXIncrement or AXDecrement on the first element with that identifier in the main window, as VoiceOver's are (the band rail's thumb); `ok:false` when none has it or it refuses the action |
| `press` | `identifier` | AXPress on the first element with that accessibility identifier in the main window, then in Settings while it is open, or the focus for a text field, which has no press (the field becomes its window's first responder, as a click makes it, so a field in Settings is typed into there); `alert.<title>` presses the button of the open sheet with that title slugged (`alert.cancel`, `alert.move-anyway`), since a sheet's buttons carry no identifier of the app's; `ok:false` when none has it, and when the element is disabled (`… is disabled`) |
| `pick` | `identifier`, `text` | chooses the item titled `text` in the pop-up (a `Picker`) or segmented control with that identifier, in the main window's sheet, the main window, then Settings, through the item's own action as a choice from its menu would; `ok:false` when there is no such control or item (the answer lists the titles it has), or it, or the item, is disabled. An AppKit pop-up is chosen without opening its menu. A pop-up SwiftUI draws itself (every `Picker` on macOS 27: its element holds no AppKit control, lists no action and ignores a value set on it) is clicked at its centre, as a person clicks it; the moment its menu begins tracking it is read and closed again, and the item's action runs |
| `hover` | `identifier`, or `x` and `y` in points from the window's top-left corner as the regions are measured | the pointer moved there as a mouse moves it, for the charts' hairline and readout; `result.tooltip`: the help of the deepest element there that has one, which `state.tooltip` then gives |
| `click` | `identifier` (its centre), or `x` and `y`; `button`: `left` (the default) or `right` | a mouse down and up there, for what `press` cannot reach: a point on a chart, a tick by its place; a point over the open popover goes to the popover's window (a plan picker's row) |
| `drag` | `identifier` (its centre), or `x` and `y`; `dx` and `dy`, the distance in points, one of them not zero | the left button down there, moved in twelve steps 25 ms apart, and released at the end: the band rail's thumb, or anything else a press that moves reaches |
| `scroll` | `identifier` (its centre), or `x` and `y`; `dy`, points toward the bottom of the content (negative toward the top), not zero | a trackpad's scroll handed to the innermost scroll view under the point: a began, `dy` in twelve changes 25 ms apart and an ended, so SwiftUI's scroll phase reads `interacting`; made in the app's process and never posted to the system; `ok:false` when no scroll view is there |
| `menu` | `menu`: the titles from the menu bar down joined by `>` (`View>Show Assistant`; `...` stands for `…`); `read`: describe, do not press | presses the item, `ok:false` when it is disabled; `result`: its `title`, `enabled`, `checked` and `items`, its menu's titles in order with `-` for a separator |
| `wait` | `seconds` | answered after that long |
| `quit` | | answered, then the app quits |

Keys are posted to the app's own event queue, as a keyboard's arrive, so a menu's key equivalent,
the filter field's key monitor and the focused field all see them, and nothing is typed into
another app. A modifier is `cmd`, `shift`, `opt` or `ctrl`; a key is one character or one of
`return`, `escape`, `tab`, `space`, `delete`, `forward_delete`, the four arrows, `home`, `end`,
`page_up` and `page_down`. Each key's answer is written 150 ms after the key, so a key that moves
the focus has moved it before the next command. A command-file run never activates the app or
brings its window forward, so the person at the Mac keeps the focus; the window is made key
within the app, which is where a field's focus lives. A key goes to the sheet over the main window
when one is open, else to its popover (whose key monitor takes Up and Down), else to the app's key
window, else to another window whose text field is being typed into (Settings: an app that is
never active has no key window), else to the main window; `state`'s `focused` names that
window's focus. A `hover` and a `click` are posted
to the same queue as mouse events, so the person's pointer does not move. The tree comes from the accessibility API
on the app's own process, which SwiftUI answers in full only when the process is allowed to use
that API: the bundle `leyshots` launches (`tmp/staged-app/Leyline.app`, under
`com.leysdr.app.staged`) is added once in System Settings > Privacy & Security > Accessibility.
Its designated requirement is its identifier, so the permission holds for every later copy. A
process without it is answered with the application's element wherever a window should be, and
`ax` answers `ok:false` saying so. While the screen is locked AppKit vends no element of a
window under the lock's shield (`_NSAccessibilitySafeToVendElement`), and the API answers the
application where the window should be; the application's window list also holds only the
windows on the Spaces shown now. Whenever the API answers no window, `ax`, `press`, `hover`,
`click` and `state` read the window's own objects through the `NSAccessibility` protocol
instead, and the log says so once (`accessibility: the API answered no window (the screen is
locked)`). The two readings give the same tree, because the tree leaves out what they list
differently: a scroll bar's parts, the insides of the window's own buttons, the window's title
(the title bar shows it), a slider knob's frame (it gives its value and `(–)`) and an alert
button's AppKit name (`action-button-1`). The cell of an AppKit control SwiftUI hosts (a text
field, a slider, a pop-up) answers a frame a point larger on each side than the API's, so the
window's objects are read with the API's: the control's frame less its alignment insets.

### Accessibility identifiers

The views the checks name carry an accessibility identifier, which `ax` prints after `id=` and
`press` takes. An identifier is lowercase words joined by dots, the area first; a row of a list
ends in its data, a name slugged by `ViewIdentifier.slug` (`Club repeater` is `club-repeater`),
so the identifier stays the same from one run to the next while the data does. The views give
them and nothing else: an identifier changes no layout and no behaviour.

| prefix | views |
|---|---|
| `toolbar.` | `place.radio`, `place.library`, `place.decoders`, `device` (the chip), `inspector`, `assistant` |
| `sidebar` | the Radio's sidebar; `.decoder.<name>` (a running decoder's row at its top, by its manifest name slugged), `.automations` (the Automations section under them, drawn here only while no AI feature can run; with one it is `assistant.automations` in the assistant's column, and its rows `assistant.automation.<n>` with the same parts) with `.automation.<n>` (an automation's row, from 0 in the list's order; a button that opens the assistant on its conversation while it waits on a question) and its `.stop` and `.recordings` (the count of the recordings it made, which opens the Library on the newest), `.filter`, `.sort` (the bookmarks' order, frequency or name), `.add` (＋), `.list`, `.outofrange`, `.band.<id>` (a band row by its id in `bands.json`) with `.chevron`, `.scan` and `.channels` under it, `.bookmark.<name>`, `.hit.<label>` (a sweep's hit, by the name or frequency it shows, because the frequency it measured moves from run to run; a label two hits share is `-2`, `-3` on the second and later by frequency) with `.add` (its ＋), `.match.<id>` (a row of the filtered list) |
| `planpicker` | the Channels… popover; `.filter`, `.row.<channel>` |
| `devicemenu` | the device chip's popover; `.rate`, `.gain.<stage>` and `.gain.<stage>.auto`, `.device.<id>` |
| `rail` | the band rail; `.track`, `.thumb` (the view, adjustable, its value the frequencies it covers: `144.0 to 148.0 MHz`), `.below`, `.above`, `.zoom.out`, `.zoom.in`, `.channel.<channel>`, `.hit.<label>` and `.bookmark.<name>` (the ticks on the track; a hit's as the sidebar names it) |
| `spectrum.` | `maxhold`, `clear`, `edge` (the edge marker, while the tuned channel is off the view) |
| `tuning.` | `field` (the frequency's digits), `up`, `down` |
| `transport` | the bar under the Radio; `.mute`, `.mode`, `.width`, `.squelch` with `.squelch.track`, `.volume` |
| `inspector` | the Radio's inspector; its groups `.header`, `.identity`, `.readings`, `.audio`, `.log`, `.measurements`; its controls `.rename`, `.tone`, `.note`, `.entry.<name>` (one of several bookmarks on the tuned frequency) with `.rename`, `.remove`, `.tone` and `.note` under it, `.revert`, `.save`, `.tuneinside`, `.record`, `.kept.stop` (the Stop of `Still recording …`), `.log.play` (a kept row's ▶ or ■; every row's is the same, and `press` takes the newest), `.measurements.toggle` |
| `library.` | `sidebar`, `search`, `channel.<hz>`, `page`, `page.record`, `page.tune`, `day.<day>` (an EARLIER day's line) and `day.<day>.play`, `part.<n>` (a transmission's row, counted from 0 down the page, as `select_part` counts), `inspector`, `inspector.playall`, `inspector.transcribed`, `inspector.decoded.<name>` (a decoder's line on the recording, by its manifest name slugged, which opens its page), `inspector.delete`, `decode_with` (the inspector's Decode With menu), `transcribe` and `transcribe_again` (the inspector's Transcribe and Transcribe again…, which the row's context menu repeats) |
| `decoders.` | `sidebar`, `decoder.<name>` (a decoder's row, by its manifest name slugged) with `.job.<n>` (its running jobs' lines, from 0) and `.watch.<n>` (its live watches, newest first, from 0) with `.stop`, `page`, `page.start`, `page.stop`, `page.notify` (Notify Me…), `watch.field`, `watch.test`, `watch.value`, `watch.near` (the place's toggle), `watch.place`, `watch.radius`, `watch.condition`, `watch.cancel`, `watch.start` (the Notify Me… sheet), `page.state`, `page.placement`, `page.failed`, `page.notice`, `tab.log`, `tab.table`, `tab.map`, `alert.<n>`, `record.<n>` (a log row, from 0 at the newest, the bottom row, up the page, as `state`'s `decoders.rows` counts), `log.jump` (the log's `↓ N new` chip while it does not follow), `transmitter.<device_id>` (a table row, slugged), `map` with `map.<device_id>` (a marker, slugged; an accessibility button whose press selects it), `map-fit` (Fit All in the map's corner), `inspector`, `inspector.name`, `inspector.raw` (the hex) with `.toggle` (the Raw disclosure) and `.all` (Show all N bytes), `inspector.field.<name>` with `.name` (the field's label, whose tooltip is its whole name and description) |
| `player` | the Library's bar; `.previous`, `.play`, `.next`, `.volume` |
| `assistant.` | `panel`, `new`, `input`, `stop`, `settings`, `decline`, `allow`, `allow.conversation`, `step.<call id>` (a step's row, which opens and closes it, by the id the daemon gave its tool call: `step.c1`) with `.json` (an opened step's JSON toggle, titled `JSON` or `Readable`), `note.<name>` (the card on a `write_note` or `read_note` step, by the note's name slugged: `note.gmrs-log-md`) with `.open` and `.finder` (Open and Show in Finder) |
| `settings.ai` | the Settings window's AI pane; `.key.<provider>` with `.check` and `.remove`, `.add` with `.add.provider`, `.add.label`, `.add.key` and `.add.endpoint`, `.feature.<feature>` with `.provider` and `.model`, `.usage.period` with `.day` and `.month`, `.notice.close` |

A region or a row is made an element of its own before it is named (`identifiedGroup`, in
`AccessibilityTree.swift`), because an identifier on a stack that is not an element is given to
every element inside it, over their own. That adds a group to the tree and draws nothing. A
pop-up's identifier is on both of its elements, the value and the chevron, and `press` takes the
first. An accessibility press does not reach a tap gesture, so a row clicked through one (a
sidebar band, bookmark, hit or match, the out-of-range line, a Library channel, an EARLIER day, a
plan picker row) is also an accessibility button whose action is the tap's own
closure (`pressableGroup`, `pressable`): VoiceOver and `press` activate it as a click does. A tick
on the rail has no gesture of its own (the track's one gesture finds the nearest tick), and is an
accessibility button the same way, whose press tunes it.
Popovers are in the main window's tree, under the element that opened them (`window: popover`
reads one alone); a sheet is under the window it covers (`window: sheet`); the Settings window
is `ax` with `window: settings`.

## Logs

The app writes one line per thing the window did (`AppLog.swift`): dialling and the daemon's
state, the capture and channel it made or adopted, every tune with the offset and any centre
move, band crossings and the mode-and-width pairs they write, every gain write, every rate change
with the centre it moved to, rejections with the write's tag, every message the window shows as it is shown (the notice, the error, the words over
the waterfall, the out-of-capture words, each under `shown`), the failure state named or cleared,
the meter's numbers every thirty seconds,
the FFT subscription's descriptor and a row count every thirty seconds, the audio ladder's
subscription, its end or failure and a row count every thirty seconds, whether the shader
compiled, the inspector shown or hidden, the entry on air on a frequency with several bookmarks (`on air: Club net (PL 100.0)`, `on air: none`), every bookmark added, renamed or removed, every
recording started, stopped or refused, each manifest read with its part count, the store's
listing when its count changes, and every retune question asked and answered (`record`), every clip played, stopped or ended and the live sink detached and attached around it
(`playback`), Stop Listening with whether the radio was freed, and in Decoders the list read,
the decoder and tab chosen, the history read, every decode job's change, each start, stop,
refusal and take-over question, and each label saved (`decoders`). The line goes to the file, to stderr and to the unified log under `com.leysdr.app`.
`LEYLINE_APP_LOG` names the file; the default is `~/Library/Logs/Leyline/app.log`, rotated once
to `.1` at launch past 5 MB. `make app-run` points it at `tmp/leyline-app.log` in the checkout,
which the Moat container's bind mount sees, so the log of a run on the Mac can be read from the
container with no copying. If the log cannot explain a behaviour, add a log line where it happens
rather than guessing.

## Testing

`make app-test` is the façade without a daemon: the fold's rules, the coalescer's last-value
rule and write order, the session's state machines, the decoders, the ULID, the error mapping.
`make app-e2e` is the façade against the
product: it builds `leylined`, generates the fixtures, and `LeylineClientDaemonTests` starts a
`leylined --no-hardware` on a temp socket with `nfm_tone.cf32` attached as a looping file
device. The suite covers the app's guarantees, one test each: a second client's capture and channel
reach the mirror and its tombstone leaves it; a burst of offsets in one tick becomes one confirmed
value and an out-of-capture
offset comes back as a `WriteRejected` with its tag; an FFT subscription's rows decode against
the answered descriptor with the fixture's tone in the upper half of the row; a daemon error
keeps its code; a socket with no listener is `UNAVAILABLE` and the mirror keeps trying; and on
`nfm_keyed.cf32`, the window's record job rides the window's capture, so a move off it asks and
one inside does not, writes a manifest the façade reads, whose newest part holds the newest
transmission heard live and flags the waterfall row inside it, and the finished recording
deletes. `AISettingsDaemonTests` starts its daemon with `--data` in the test's own directory and
`--ley` naming a script that accepts the test's key as the check worker, so no key reaches the
keychain: a key added reaches the mirror as its last four characters and never its text, and
leaves it when removed; a feature's model round trips; usage reported over the socket folds into
the pane's day and month rows. `AssistantDaemonTests` names as `--ley` a script that runs the
engine's `leyline-fake-worker` (built beside `leylined`) on a script of its own, and drives
`AssistantController` through a refused start, a message with a tool step, a question allowed, a
`show_band` call, then `select_recording` and `show_place` in one turn, each answered by a test
performer, Stop and End; its second case writes the squelch
as a client labelled `assistant` and reads the inspector's note from the app's mirror; its
third has that client make a kept channel on the app's capture, and the follow rule takes it,
the app's own channel ends, the note says "tuned to", a sink on the other client's channel is
refused for no reason but the host's audio, and the channel's end hands the window its last
copy. That test drives the fold and the held ids by hand, as `AppSession` would, because
`AppSession` does not compile on Linux.

A bare `swift test` in `app/` runs the daemon suite too and skips it silently without
`LEYLINED_BIN`, which is why the Makefile names the suites: `app-test` skips it, `app-e2e` is
the only place it runs. Same rule as `go/internal/e2e`.

A view's tests, when views have behaviour worth testing, go against the same daemon: the
harness in `Tests/LeylineClientDaemonTests/DaemonHarness.swift` is the one to reuse, and a
fixture stands in for the radio. Nothing in the app's suites may need hardware.

## Rules for new work

- **Every contract addition ships with its `ley` mirror.** A field the app reads that `ley
  --json` cannot show is not done.
- **The daemon is authoritative.** A view renders the mirror and previews its own writes until
  the event confirms them. No cached "my frequency" beside the daemon's.
- **Signposts cover the render path from the first row.** Antenna-to-pixel latency uses
  `os_signpost` at both ends; a waterfall without them cannot be measured later without being
  rewritten.
- **Colours and type come from `Theme.swift`** and nowhere else, so a design change is one
  file's worth of edits. The tokens and the six-stop ramp are listed under "Palette and type"
  above; `cli-style.md` shares hue order with the ramp and nothing else.
- **The band table is Go's; the app reads a generated copy.** `bands.json` under
  `LeylineClient/Resources` is `ley bands --json` checked in, `make bands-json` regenerates it
  and a Go test fails when the two drift. Never edit it by hand, and never add a band in Swift.
- **The app and `ley` share the bookmarks file.** `bookmarks.json` beside `labels.json`, the shape in
  `../design/channels.md`, "Bands and bookmarks are files": `{name, hz, mode, bandwidth_hz,
  updated_ns}` per entry, plus `tone`, `note`, `tags`, `offset_hz` and `duplex` on the entries
  that have them, and any key a client does not know kept as it was read. The app and `ley
  bookmarks` read and write the same file, a bookmark that only one of them can see is a bug, and a
  tone is validated by the same rule in both (`leyline.ParseTone`, `Tone.parse`), refused with the
  same sentence.
- **Prose in the window follows `../writing-guide.md`**: the daemon, a radio, a capture, a
  channel; "the daemon is not running" and what to type, never a spinner with no words.
