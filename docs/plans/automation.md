# Automation: the assistant sets things up and the daemon keeps them going

Status: decided 2026-11-29, in progress. Legend: `[ ]` pending, `[x]` done, `[-]` dropped with the
reason, `[d]` waiting on a decision. Each item names what it changes and ends with how it is
verified.

## Why

Decided 2026-11-29 by the owner, from using the assistant in the app on GMRS. Three asks in one
afternoon: "monitor a waterfall then tune to the frequency with the strong signal automatically",
"some type of limited cron tool", "triggers that wake the agent when something happens on the
radio", and "allow it to write to a log file and then provide the user a link to open it". And the
frame for all of them: "for the more complex flows I think it'd be interesting to design agent
first. How do we give the agent capabilities to do compound actions without us having to decide
the exact workflow".

So this plan builds no workflow. It gives the assistant four things to compose, and the first
flows (follow the traffic on a band, log a band for an hour, summarise overnight) are what it
writes with them, not features of the app.

## The shape

The assistant works turn by turn, and a turn is seconds late and costs tokens. That is fine for
judgment and wrong for reaction: an over on GMRS is three seconds long. So the work is split by
who has to be quick.

- **The daemon reacts.** An *automation* is one object the daemon keeps: a `when`, a `then`, and
  limits. The daemon evaluates the `when` and carries out the `then` itself, in real time, with
  nobody connected.
- **The assistant decides.** One of the things a `then` can do is *wake* the assistant: start a
  turn in its conversation with a note it wrote for itself and what happened. That is where
  "summarise what was caught each hour" lives.
- **The user sees one list.** Every automation, whoever made it, is a row: what it waits for, what
  it does, how often it has fired, a stop button. No view per flow.

`when` is one of:

- a **schedule**: once at a time, every N minutes or hours, or daily at a time. No cron strings;
- a **radio event**: a carrier coming up or going down in a range, a decoded record matching a
  predicate (the `ley watch` filter, `decode.proto` `Predicate`), or a job ending.

`then` is a short list of:

- **listen**: put the conversation owner's listening channel on the carrier (this is "follow");
- **record**: record the carrier until it drops, plus a hang time;
- **note**: append a line to a notes file;
- **notify**: a macOS notification, or a webhook;
- **wake**: start a turn.

Follow-the-traffic is then `when: carrier up in 462.5..467.8 MHz above 10 dB` /
`then: listen, record`. Nobody designed it.

## What the code has today (read 2026-11-29)

- Jobs are in memory, except kept decode jobs (`<store>/kept-jobs.json`). There is no durable job
  store and no scheduler (`build-order.md` D.15); a recurring scan is refused. `WatchConfig` in
  `jobs.proto` is unimplemented and stays that way: this plan does not use it.
- `ley monitor` is a daemon job (`MonitorRunner.swift`) that republishes `Detection`s on the
  telemetry plane; the *client* folds them into carriers (`go/internal/cli/monitor.go`). A
  detection has no job id and no up or down edge, and the finished job keeps no carrier list.
- Predicates and notifiers exist for decoder records only (`PredicateEval.swift`,
  `Notifier.swift`).
- There is no one event bus: `SessionStore.events`, `JobStore.detections` and `RecordHub` are
  three drop-oldest streams.
- A turn starts only from `Assistant.SendMessage`, and only when the conversation is IDLE.
  `ConversationStore.send(id, text:, by: .daemon)` would work and nothing calls it. The worker
  stops after 30 minutes idle and its unkept jobs go with it.
- The panel shows a turn as plain text: no links.
- There is no monitor tool in the assistant's tool list.

## Items

### AU-1 `[x]` Notes: a file the assistant appends to and the user opens

- **A notes folder under the data directory** (`<data>/notes/`, beside `conversations`), one file
  per note, named by the assistant: lower-case letters, digits and `-`, with `.md`, `.txt` or
  `.csv`. A note is `ley://notes/<name>`; `Resources.ResolveLocalPath` and `ListResources` learn
  the kind.
- **Append only.** A new `Notes.Append(name, text)` creates the file or adds to its end; nothing
  in the contract truncates or replaces. A note stops growing at 1 MiB and the folder at 64
  notes, with an error that says so. Deleting is the user's, through `Resources.DeleteResource`.
- **`ley notes`** lists them, `ley notes show <name>` prints one, `ley notes path <name>` prints
  where it is.
- **The assistant's tools** (with AU-5): `write_note` and `read_note`. Appending cannot lose
  anything, so it runs without a question.
- **The panel shows a note as a card**, not a link in prose: the step that wrote it carries the
  name and two buttons, Open and Show in Finder (the `select_recording` precedent). The panel
  does not start parsing Markdown for this.

Verify: engine tests for the name rules, the caps, append across a restart and the resource
kind; CLI tests and help goldens; an app-check scene for the card.

Done 2026-11-29 for the daemon and `ley`: `NoteStore` (`<data>/notes`, files 0600 in a 0700
folder, opened `O_APPEND`), the `Notes` service in `jobs.proto` with `AppendNote` and a `ReadNote`
the plan did not name (so `ley notes show` and AU-5's `read_note` read through the contract), and
`NOTE` in `Resources` for the list, `GetResource`, `ResolveLocalPath` and `DeleteResource`. A name
is at most 64 characters before its extension and starts with a letter or a digit. `ley notes`
also has `append` and `delete`, the mirrors of the two RPCs a person can call; the fake daemon
keeps notes in memory. The assistant's `write_note` and `read_note` came with AU-5.

The panel's card, done 2026-11-29 (`NoteCard.swift`, `NoteCardView` in `AssistantPanel.swift`):
a `write_note` or `read_note` step that is done and did not fail carries the note's name, from
the result's `name`, else the call's argument, and Open and Show in Finder, which find the file
through `ResolveLocalPath` when drawn and again before acting; with no file on this Mac both are
disabled with why. The check scene `assistant-note-card` calls AU-5's tools, and `NoteCardTests` hold the
step-to-card rule.

### AU-2 `[x]` The automation store, schedules and the wake

- **`automation.proto`**, all new: `Automation` (id `auto_<ulid>`, name, `created_by`,
  `conversation_id`, `when`, `then`, limits, state, firings, last fired, last result),
  `Schedule` (`once_at_ns` | `every_ms` | `daily_at` minutes after local midnight), and an
  `Automations` service: `Create`, `List`, `Get`, `Cancel`. `GetStateResponse` and `Event` gain
  the automations, full state each time (AGENTS.md invariant 6).
- **Durable.** `<store>/automations.json`, written on every change, loaded at boot. An
  automation is the daemon's, not its creator's presence: it survives the client, the worker
  and a restart. This is the first piece of D.15 and no more of it.
- **Limits are counts and times, never money** (`ai-features.md`, "Deliberately not: budgets").
  Every automation has an expiry (default 24 h, at most 7 days) and a maximum number of firings
  (default 100); `every_ms` is at least 60 s; a conversation holds at most 8. An automation that
  reaches a limit ends COMPLETED and says which.
- **The wake.** `then: wake` calls `ConversationStore.send` as the daemon. The text is a block
  the worker recognises (which automation, its note, the events, what else it did), recorded in
  the transcript as a wake and not as something the user typed. `UserMessage` gains an origin so
  the worker knows.
  - A conversation that is not IDLE queues the wake: one pending wake per automation, later
    events folded into it (at most 20 kept, with a count of the rest).
  - A woken turn is offered no view tools: the app may be closed, and a view call would wait
    forever.
  - A question in a woken turn waits for the user like any other, and holds later wakes.
- **`ley automations`** lists and cancels. A hidden `ley automations create --json` exists for
  tests and the e2e.

Verify: engine tests with a fake clock for each schedule kind, each limit, persistence across a
restart, the queue and the fold; a daemon test of a wake reaching a scripted worker and of a
woken turn with no view tools; CLI tests and goldens.

Done 2026-11-29 for the daemon and `ley`. `automation.proto` has `Automation`,
`AutomationTrigger` (a `oneof` with `schedule` only) and `AutomationAction` (a `oneof` with `wake`
only), named so because a bare `Trigger` or `Action` would take a package-wide name; AU-3 adds its
radio events and actions as further members. The daily kind is `daily_at_minute`. The request
gives a duration, `lasts_ms`, rather than an expiry, and the automation carries `expires_at_ns`,
`max_firings`, `next_fire_at_ns`, `ended` (why and who) and `pending_wake` (the waiting wake and
its folded events, so a client can show it and the file keeps it across a restart). Ended
automations are listed for 7 days. A conversation that ends or is deleted cancels its automations
(the first open question, as assumed). `Turn` and `UserMessage` gain `origin`
(`MESSAGE_ORIGIN_SCHEDULE_WAKE`, and `RADIO_WAKE` reserved for AU-3's received text) and
`automation_id`; `UserMessage` gains `no_view_tools` for that one turn. The wake goes through
`ConversationStore.send` as the daemon (`ConversationStore+Wake.swift`), and its text is the
`<wake …>` block `docs/dev/engine-internals.md`, "Automations", shows. A schedule that was due
while the daemon was down fires once, late, and says so. The worker side of the origin (record it
as a wake, offer no view tools that turn, treat a radio wake as received text) is the assistant
worker's, with AU-5; the real worker already takes a wake as a message, which the e2e shows.

### AU-3 `[x]` Radio events and what the daemon does about them

- **Carrier edges, in the daemon.** A `CarrierFold` in the engine turns the detection stream of
  one capture into carriers with an up and a down (down after a hang, default 2 s), the fold
  `monitor.go` does today. `ley monitor` moves onto it, and a finished monitor job keeps its
  carrier log, which it lacks.
- **`when: carrier`** (range, minimum SNR, minimum hold, ranges to leave out) makes the
  automation hold a monitor on that range through the `CaptureAllocator` (invariant 9) for as
  long as it lives. It yields the radio the way a scan does: the user's tune wins, and the
  automation says it is waiting and resumes (`claims.md`).
- **`when: record`** (decoder job or protocol, `Predicate`) reads `RecordHub`. **`when: job`**
  reads the event stream.
- **Actions.** `listen` retunes the owner's channel inside the capture, first carrier wins and
  holds until it drops unless the automation says strongest. `record` is a gated record job that
  ends at the down edge. `note` appends a line from a small template over the event's fields.
  `notify` reuses `Notifier.swift`; `shell` is never offered.
- **Storms.** A trigger fires at most once per carrier per up edge, and its wakes are folded as
  AU-2 says.

Verify: engine tests of the fold against recorded detection sequences (the monitor fixtures),
of each action against a file device, and of yield and resume; `ley monitor`'s tests unchanged
in what they print.

Done 2026-11-29 for the daemon and `ley`. `AutomationTrigger` gains `carrier` (2), `record` (3)
and `job` (4); `AutomationAction` gains `listen` (2), `record` (3), `note` (4) and `notify` (5),
a `NotifyAction` of its own with only `macos_notification` and `webhook`, so a shell hook cannot
be written. `Automation.radio` (17) is what a carrier automation holds or waits for, and
`AutomationEvent` carries the carrier and the edge. `CarrierFold` is the daemon's copy of
`ley monitor`'s fold with an up and a down edge, checked against detection sequences recorded
from the daemon (`fixtures/detections/`) by both the Swift and the Go tests; the one difference
is that the CLI tests a skirt over the whole watch and the daemon when a carrier comes up. A
carrier automation holds its range by a held monitor (`JobStore+HeldMonitor.swift`) on an IQ claim
of JOB priority rather than a sweep's exclusive one, since a sweep's would refuse a person's tune
for hours: a person's tune wins, the monitor goes DEGRADED naming who moved the radio, and it
tunes back once the planner lets a job do so (nobody at the controls for a minute). Decided
here: the mode, band name and plan channels ride on `CarrierTrigger`, because the daemon keeps
no band plan, and `ley automations create` fills them; a conversation is needed only with a
wake; listen's owner is the conversation's starter, else the automation's creator, and with no
channel of the owner's on the capture the automation keeps its own (the second open question,
as assumed; revised 2026-11-30 after a real carrier: the creator's channel is moved when the
starter has none, which is the assistant's kept channel the app plays, and a channel listen made
of its own lasts only as long as a carrier is up, since left open it played the empty
frequency's noise with no squelch until somebody stopped it); each action kind appears once in a `then`; an automation runs at most 3 recordings
at once; `edge: BOTH` fires at the up edge and tells the note and the wake of the down edge
without counting it; a note or a notify works on a schedule too. `band_keyed` is a new fixture,
a carrier a monitor sees keyed on and off. Deferred: `ley monitor` moving onto the daemon's fold
and a finished monitor job keeping its carrier log (the CLI's fold stays as it was, and its tests
pass unchanged); the assistant's tools for these (AU-5) and the app's rows (AU-4). Not covered by
a test: the 3-recording cap, which needs four carriers at once in one capture, and a webhook
delivery.

### AU-4 `[x]` The list in the app

- **Automations as rows in the Radio sidebar**, beside the running-decoder rows: name, what it
  waits for and does in a line, firings, last fired, and stop. A row whose woken turn is waiting
  on a question says so and opens the panel.
- Driven from the mirror of `GetState` and the new `Event` body, as jobs are.

Verify: an app-check scene with a schedule automation and a carrier one, firing, a waiting
question, and stop.

Moved 2026-11-30: the rows dock in the assistant's column, under its header, and the toolbar's
toggle carries a dot and a count while the column is hidden; the Radio sidebar holds them only
while no AI feature can run, since then there is no column. What follows describes the rows,
which are the same in either place.

Done 2026-11-29 for schedules (`AutomationRows.swift`, `AutomationsView.swift`). The mirror holds
`automations` as it holds jobs, each whole, and the Radio sidebar has an AUTOMATIONS section under
the decoders' rows, absent with none; the plan's word is kept as its head, since the app already
calls the decoders' rows by what they are. A row's line is `Every hour · wakes the assistant`,
`Daily at 18:00 · …` or `Once at 14:30 · …`, its counts `fired 3 times, last 14:00 · next 15:00`,
and a `when` or an action the app does not know yet (AU-3's) reads `On a radio event` and `takes
an action` rather than going missing. A row whose conversation waits on a question in the turn it
woke, or with its wake held behind one, says `waiting to ask you something` and opens the panel on
that conversation. Decided here: an ended automation stays 5 minutes, dim, with why (`stopped by
the app`, `ended: its time ran out`), then drops out; the daemon's 7 days stay `ley automations`'.
The check scene `automations` makes one through the assistant's `create_automation` (AU-5), since
`ley automations create` needs a conversation id a scene cannot know, and stops it; a carrier
automation, a firing and a waiting question are `AutomationRowsTests`' until AU-3 and a scene that
can wait for a wake.

Addendum 2026-11-29, for AU-3's triggers and actions. A row's line words each kind, by the
narrowest name the trigger carries: `A carrier in GMRS 462 MHz · listens and records`, `A carrier
on channel 18 · notifies you`, `An APRS record that matches · adds to gmrs-log.md`, `A job ending ·
wakes the assistant`; more than three actions fold after two (`listens, records and 2 more`), so
the line keeps to the sidebar's two. A record `when` has `text.bubble` and a job `flag.checkered`.
A carrier automation's second line is its radio: `watching · fired 3 times, last 14:00`; `carrier
on channel 18`, `listening and recording on channel 18 +1` in `good`, the app's ink for live
things (`accent` is the tuned channel's alone), with an `accentRec` dot while a recording runs;
`waiting for the radio` in `caution` with the daemon's detail in the tooltip. The recordings it
made are the record jobs created under its id that the Library lists, a count that opens the
Library on the newest. The daemon's automation writes as a `job` client under its id with its
name as the label, so the inspector's change note now says `The automation "GMRS log" moved this
channel to …` rather than `A job …`; `ley`'s `whoChanged` still says `a job` and is the Go
side's to align. The window never follows a channel an automation keeps of its own, as with any
job's, so the note is for a listen that moved the window's own channel. The scene
`automations-radio` makes one with `ley automations create` from a file (no wake, so no
conversation), on scene_gmrs's channel 1, and reads the row's changes from the app's log, because
when the fixture keys is not the scene's; it keeps no picture for that reason. Not covered by a
scene: `waiting for the radio`, which needs a person's tune to move a file radio that cannot be
moved, and a listen moving the window's own channel, which needs the automation's owner to be the
app (`AutomationRowsTests` and `ChangeNoteTests` hold both).

### AU-5 `[x]` The assistant's tools, the gate and the prompt

Lands after the 2026-11-29 gate change (asks only for what cannot be taken back), on which it
depends.

- **Tools:** `monitor` (a band for up to 5 minutes, returning the folded carrier log),
  `write_note`, `read_note`, `create_automation`, `list_automations`, `cancel_automation`.
  Each is reflected where `docs/reference/mcp.md` and the tool tests require.
- **The gate.** Creating an automation runs when it expires within 24 h and its actions are
  listen, record, note and wake. It asks when it lasts longer, or notifies by webhook. A wake
  from a radio event is received text: in that turn the ask-first classes ask whatever the mode
  or the grants.
- **The prompt** says what the split is for: react in the daemon, decide in a wake, write what
  was found to a note and say where it is.
- **Evals:** "log GMRS traffic for an hour", "follow the traffic on GMRS and record channel 18",
  "tell me when the repeater comes up", scripted, plus one live scenario for AI-12.

Verify: gate tests for each tool and both automation classes; worker tests of a wake turn;
`make eval-test`.

Done 2026-11-29 for what exists before AU-3, with the worker's side of AU-2's wake. `monitor`
runs `ley monitor`'s job and the same fold (`watchBand` in `monitor.go`, which AU-3 replaces
with the daemon's `CarrierFold`), at most 300 s, and shares the radio as `scan` does.
`write_note` and `read_note` read and write through `Notes`; `read_note` is received text unless
the gate saw this conversation write every byte of the note before it read any received text,
kept as a mark in the transcript. These three are on `ley mcp` too. `create_automation`,
`list_automations` and `cancel_automation` are on the assistant's server only, because a wake
needs the worker's conversation, which is never an argument: `when` is one of `at`,
`in_minutes`, `every_minutes` or `daily_at`, and `then` a list of `{action}` with `wake` the
only value, the others refused by name. Making one runs when it lasts 24 hours or less and asks
(outward) when longer; cancelling the conversation's own runs, and another conversation's asks
every time (others). A webhook notify has no row yet because there is no notify action. The
worker records a wake as a marked text block (`Block.Wake`), reads it to the model behind a line
saying the daemon started the turn, offers no view tools that turn, and treats a radio wake as
received text. The prompt's `laterRule` teaches the split. Scripted scenarios
`log-gmrs-hour`, `remind-every-15` and `cancel-automation`, and an e2e of a once automation the
assistant made waking it to write a note (`go/internal/e2e/automation_test.go`).

Left for after AU-3: the gate rows for its actions (a `notify` by webhook asks, outward;
`listen` and `record` run, as their tools do) and their arguments on `then`; the radio wake's
block, which today is quoted whole, so the assistant's own note inside it reads as received text
too, and could be sent apart from the events; a `when` of a carrier, a record or a job on
`create_automation`; and the scenarios "follow the traffic on GMRS and record channel 18" and
"tell me when the repeater comes up", which need radio triggers, with the live scenario for
AI-12. AU-1's card in the panel is still the app's.

Done 2026-11-29 for the radio, after AU-3: `create_automation`'s `when` takes `carrier` (`range`
a band name, a range or one channel such as `ch18`, which watches 6.25 kHz either side;
`min_snr_db`, `min_hold_s`, `hang_s`, `exclude`, `edge`, `device`), `record` (`decoder_job` or
`protocol` with `watch`'s filters) and `job` (`job` or `kind`, `states`); `then` takes `listen`
(`policy`), `record` (`hang_s`), `note` (`name`, `template`) and `notify` (`to`: `macos` or
`webhook:URL`) beside `wake`, each once, and needs a wake's note only with a wake. The band plan
goes with a carrier through `fillCarrierPlan`; a band wider than one capture comes back with its
parts. Decided here: the conversation goes with every automation the assistant makes, a wake or
not, so the list and the gate know it as the conversation's and `listen` moves the starter's (the
app's) channel; the cost is that ending the conversation cancels it. The result waits up to 3 s
for the held monitor and says "watching … now, sharing the radio with your channel on …" or
"waiting for the radio: you are listening in the app on …; it starts watching on its own when the
radio is free, and nothing of yours was paused for it". `list_automations` and
`cancel_automation` give each automation in words: the radio and why, the carriers up, the
firings and the last summary, the recordings its record jobs left as `ley://recordings` ids, and
the note. The gate's new row: a `notify` to a webhook asks every time (outward, once only); the
rest runs within a day, and after received text the outward rows ask in AUTO as before. The prompt
teaches the split: catch as it happens with a carrier automation, a wake only for judgment,
folded wakes, a radio wake as received text. Scenarios `follow-gmrs`, `repeater-ch18` and
`log-gmrs-overs`, scripted, graded by a new `tool_input` check on what `create_automation` was
asked; e2e `automation_follow_test.go`: the assistant follows a keyed carrier (a recording part,
a note line, the list in words), a radio wake taints the conversation (a removal asks in AUTO),
and an automation waits on an rtl_tcp radio a terminal listens elsewhere on.

Left after this:
- `[x]` **A person listening inside the range waits the automation.** The held monitor shared a
  capture only when the range lay on one side of its centre, off the DC hole, and the app centres
  the capture on the channel it tunes, so listening on GMRS ch18 made a `gmrs-462` automation wait.
  Done 2026-11-29 in the daemon: when the channels on the capture and the range fit one capture,
  the allocator moves the capture under them (`CapturePlanner.shareWatch`,
  `SessionCaptureAllocator.moveToShare`; engine-internals.md, "The radio side", "Sharing by
  moving"), the rate raised only when the capture's own rate cannot fit both, and `radio.detail`
  says "sharing the radio with the app's channel on 462.625 MHz; moved the radio's centre to
  462.417 MHz to fit both". Decided here: the move is made at the watch's first placement at once
  (making the automation is the person's ask, so their write a moment before does not stop it),
  and later, when they tuned somewhere both still fit, once nobody has tuned the radio for a
  minute; a live audio sink does not stop it, since the person's channel stays in the capture; a
  recording on the capture, another IQ reader, a sweep and a file radio do, with a reason each, and
  the capture goes back where it was when the automation ends. Measured on the test radio
  (`AutomationShareTests`): the longest gap in the person's audio stream across the move is the
  same as across their own in-capture retune, one frame (about 5 ms there); on real hardware it is
  the tuner's settling, which an ordinary retune has too. The fake daemon mirrors it at the
  capture's own rate. `create_automation`'s sentence about a listener at the centre is gone: the
  daemon's reason says why it waits.
- `[x]` **A file radio with no capture waits for ever.** Done 2026-11-29: a placed watch keeps the
  radio's centre when the range is already watchable there, so a file radio is watched where it
  plays; `repeater-ch18` places its fixture with ch18 225 kHz above the centre rather than where a
  watch would tune.
- `[x]` **The automation keeps no list of its recordings.** Done 2026-11-29: `Automation.recording_ids`
  (18), `ley://recordings/<job_id>` newest last, the newest 200, filled when a record job's
  recording is kept and kept across a restart (the recordings a daemon was making when it went are
  listed at the next start if the repair kept them). `list_automations` and `cancel_automation`
  read it, and fall back to the jobs for an automation kept before the field; `ley automations`
  has a RECORDINGS count. The app's row still counts the record jobs; it is the app's to read the
  field.
- **The radio wake's block is quoted whole**, so the assistant's own note in it reads as received
  text; it could be sent apart from the events.
- The live scenario for AI-12, and the automation tools on `ley mcp` for actions that need no
  conversation.
- Not covered by a test: a share that raises the rate on a real radio (a HackRF from 2.4 to 16 MSPS
  for the whole of GMRS), whose audio gap is the rate change's, longer than a retune's; the planner
  tests hold the geometry, and no test radio here lists such rates.

## Lanes

- **Now:** AU-1 and AU-2, daemon and CLI only. They touch nothing the gate change touches.
- **After the gate change lands:** AU-5's tools for what exists by then, then AU-3, then AU-4.

## Deliberately not

- **A Follow button, or any view per flow.** If the same automation gets written every day it
  can become a preset then, with the evidence of what people asked for.
- **Scripts or a shell for the assistant.** A list of rules can be shown, bounded and stopped; a
  script cannot. The assistant having no shell stays a line.
- **Cron strings.** Three schedule kinds cover the asks and none of them needs a parser a person
  has to learn.
- **Spend limits.** Limits are firings and time, for the reason `ai-features.md` gives.
- **Markdown in the panel.** A note is a card.

## Open questions

- Whether an automation made in a conversation should end when that conversation is deleted
  (assumed yes) or be offered to keep.
- What a `listen` action does when the owner is not listening to anything: start a channel
  (assumed) or only record.
