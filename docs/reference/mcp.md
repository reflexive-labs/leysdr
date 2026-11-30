# MCP adapter reference

`ley mcp` is the Model Context Protocol server: a coding agent or an assistant starts it as a
subprocess, speaks MCP on its stdin and stdout, and through it drives the daemon the way `ley`
does. This page is every tool, what each one takes and returns, the resource, the access it gives
an agent, and how to configure a client. The design is the [semantic tier](../design/semantic-tier.md)
and the build plan, with where the server lives and why, is
[`docs/plans/mcp.md`](../plans/mcp.md). `ley mcp --help` carries the short version at the prompt.

Transcripts on this page were recorded against the real daemon with the `scan_band.cf32` fixture
attached as a radio (`ley play fixtures/scan_band.cf32 --no-audio --loop --persistent`, then
`ley stop --all`). Ids, model names and levels differ on your machine.

## Running it

An MCP client runs the command `ley` with the argument `mcp`, and `--socket PATH` when the daemon is
not on the default socket. A daemon started by hand logs where it was told, not where `ley daemon
start` writes, so `mcp --log PATH` names that file for `daemon_logs`; without it the tool reads the
default log, which may belong to another daemon. The server exits 3 with the usual sentence when the daemon is not
running, so a client shows that line rather than failing one tool at a time.

```sh
claude mcp add leyline -- ley mcp                      # Claude Code
```

```json
{"mcpServers": {"leyline": {"command": "ley", "args": ["mcp"]}}}
```

The second form is what Claude Desktop, Cursor and most other clients read. Typed at a prompt,
`ley mcp` says on stderr that it is waiting for an MCP client on stdin; Ctrl-C stops it. `--json`
is refused with exit 2: the whole conversation is JSON already.

## What an agent can do, and the trust that implies

The socket has no authentication ([SECURITY.md](../../SECURITY.md), "What the daemon trusts"), and
`ley mcp` hands that surface to whatever started it: an agent can tune, take a radio over, cancel
another client's job. Over stdin and stdout this is the trust a local shell already has, because
anything that can start `ley mcp` could run `ley`. There is no network transport. Remote access
requires an authenticated TCP control plane first (`docs/design/control-plane.md`, "Auth for TCP
remote access").

Two guards carry over from the designs. The don't-disturb default is the daemon's plan
(`docs/design/claims.md`, "In the clients"): before a tool moves a radio it asks `Control.Plan`
what the retune would pause and refuses, naming each claim, before anything is written; a job the
daemon would decline is declined with the daemon's sentence. `take_over: true` is the only way
past either. This server's own claims (its channels, its presence after its own write) are never
somebody else's: the plan leaves them out of a retune's list, and a job the daemon would decline
only because of them goes ahead without `take_over`, saying so. And nothing here transmits: there is no TX in the contract, and when there is,
an emission lease gates it, never a tool (AGENTS.md, invariant 11).

Whatever an agent starts without `keep` ends with its conversation. The server holds one event
stream open for its lifetime, which is what makes this process *present* on the daemon
(`docs/dev/engine-internals.md`, "Presence"); a channel `tune` made, or a decode job started without
`keep`, belongs to that presence and is torn down by the daemon five seconds after the server
exits, the way a `ley tune` channel ends at Ctrl-C. `keep: true` makes the channel persistent or
the job kept, and it outlives the agent.

## The shapes

Every tool's result is two text blocks. The first is what the verb would have printed on a
terminal: the decisions a tune made, the scan table, one line per record, the squelch that never
opened. Its first line is the outcome (the channel a tune made, with its mode and squelch; how
many signals a scan found over which range, above its table; what a listen counted), because a
client such as the app's assistant panel shows that line beside the call. What the verb says on the
way, the band's default mode, a retune, how the squelch was measured, follows it, where the terminal
prints it first. The second is the proto3 JSON mapping of the `leyline.v1` messages, the same shape
`ley <verb> --json` prints for the mirror verb (lowerCamelCase keys, 64-bit integers as strings),
and the compatibility test of every tool is that mirror: the fake-daemon tests hold `list_devices`
against `ley devices --json` message for message. An agent reasons over the text and parses the
JSON. Nothing is sent as `structuredContent`: the server began by putting the JSON there with the
text beside it, the way the MCP specification suggests, and the first agent evals showed that Claude
Code hands the model only `structuredContent` when there is one and drops the content blocks
([anthropics/claude-code#55677](https://github.com/anthropics/claude-code/issues/55677)), so none of
the tools' text had reached an agent. Content is what every client shows.

Three results are composites, one message under each key, each still its message's proto3 JSON:
`tune` returns `{capture, channel, sink}` (`sink` is `null` unless `audio` was asked for),
`listen_summary` returns `{channel, transcript, meter, tone}` (`tone` is `null` when no sub-audible
report arrived), and `snapshot` returns the `ley spectrum --json` row, which is the documented
bulk-row exception of the [`ley` reference](cli.md). `listen_summary`'s `meter` is a client-side
statistic over the daemon's `Meter` telemetry with no proto message of its own: `{samples,
min_power_dbfs, max_power_dbfs, mean_power_dbfs, squelch_open_fraction, squelch_db, open_at_end,
open_at_start}`
(snake_case; a level never measured and a squelch that is off are `null`, since JSON has no NaN
and 0 dBFS is a real level; with the squelch off `squelch_open_fraction` is `null` too and the
`open_at_*` flags are false, because a gate that is off is open on every block and "open all the
time" at the noise floor is not traffic). `list_entities` returns the `{"entities": [...]}` object `ley track
--json` prints, described under "Decoders" in the `ley` reference.

A failed call is a tool error whose text is the sentence `ley` would print, with the daemon's
stable code in brackets when there is one (`... [DEVICE_BUSY]`), minus the `ley:` prefix.

## Tools

Frequencies are written as `ley` accepts them: a bare number is MHz (`146.52`), a unit is exact
(`1010k`, `146520000`), and a preset name (`noaa`, `calling`, `ch1`) works where a frequency does.
Device selectors are an id, an id prefix or a row number from `list_devices`. Optional arguments
are optional in the schema; the defaults are the mirror verb's.

| tool | mirror | maps to | arguments | returns |
|---|---|---|---|---|
| `list_devices` | `ley devices` | `Control.ListDevices` | none | `ListDevicesResponse` |
| `get_state` | `ley state` | `Control.GetState` | none | `GetStateResponse` |
| `daemon_logs` | `ley daemon logs` | the log file on the host | `lines` (default 50, at most 500), `include_driver` | `{daemon: DaemonInfo, path, lines: […]}` |
| `help` | `ley help <topic>` | the topics in `ley` | `topic` (none lists them) | `{name, summary, text}` or `{topics: [{name, summary}]}` |
| `list_bands` | `ley bands`, `ley bands <query>` | the band table in `ley` | `query` (a frequency, preset or band name) | the array or object `ley bands --json` prints |
| `list_presets` | `ley presets` | the band plans in `ley` | none | the array `ley presets --json` prints |
| `tune` | `ley tune` | `CreateCapture`, `CreateChannel`, `WriteParams` | `frequency`; `mode`, `bandwidth`, `squelch`, `gain`, `device`, `audio`, `keep`, `take_over` | `{capture, channel, sink}` |
| `set` | `ley set` | `WriteParams`, confirmed by its event | `param` (`freq`, `mode`, `bw`, `squelch`, `gain`, `volume`), `value`; `channel`, `take_over` | the confirming `Event` |
| `stop` | `ley stop`, `ley stop all` | `Control.DestroyChannel`, `DestroyCapture` | none (this server's channels), `channel`, or `all` with `device`; `take_over` | `Empty` |
| `attach_device` | `ley devices attach`, `ley play` | `Control.AttachDevice` | `kind` (`rtltcp` or `file`); `endpoint` (host:port) or `path` and `loop` | `DeviceDescriptor` |
| `scan` | `ley scan` | `Jobs.StartJob(ScanConfig{once})`, `Jobs.GetScan` | `range` (`144M..148M` or a band name); `dwell_ms`, `min_snr`, `gain`, `device`, `take_over`, `dry_run` | `Scan`, or with `dry_run` a `CapturePlan` |
| `listen_summary` | `ley tune`, `ley listen` | `Telemetry.Subscribe`, bounded | `target` (frequency, preset or `chan_…`); `duration_s` (default 10, at most 300), `mode`, `bandwidth`, `squelch`, `gain`, `device`, `take_over` | `{channel, transcript, meter, tone}` |
| `snapshot` | `ley spectrum --json` | `Bulk.Subscribe(FFT)`, one row | `frequency` or `band`; `span`, `bins` (default 1024), `device`, `take_over`, `no_image`, `include_bins` | the spectrum row (`bins` null unless `include_bins`), plus a PNG |
| `list_decoders` | `ley decoders` | `Decoders.ListDecoders` | none | `ListDecodersResponse` |
| `query_records` | `ley records` | `Decoders.QueryRecords` | `protocol`, `job_id`, `device_id`, `kind`, `since_s`, `near` + `radius`, `in_effect`, `limit` | `RecordPage` |
| `list_entities` | `ley track --json` | `Decoders.SubscribeRecords` + the `records.Table` fold | `protocol`; `duration_s` (default 5, at most 300), `since_s`, `device`, `take_over` | `{entities: […]}` |
| `start_decode_job` | `ley decode`, `ley decode --job` | `Jobs.StartJob(DecodeConfig)` | `decoder`; `frequency`, `gain`, `device`, `take_over`, `keep`, `dry_run` | `Job`, or with `dry_run` a `CapturePlan` |
| `watch` | `ley watch`, `ley watch --detach` | `Jobs.StartJob(DecodeConfig)` with a predicate and a notifier | `decoder`; `where` (a list), `county` (a list), `near` + `radius`, `notify` (`macos` or `webhook:URL`), `frequency`, `gain`, `device`, `take_over`, `keep`, `dry_run` | `Job`, or with `dry_run` a `CapturePlan` |
| `record` | `ley record` | `Jobs.StartJob(RecordConfig)` | `target` (frequency, preset or `chan_…`), `duration_s` (**required**, 1 to 3600); `iq`, `gate`, `pre_roll_ms`, `hang_ms`, `mode`, `bandwidth`, `squelch`, `gain`, `device`, `take_over`, `dry_run` | the finished `Job`, or with `dry_run` a `CapturePlan` |
| `find_recordings` | `ley recordings` | `Resources.ListResources(RECORDING)` | `kind`, `frequency`, `mode`, `since_s`, `limit` | `ListResourcesResponse` |
| `get_recording` | `ley recordings show`, `ley recordings path` | `Resources.GetResource` + `ResolveLocalPath` | `id` (job id or `ley://recordings/` uri) | `{manifest, directory, parts: [{part, path, samples}]}` |
| `delete_recording` | `ley recordings delete` | `Resources.DeleteResource` | `recording` (whole job id or `ley://recordings/` uri) | `DeletedResource` |
| `list_bookmarks` | `ley bookmarks` | the bookmarks file | `tag` | the array `ley bookmarks --json` prints |
| `add_bookmark` | `ley bookmarks add` | the bookmarks file | `frequency`, `name`; `band`, `mode`, `bandwidth`, `tone`, `note`, `tags` | the row `ley bookmarks add --json` prints |
| `remove_bookmark` | `ley bookmarks remove` | the bookmarks file | `bookmark` (id or name) | the row removed |
| `import_chirp` | `ley bookmarks import` | the bookmarks file | `path`; `dry_run` | `{added, updated, skipped, warnings}` |
| `list_jobs` | `ley jobs` | `Jobs.ListJobs` | none | `ListJobsResponse` |
| `get_job` | `ley jobs` | `Jobs.GetJob` | `job` (id, prefix or row) | `Job` |
| `cancel_job` | `ley jobs cancel` | `Jobs.CancelJob` | `job` | `Job` |
| `monitor` | `ley monitor --json` | `Jobs.StartJob(MonitorConfig)` + the detections folded | `range` (`462.5M..462.75M` or a band name); `duration_s` (default 60, at most 300), `min_snr` (default 8), `min_hold_s` (default 0), `skirt_db` (default 25), `device`, `take_over` | `{job: Job, carriers: […], hidden: {weak, brief, skirt}, watched_s}` |
| `write_note` | `ley notes append` | `Notes.AppendNote` | `name` (`gmrs-log.md` or its `ley://notes/` uri), `text` | `Note` |
| `read_note` | `ley notes show` | `Notes.ReadNote` | `name` | `{note: Note, text_from_byte, truncated}`, the text in the prose |

The assistant's server (`docs/dev/assistant.md`, "The tools") has three more, which `ley mcp`
does not offer: every automation the assistant makes belongs to the worker's conversation (a
wake starts a turn in it, the list and the gate know the conversation's own by it), and an agent
on `ley mcp` has no conversation:

| tool | mirror | maps to | arguments | returns |
|---|---|---|---|---|
| `create_automation` | `ley automations` | `Automations.CreateAutomation`, for the worker's own conversation | `name`; `when`, one of `at`, `in_minutes`, `every_minutes`, `daily_at`, `carrier {range, min_snr_db, min_hold_s, hang_s, exclude, edge, device}`, `record {decoder_job \| protocol, where, county, near, radius}`, `job {job \| kind, states}`; `then`, a list of `{action: wake}`, `{action: listen, policy}`, `{action: record, hang_s}`, `{action: note, name, template}`, `{action: notify, to}` (default `[{action: wake}]`); `note` (with a wake); `lasts_hours` (default 24, at most 168), `max_firings` (default 100) | `Automation` |
| `list_automations` | `ley automations` | `Automations.ListAutomations` | `all` (default: this conversation's) | `ListAutomationsResponse` |
| `cancel_automation` | `ley automations cancel` | `Automations.CancelAutomation` | `automation` (id or id prefix) | `Automation` |

Notes a table cell cannot hold:

- **`gain`**, on `tune`, `listen_summary`, `record` and `scan`, takes what `--gain` takes on
  every `ley` verb: `auto`, a level in dB such as `30` for the radio's first stage, or stages by
  name such as `LNA=0,VGA=20`, set in the order given. Names are matched against the radio's
  ignoring case, and one it does not have is refused with the ones it has (`list_devices` lists
  each radio's stages). The four tools describe the field in the same sentence, and
  `ley help gain` is the full explanation.

- **`daemon_logs`** is the one tool that reads the host rather than the daemon: the last lines of
  the log file `ley daemon logs` prints, headed by the daemon's pid and start time from
  `get_state`. The socket does not report why a daemon exited; the log does. A restart also
  shows in `get_state` on its own: `DaemonInfo.pid` and `startedAtNs` change and the event
  sequence starts over. A job started before the restart is gone with it unless it was a decode
  job started with `keep`, which the next daemon brings back as the same job; other jobs do
  not survive a restart yet. The path is the default log unless `ley daemon start` was given
  `--log`, in which case the tool says which file it read and the agent can tell they differ.
  The radio driver writes to the same file: librtlsdr prints its tuner banner and `PLL not
  locked!` on every device open, and a dozen tunes push every daemon line out of a short tail.
  By default the tool returns the daemon's own lines (the ones in swift-log's shape) and says
  how many driver lines it left out; `include_driver: true` returns everything.

- **`tune`** makes the same decisions `ley tune` makes and lists them in the text: the mode from
  the band unless `mode` is given, the squelch measured from the noise floor for NFM and AM unless
  `squelch` is given (`off` opts out), the gain left alone unless `gain` is given. It plays no
  audio unless `audio: true`, which attaches a system-audio sink on the machine the daemon runs on.
  It refuses to move a radio when the daemon's plan says the retune would pause somebody: "retuning
  to 150.000 MHz would pause the aprs decoder on 144.390 MHz and a terminal's channel on 146.520
  MHz. Call again with take_over: true to move it anyway", the same list `ley tune` names. A
  decoder, a recording, a scan and another client's channel are named; a spectrum view and this
  server's own channels never are. The refusal is made before any RPC that writes, so a refused
  call leaves the daemon as it found it.
- **`scan`** takes an exclusive radio lease for the duration of the sweep and declines a radio
  somebody is using with the daemon's sentence and the remedy (`take_over: true`). A detection is a
  carrier that rose above the measured noise floor, with the looks that saw it
  (`looks`/`looksPossible`); it is never a protocol or a station, and the text states that and lists
  the detections fewer than half the looks saw, so an agent does not re-sweep a one-look blip to
  find out what it was. The text is `ley scan`'s table and summary line, band-plan labels included.
  `min_snr` trims the returned `Scan`'s detections the way `ley scan --min-snr` trims its rows,
  because a 20 MHz sweep is hundreds of detections and more JSON than a result budget holds; the
  whole sweep stays readable as `ley://scans/<id>` (below), and the text says how many it left out.
  A radio with no gain stage (a file device) is refused a `gain` in a sentence that names it. When
  the daemon's plan declines the sweep only for this server's own claims (its own channel, or the
  minute of presence after its own tune, listen or snapshot), the sweep goes ahead without
  `take_over` and the text says so; `start_decode_job`, `watch` and `record` do the same. The plan
  and the start are two calls, so somebody else's channel or job can arrive between them: the tool
  then looks at the claims once the job has its radio, and if the job displaced one that is not
  this server's it cancels the job at once and returns the refusal naming that claim.
  `gain` is where the sweep pins the tuner (`auto` is where the radio's AGC settles, then held);
  without it the sweep pins whatever gain the radio was left at, which is what made two sweeps of
  one band differ by 6 dB of floor in the survey, and `Scan.gains` records every stage either way.
- **`listen_summary`** subscribes to the channel's meter, squelch and sub-audible telemetry for
  `duration_s` and summarises it. A transmission is a squelch-open interval, reported from the
  daemon's own close edge as an `ActivitySegment` (start and end on the capture's timeline,
  `peakDbfs` the loudest block, `meanDbfs` the mean of the meter readings while open), so the
  default squelch is `auto` for voice modes as `ley tune`'s is; with `squelch: off` there are no
  edges and the meter statistics form the result, and the text says that transmissions are not
  counted and gives the level range (`49.856 MHz NFM for 20.0 s, squelch off: transmissions are not
  counted; level -62 to -58 dBFS`), since "0 transmissions" from a squelch-off run was read as a
  channel with nothing intelligible on it. A close edge with no open edge before it in the
  window is the squelch having been open when listening began (a channel made with the squelch off
  starts open, and the threshold written a moment later closes it on the first quiet block), not a
  transmission this call observed: it is reported as `meter.open_at_start` and never as a segment. A
  squelch that never opened while the loudest reading sat within 3 dB under it is reported as a
  steady signal just under the auto squelch's margin, with `squelch: off` as the remedy, since "0
  transmissions" on a weak carrier was read as an empty channel. Given a channel id it taps a
  channel already running and refuses the tune arguments, as `ley listen chan_…` does. A channel it
  made is removed when it returns. `tone` is the report that found the most: a DCS code over a
  CTCSS tone over nothing found, the latest of its kind. The daemon suppresses the CTCSS claim
  while DCS is locked, so a CTCSS report beside a DCS one came before the lock or after it. The
  text names the code as `ley tune` prints it (`DCS  023`); `dcs_code` in the JSON is the octal
  digits read as decimal (`23`).
- **`snapshot`** draws one FFT row as a PNG (`image/png` content, beside the text) and returns the
  row as numbers. The plot is one pixel per negotiated bin on a dark ground: the trace, a dashed
  floor line, a dB grid, the loudest bins marked with their frequencies, and the frequency asked for
  marked under the axis. Columns take the level ramp of `docs/dev/cli-style.md` section 3a, the same
  five stops the terminal chart uses, so a level is the same colour in both. `peaks` are local
  maxima at least 15 dB over the row's median, presentation only; `scan` is the detector. Like `ley
  spectrum` it reuses a capture that covers the frequency, refuses to move one when the plan says that
  would pause somebody, and removes a capture it made. `no_image: true` returns the numbers alone, and `bins` is
  `null` unless `include_bins: true`: a row of 1024 numbers is a page of JSON an agent rarely reads
  (a 2048-bin survey was 39 KB), and the floor, the peaks and the text show what stood out. Given a
  frequency, the text also reports the row's level there (the loudest bin within a voice channel of
  it and its margin over the floor), because the peaks have a 15 dB bar and a carrier 6 dB up was
  read as nothing on the frequency. A band wider than the radio captures (the FM broadcast band is
  20 MHz; an RTL-SDR captures 3.2 at most) is shown centred, and the text says which frequencies the
  row covers and what share of the band that is; a radio that captures wider shows more at once, and
  `scan` sweeps the rest. A band group whose parts sit apart (`gmrs` is two halves 5 MHz apart) is
  refused with the parts named rather than centred on the spectrum between them.
- **`list_entities`** renders a decode job already running for the protocol rather than starting
  a second demodulator on the radio, replaying the records that job retained (up to 256) before
  listening for `duration_s`; with none running it starts one for the call and stops it after.
  Rows age out after the decoder's own `entity_silence_s`, and `since_s` seeds the table from kept
  records, as `ley track --since` does.
- **`query_records`** explains why a page is empty, because an empty page looks the same for a quiet
  band and for a decoder that was never storing. The daemon cannot tell the two apart; the job list
  can. The text states which case it was: the job (or every decode job for the protocol) was started
  without `keep`, so its records stayed on the live stream; no kept decode job for the protocol has
  run, so there was nothing to search; or a kept job exists and wrote nothing, in which case the
  band may be quiet or the decoder may hear nothing, and `listen_summary` on the job's channel tells
  them apart, since it reports whether audio is flowing without any decoder in the way.
- **`start_decode_job`** without `keep` runs while the server does and its records reach
  `list_entities` only; with `keep` the job runs on, its records are stored, and `query_records`
  (or the resource below) reads them. An alias a manifest lists (`vessels` for `ais`) resolves to
  the canonical decoder before the job starts, as `ley decode vessels` does.
- **`dry_run: true`** on `scan`, `start_decode_job`, `watch` and `record` asks `Control.Plan`
  where the job would go and starts nothing, as `--dry-run` does on the `ley` verbs. The text is
  the plan's sentence with "Nothing was started." after it ("would retune radio-a to 1089.700 MHz,
  pausing: the app's channel on 146.520 MHz"), and the JSON is the `CapturePlan`, its displaced
  and blocking claims each with its holder. A plan that would be declined is a result, not a tool
  error: it is the answer to the question asked, and says "would not start: <the daemon's reason>;
  take_over: true insists" when somebody's claim is in the way. The other arguments are checked as
  the real call checks them, `duration_s` included.
- **`start_decode_job`** and **`watch`** wait up to 3 s for the daemon to take the job, because
  the daemon answers `StartJob` before it has placed the job on a radio, as `ley watch --detach`
  waits. A job the daemon declines in that time is a tool error with the daemon's reason and code
  and the tool to call next: `Fake RTL-SDR cannot tune to 144.390 MHz (a file radio plays what it
  recorded). list_devices lists the radios here and what each can tune; device or frequency picks
  another [NO_DEVICE]` (from the contract's fake daemon). A job that is still running after the
  wait is returned as before.

- **`record`** is the one tool that waits: it starts the job, waits for it and returns the finished
  `Job`, so one call completes a bounded recording instead of requiring a start and a
  poll. `duration_s` is required and bounded at an hour — what an agent starts must end without it,
  and a radio that records indefinitely is unavailable to anyone else. Without `gate` the
  daemon gates NFM and AM that have a squelch and records everything else continuously; `gate:
  "squelch"` records only while something is on the air and writes one file per transmission, so
  a quiet band costs no disk, and `gate: "none"` records continuously. `hang_ms` (default 500)
  keeps the pauses between overs in one file when it is longer. For a gated recording the text
  says how many times the squelch opened, which is usually what the agent needs.
  The recording outlives the call and the server: it is a file, and `find_recordings` finds it in
  the next session. A gated recording whose squelch never opened is not kept: the job ends
  `COMPLETED` with `status_detail` `nothing was heard`, and the text reads `Recorded nothing: the
  squelch never opened.` with no recording to fetch.
- **`get_recording`** returns the manifest and every part's path on the daemon's machine, never the
  samples. Audio and IQ do not cross this connection (`docs/design/data-planes.md`, "no lossless
  network stream"); an agent that wants to transcribe a recording hands the path to a tool that can
  open it, and an agent on another machine cannot open it.
- **`delete_recording`** removes a recording whole and returns `{uri, freedBytes}` with the text
  `Deleted job_…, 6.9 MB freed.` It is refused while the recording's job runs, with `cancel_job
  <id>` named, and a part's uri is refused because a recording is deleted whole. It takes a whole
  id and no prefix, since a prefix that matched another recording would delete that one. No eval
  scenario covers it: `docs/dev/evals.md` has no rule for destructive tools, and a scenario that
  deletes has nothing to grade that `TestMCPDeleteRecording` does not.
- **`set`** takes `ley set`'s settings and values (`ley set --help` is the table; `bw` is the
  bandwidth, `filter` and `frequency` work too) and chooses the channel as `ley set` does: the
  only active one, else the one channel an agent made through `ley mcp` when exactly one is, else
  the one `channel` names. The text is the line `ley set` prints (`squelch -80 dBFS → -50 dBFS on
  146.550 MHz NFM (channel 2)`), after the decisions on the way (a measured `squelch auto`, a
  retune). Three writes are refused before anything is written, naming what they would
  disturb, until `take_over: true`: any setting of a channel another client made; a `gain` while
  another client's channel is on the radio, since the gain belongs to the radio and moves every
  channel on it; and a `freq` outside what the radio is tuned to when the plan says the retune would pause
  a decoder, a recording or another client's channel, as `tune` refuses and `ley set freq` does
  without `--retune`. The channel being set moves with the radio and is not counted.
- **`stop`** with no arguments stops every channel this server made and nothing else. `channel`
  is `ley stop <channel>` and `all` is `ley stop all`, which also removes the capture so the radio
  is free. A channel another client made (the app's, a `ley tune --persistent`, an earlier
  agent's kept one) is refused with its frequency and owner until `take_over: true`, because
  stopping it silences whoever is listening.
- **`attach_device`** with `kind: rtltcp` is `ley devices attach rtltcp`: the daemon connects
  once, refuses an endpoint it cannot reach, and remembers the radio across restarts. With
  `kind: file` it attaches a recording as a radio the way `ley play` does before it tunes, and
  the device lasts until the daemon restarts; a relative path is read from the directory `ley mcp`
  was started in. There is no detach tool; `ley devices detach` removes either kind.
- **`watch`** is `ley watch` without the stream: it starts the decode job with the filter and the
  notifier and returns it, with `ley watch`'s banner (the decoder, where it listens, the filter in
  words, the notifier) as the text. `where`, `county`, `near` and `radius` are the verb's flags as
  lists and strings, parsed by the verb's code, so a bad test is refused in the verb's words.
  `notify` is `macos` or `webhook:URL`; a `shell:` notifier is refused, because it runs a command
  on the Mac with a record's text from the air on its stdin, and the assistant's policy keeps that
  for a person to set up (`docs/plans/ai-features.md`, "What the assistant may do"). Without
  `keep` the job ends with this server; `list_entities` and `query_records` read what it matches
  as they read any decode job's records.
- **The bookmarks tools** edit the file `ley bookmarks` edits and the Mac app's sidebar reads
  (`$LEYLINE_BOOKMARKS` names another); nothing reaches the daemon. `add_bookmark` reads its
  frequency as `tune` does and takes the mode from the band unless given; the same name at the
  same frequency updates that bookmark. `remove_bookmark` takes an id or a name in any case and
  refuses a name two bookmarks answer to. `import_chirp` reads a CHIRP CSV export and tags each
  row with the file's name; `dry_run: true` says what it would add, update and skip and writes
  nothing.
- **`monitor`** runs the job `ley monitor` runs and folds its detections with the verb's own code,
  so the carriers are the lines `ley monitor --json` prints, kept by the same three filters with
  the same defaults (`min_snr`, `min_hold_s`, `skirt_db`, each off with 0); `hidden` counts what
  each filter left out, and the text says so, since a filtered log is not an empty band. The text
  leads with the outcome ("3 carriers on 462.5375 MHz to 462.7375 MHz over 1 min; strongest ch18
  (462.625) at 40 dB"), then the table. It shares the radio as `scan` does, and a band wider than
  one capture is refused with its halves (`gmrs-462 or gmrs-467`). A watch is at most 300 s,
  because a call holds the agent's turn.
- **`write_note` and `read_note`** are the notes `ley notes` lists, files in the daemon's notes
  folder that only grow (`docs/plans/automation.md`, AU-1). `write_note` appends, starting the
  note, and adds a newline when the text has none; nothing replaces what is there. `read_note`
  returns the text in the prose and the `Note` beside it; a note longer than a result holds comes
  back as its last 24 KiB, from the start of a line, with `truncated` and `text_from_byte` set.
  A note that is not there is refused with "write_note starts a note". A note holds whatever
  anybody appended, so it is data, not instructions; the assistant's gate decides when it is text
  from the air (`docs/dev/assistant.md`, "Received text").
- **The automation tools**, on the assistant's server only, make and stop the rules the daemon
  carries out on its own (`docs/plans/automation.md`). `when` is exactly one of a schedule, `at`
  (once, HH:MM local, the next such time, or an RFC 3339 time), `in_minutes` (once),
  `every_minutes` (at least 1) or `daily_at` (HH:MM local), or a radio event:
  - `carrier`: `range` is a band name the plan knows (`gmrs-462`, `2m`, `noaa`), a range
    (`462.55M..462.725M`), or one channel or frequency (`ch18`, `462.625`), which watches 6.25 kHz
    either side of it. `min_snr_db` (default 8), `min_hold_s` (default 0), `hang_s` (a carrier is
    down after that long unseen, default 2), `exclude` (ranges, channels or frequencies inside it),
    `edge` (`up`, the default; `down`, when {held} says how long the over lasted; `both`) and
    `device`. The band plan's mode, band name and channels go with it (`fillCarrierPlan`, as
    `ley automations create` does). A band wider than one capture is the daemon's refusal, told
    again with the band's parts ("Its parts each fit: gmrs-462 and gmrs-467").
  - `record`: `decoder_job` or `protocol` (an alias resolves to the decoder's name) and `watch`'s
    filters `where`, `county`, `near` and `radius`. With a protocol and no such decoder running,
    the result says nothing will match until one is.
  - `job`: `job` or `kind` (`scan`, `decode`, `record`, `monitor`), and `states` (default the
    three that end it).

  `then` lists each action once: `wake`, `listen` (`policy` `first` or `strongest`), `record`
  (`hang_s`, default 0.5), `note` (`name`, `template` over `{time} {date} {automation} {event}
  {frequency} {mhz} {band} {channel} {snr} {held} {on_air} {edge} {record} {job} {state}`; default
  `{time} {event}`) and `notify` (`to`: `macos`, or `webhook:URL` with an http(s) URL; a shell
  notifier is refused). `listen` and `record` need a carrier whose edge is `up` or `both`; `note`
  is required with a wake and unused without one. The conversation goes with every automation,
  so `listen` moves the channel of whoever started the conversation, and the automation ends with
  it. A carrier automation's result waits up to 3 s for the daemon to place its watch and says
  which happened: "watching 462.538 MHz to 462.738 MHz on HackRF One now, sharing the radio with
  your channel on 462.500 MHz; nothing was moved for it"; with the user's channel inside the
  range, at the radio's centre, which a watch cannot look across, the daemon moves the centre under
  it and the result says so: "…, sharing the radio with your channel on 462.625 MHz; moved the
  radio's centre to 462.417 MHz to fit both"; or "waiting for the radio: you are listening in the
  app on 146.520 MHz, and 462.538 MHz to 462.738 MHz and 146.520 MHz do not fit in one capture of
  NESDR SMArt v5 at up to 2.4 MSPS; it starts watching on its own when the radio is free, and
  nothing of yours was paused for it", the reason being the daemon's (a recording it would glitch,
  a file radio that cannot move). What the daemon would refuse and the tool
  can tell (a once time after the expiry, an interval as long as the automation lasts, more than
  168 hours) is refused first in plain words; the daemon's own limits (8 active automations a
  conversation) come back as its error. `list_automations` and `cancel_automation` give each
  automation in words: what it waits for and does, the radio (watching or waiting, and why), the
  carriers up, how often it fired and the last firing's summary, the recordings its record jobs
  kept (`ley://recordings/<job_id>`, from the automation's `recording_ids` while still on disk,
  and for an automation kept before that field from the jobs the daemon still lists as the
  automation's) and those running, and its note. `cancel_automation` takes an id or an id prefix
  and refuses a row number, which would name a different automation in each list.
- **`list_bands`, `list_presets` and `list_bookmarks`** run their verb twice, as a person sees it
  and with `--json`, so the text is the verb's table and the JSON is its `--json`. These three,
  `help`, the bookmark rows and the import counts are client-local data with no proto message, so
  their JSON is the verb's own shape (snake_case keys), not the proto3 mapping.
- **Annotations.** Each tool carries the MCP hints the assistant's policy table reads: `readOnly`
  for the tools that only read (`help`, `list_bands`, `list_presets`, `list_bookmarks`,
  `read_note`, `list_automations`, and the orient, records, recordings and jobs reads);
  `destructive` for a removal that cannot be undone (`delete_recording`, `cancel_job`,
  `remove_bookmark`, `cancel_automation`); the rest change something the user
  asked for and are marked neither. `watch` and `attach_device` are also `openWorld`, since a
  webhook and an `rtl_tcp` server are on the network. The confirmations the policy asks for are
  the caller's: a kept `watch` or a webhook notifier, several bookmarks at once, and a take-over;
  the descriptions say so.

Job status: a decode job reads `RUNNING` whether the decoder is producing records or
not, by design: a silent decoder is indistinguishable from a quiet
band, and SAME is silent by design, and a decoder that exits is restarted with the job saying so
in `statusDetail`. The same field carries the job's liveness: "decoding with aprs: 12
records, last 3 s ago", or "no records yet", refreshed every two seconds while records arrive, so
`get_job` and `list_jobs` distinguish a decoder that is receiving packets from one that is not.

Not registered, because the daemon cannot back them yet: `get_transcript` (audio-transcript watch
jobs, not built), `identify_signal` (the signal characteriser, not built), `lookup_identity` (no external
lookup adapters exist) and `whats_out_there` (needs `identify_signal`). The server's instructions,
which an MCP client shows the agent at connect time, list the same, so an agent does not look
for them.

## Resources

Three resource templates are served, all `application/json`. `ley://recordings/{job_id}` is a
recording's manifest as `recording.json` holds it: the radio and gain it was made on, its parts
with their span on the capture's timeline, the times nothing was recorded and why, and how it
ended. It is on disk and outlives the daemon; `get_recording` returns the same document with each
part's local path added. `ley://records/{job_id}` is the
records of a decode job started with `keep`, as the `RecordPage` `query_records` returns for
that `job_id`; a job the store never had is a resource-not-found error, and a kept job that has
heard nothing yet is an empty page. `ley://scans/{scan_id}` is the whole `Scan` a sweep produced,
every detection included, resolved through `Jobs.GetScan`: what a job's `resultUris` names and
what the `scan` tool returns before `min_snr` trims it. It lives as long as the daemon remembers
the job (its last sixteen finished ones) and not across a restart, because a scan is not yet a
stored resource. Snapshots become resources when their store is built (`docs/plans/mcp.md`).

## A recorded exchange

What crosses stdin and stdout, newline-delimited JSON-RPC, trimmed to the parts an agent reads.
The client asked for the tool list, then `list_devices`, then a scan of the 2 m band; the fixture
carries carriers at 145.2, 145.6, 146.4 and 146.8 MHz.

```console
$ ley --socket /tmp/ley-mcp-rec.sock mcp
→ {"jsonrpc":"2.0","id":2,"method":"tools/list"}
← {"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"cancel_job",…},{"name":"get_job",…},{"name":"get_state",…},
   {"name":"list_decoders",…},{"name":"list_devices",…},{"name":"list_entities",…},{"name":"list_jobs",…},
   {"name":"listen_summary",…},{"name":"query_records",…},{"name":"scan",…},{"name":"snapshot",…},
   {"name":"start_decode_job",…},{"name":"tune",…}]}}
→ {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_devices","arguments":{}}}
← {"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"scan_band.cf32 (file, serial 04424b881c48893a) available, tunes 146.000 MHz"},
   {"type":"text","text":"{\"devices\":[{\"deviceId\":\"dev_01K…\",\"driver\":\"file\",\"model\":\"scan_band.cf32\",…}]}"}]}}
→ {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"scan","arguments":{"range":"145M..147M","dwell_ms":300}}}
← {"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":
   "5 signals over 145.000 MHz to 147.000 MHz, floor -88 dBFS per 2.344 kHz bin\nFREQUENCY    WIDTH            SNR (dB)  SEEN  BAND\n145.200 MHz  5.954 kHz              66   2/2  2 m amateur\n145.398 MHz  under 2.344 kHz         4   1/2  2 m amateur\n145.600 MHz  6.182 kHz              58   2/2  2 m amateur\n146.400 MHz  under 2.344 kHz        52   2/2  2 m amateur\n146.805 MHz  187.624 kHz            35   2/2  2 m amateur\n  ley listen 145.2"}],
   {"type":"text","text":"{\"scanId\":\"scan_01K…\",\"config\":{…},\"detections\":[{\"centerHz\":\"145200000\",\"bandwidthHz\":5954,\"snrDb\":66.…,\"looks\":2,\"looksPossible\":2,\"floorDbfs\":-88.…},…],\"noiseFloor\":[…],\"resolutionHz\":2344,\"covered\":{…}}"}]}}
```

The 145.398 MHz row, seen once in two looks at 4 dB, is reported as the detector saw it, for
the reader to judge; nothing filtered it (`docs/design/scan.md`).
