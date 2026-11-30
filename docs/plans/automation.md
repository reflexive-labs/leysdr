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
keeps notes in memory. Still to do: the assistant's `write_note` and `read_note` (AU-5) and the
panel's card with Open and Show in Finder (the app), with its app-check scene.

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
as assumed); each action kind appears once in a `then`; an automation runs at most 3 recordings
at once; `edge: BOTH` fires at the up edge and tells the note and the wake of the down edge
without counting it; a note or a notify works on a schedule too. `band_keyed` is a new fixture,
a carrier a monitor sees keyed on and off. Deferred: `ley monitor` moving onto the daemon's fold
and a finished monitor job keeping its carrier log (the CLI's fold stays as it was, and its tests
pass unchanged); the assistant's tools for these (AU-5) and the app's rows (AU-4). Not covered by
a test: the 3-recording cap, which needs four carriers at once in one capture, and a webhook
delivery.

### AU-4 `[ ]` The list in the app

- **Automations as rows in the Radio sidebar**, beside the running-decoder rows: name, what it
  waits for and does in a line, firings, last fired, and stop. A row whose woken turn is waiting
  on a question says so and opens the panel.
- Driven from the mirror of `GetState` and the new `Event` body, as jobs are.

Verify: an app-check scene with a schedule automation and a carrier one, firing, a waiting
question, and stop.

### AU-5 `[ ]` The assistant's tools, the gate and the prompt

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
