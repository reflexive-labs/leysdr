# Engine internals

Status: v0 implementation contract. Companion to `docs/design/control-plane.md` and `docs/design/data-planes.md`;
the wire contract is `proto/leyline/v1`, the engine contract is `engine/Sources/EngineCore/CoreProtocols.swift`.
AGENTS.md invariants apply throughout; this document specifies their engine implementation.

## Module map

```
swift/LeylineProto/           SwiftPM package: generated leyline.v1 messages + grpc-swift 2 stubs —
                              never hand-edit (`make proto`). Its own package outside engine/, so the
                              Apache-2.0 contract is not inside the GPL directory and the app can
                              depend on it without the engine (../decisions/D2-licensing.md).

engine/                       SwiftPM package (macOS 26+, Swift 6 toolchain, Swift 5 language mode),
                              depending on swift/LeylineProto for the contract. One product,
                              `leylined`; every declaration in the libraries is `package`, visible to
                              the targets here and to nothing outside.
├── Sources/CRTLSDR           optional dlopen shim over librtlsdr
├── Sources/CHackRF           optional dlopen shim over libhackrf
├── Sources/EngineCore        library: the engine. Proto-free: it never imports LeylineProto.
│   ├── CoreProtocols.swift   the contract (hand-written): the timebase here, and devices, capture,
│   │                         channels, sinks and jobs in its CoreProtocols+*.swift siblings
│   ├── Identifiers.swift     ULID + prefixed IDs
│   ├── Buffers.swift         SampleBuffer / SampleFormat / SampleStorage
│   ├── Model.swift           DeviceDescriptor, GainElement, ChannelConfig helpers, EngineError codes
│   ├── Rings.swift           lock-free SPSC rings (audio floats, sample blocks)
│   ├── Signposts.swift       os_signpost wrappers (no-op off macOS)
│   ├── BlockingWork.swift    runs non-cancellable blocking calls (device open, close and joins) off
│   │                         the cooperative pool
│   ├── Devices/              DefaultDeviceRegistry, RTLSDRDevice, HackRFDevice, RTLTCPDevice,
│   │                         FilePlaybackDevice, IQFile (sidecar format)
│   ├── Capture/              DefaultCaptureEngine (actor façade) + CaptureDSPCore (hot path, DSP thread)
│   ├── Channels/             DefaultChannelEngine (actor façade) + ChannelDSPCore (hot path)
│   ├── DSP/                  Kernels (Accelerate + portable), FIR, NCO, Channelizer, Demodulators, FFT,
│   │                         SpectrumLadder, BandFloor (the band's noise floor), CaptureLevel (rails
│   │                         and peak), AudioSpectrum (a channel tap's FFT), SweepPlan (scan job sweep
│   │                         math), EnergyDetector (carrier detection), SubAudible (CTCSS), DCS,
│   │                         Persistence (phosphor histogram)
│   └── Sinks/                CoreAudioSink (AVFoundation), NullSink, CallbackSink
├── Sources/LeylineServer     library: the daemon. gRPC over UDS; maps EngineCore <-> leyline.v1
│   ├── Server.swift          Daemon: GRPCServer + UDS lifecycle, the stop order
│   ├── Lifecycle.swift       default paths, environment lists, signals, serve-then-teardown
│   ├── ClientContext.swift   per-RPC client identity (interceptor -> task-local)
│   ├── Session/              SessionStore actor (devices/captures/channels/sinks tables, events,
│   │                         attribution, the claims ledger), one SessionStore+<concern>.swift
│   │                         extension per table
│   ├── Jobs/                 JobStore (the job table) with JobStore+Scan, +Monitor and +Decode;
│   │                         ScanRunner (sweep execution), MonitorRunner (the stationary band-watch),
│   │                         DecodeRunner and IQDecodeRunner (a decode job's plugin and its records),
│   │                         DecodeLiveness, SessionCaptureAllocator (don't-disturb capture and
│   │                         channel leasing for jobs)
│   ├── Decoders/             DecoderRegistry (manifests on disk), PluginProcess (the stdio wire),
│   │                         RecordHub (the live plane), RecordStore/RecordWriter (kept records),
│   │                         PredicateEval, Notifier
│   ├── Recording/            JobStore+Record, RecordRunner (a record job's drain and gate),
│   │                         RecordGateMachine (the squelch state machine, no DSP), PartWriter (one
│   │                         open file + the manifest), RecordingStore (the directory, retention,
│   │                         restart repair), PlaybackEngine + WAVReader (playing a recording back
│   │                         through the daemon's own audio device)
│   ├── Services/             Control, Telemetry, Bulk, Jobs (scan, monitor, decode and record
│   │                         implemented; watch UNIMPLEMENTED), Decoders, Resources, Notes,
│   │                         Credentials, Usage, Assistant, Automations
│   ├── Notes/                NoteStore (`<data>/notes`, append only)
│   ├── Automations/          AutomationStore (automations.json, the tick, the wake queue)
│   ├── AI/                   SecretStore (keychain or key file), CredentialStore (ai.json),
│   │                         WorkerProcess (`ley worker check`), Ledger (usage.jsonl), UsageRecorder,
│   │                         ConversationStore (the assistant's conversations), AssistantWorker
│   │                         (`ley worker assistant`)
│   ├── ChildProcess.swift    a spawned program on pipes: decoder plugins and `ley` workers
│   ├── ProgramLocator.swift  finds a program by name beside `leylined`, then on `PATH`
│   ├── Bulk/                 stream registry: FFT/audio/IQ subscriptions -> rings -> gRPC frames
│   ├── WriteCoalescer.swift  ParamWrite coalescing
│   ├── RememberedDevices.swift  devices.json beside the socket: the rtl_tcp endpoints to re-attach
│   └── Mapping/              engine <-> proto conversions
├── Sources/LeylineDaemon     executable `leylined`: DaemonCommand (ArgumentParser: --socket,
│                             --log-level, --pidfile, --data, --ley, ...) and the generated Version.swift
├── Sources/S2Throughput      executable `s2-throughput`, the S2 harness (../decisions/S2-throughput.md);
│                             built, not shipped
├── Sources/FakeDecoder       executable `leyline-fake-decoder`, a decoder plugin that decodes nothing,
│                             for the decode-job tests; built, not shipped
├── Sources/FakeWorker        executable `leyline-fake-worker`, a `ley worker assistant` that plays a
│                             script, for the assistant tests; built, not shipped
├── Tests/EngineCoreTests     unit tests; fixture round-trips. Most of the target builds and runs on Linux;
│                             `KernelParityTests` and anything under `#if canImport(Accelerate)` or
│                             `#if canImport(AVFoundation)` need macOS and do not compile elsewhere.
├── Tests/LeylineDaemonTests  the daemon in-process over a real socket (`DaemonTestHarness`)
└── Tests/TestSupport         fakes both test targets drive (the rtl_tcp server); no product depends on it
```

Go clients live in `go/` (`docs/reference/cli.md` for the verb tree). `go/internal/fakedaemon` is an in-memory
implementation of the leyline.v1 services used to test `ley` without hardware or Swift.

## Threads and ownership

There are exactly three kinds of execution context in the engine. Every function is in one of them.

1. **Device I/O thread** — owned by the `RadioDevice`. `RTLSDRDevice` runs `rtlsdr_read_async` on a
   dedicated `Thread`; `FilePlaybackDevice` runs a paced reader `Thread`. The device calls `deliver`
   with a borrowed native-format `SampleBuffer` (`.cu8` for RTL-SDR, `.cf32` for files) and the
   `SampleTime` of the first sample. `deliver` must return quickly: it converts into the next free
   slot of the capture's block ring and signals the DSP thread. A full ring drops the block, counts
   an overrun, emits a signpost and writes the dropped samples' place into the capture's
   `CaptureGapLog` (preallocated slots, a seqlock each; docs/design/recording.md, "Gaps") — it
   never blocks the device. A capture ring carries complex
   baseband only: a real-valued (`.f32`) buffer is refused before it can take a slot or move the
   timeline, and counted as `CaptureStats.unsupportedBlocks` so a misrouted device never reads as a
   throughput problem.
2. **DSP thread** — one per capture (`Thread`, `.userInteractive` QoS, named `leyline.dsp.<cap_id>`).
   Loop: wait for a block; snapshot the channel table; for each channel run
   channelizer → demodulator → squelch/meter → `AudioSink.write`; run the spectrum ladder; feed
   capture taps. Everything here is synchronous and allocation-free, and holds no lock across a
   call (the two short locks it does take are in "Hot-path rules" below). Config changes arrive by
   *swapping* immutable tables (see below), never by mutating shared state under the DSP thread.
3. **Control plane** — Swift concurrency. `DefaultCaptureEngine`, `DefaultChannelEngine`,
   `DefaultDeviceRegistry` and the daemon's `SessionStore` are actors. They own the hot-path core
   objects and hand them configuration. Nothing here blocks a cooperative-pool thread: a driver
   call that can block (`rtlsdr_open`, a connect) and every join of a device or DSP thread runs
   through `BlockingWork`, which waits on a thread of its own. The pool has one thread per core,
   and a few parked joins would otherwise leave no thread for any actor in the daemon.

### Hot-path rules (invariant 4, enforced)

- No `async`, no `await`, no actor hops, no `Task`, no `DispatchQueue` from the device or DSP thread.
- No allocation: all scratch is `SampleStorage` sized at configure time for `maxBlock`. If a block
  would exceed scratch, process it in sub-blocks; never grow.
- No locks *held across calls*. The hot path is not lock-free, and takes exactly two kinds of
  short lock:
  - **The table copy.** Config handoff uses one pattern: the control side builds a new immutable
    table (channels, subscribers, taps) and stores it under an `NSLock`; the DSP thread takes the
    lock, copies the reference, releases — a few nanoseconds, once per block. Anything
    finer-grained than "per block" is unnecessary at 16384-sample blocks.
  - **The wake-up poke.** A ring the DSP or device thread writes wakes its reader task with
    `AsyncStream.Continuation.yield` on a stream buffering the newest one element: the channel
    telemetry queue (`ChannelTelemetryQueue.push`), the bulk audio source and `FrameRing.write`
    once per block, and the anchor stream once per stream start (`CaptureDSPCore.publishAnchor`).
    `yield` takes the stream's internal lock for the hand-off. This is the one place the hot
    path calls into Swift concurrency's runtime; the rings themselves are lock-free.
- Sinks copy-or-consume. `CoreAudioSink.write` pushes into an SPSC float ring the render callback
  drains; bulk-stream sinks push into a slot ring and poke an `AsyncStream<Void>` (buffering
  newest 1) whose reader `Task` drains the ring into gRPC frames.
- `os_signpost` intervals around: block ingest, per-channel process, ladder pass, ring overrun
  events. Category `"SamplePath"`. The spikes (S1/S2) are measured from these.

### Block size

Ring blocks are 16384 complex samples. `RTLSDRDevice` asks librtlsdr for `buf_len = 32768` bytes
(`buf_num = 32`), so one USB callback is exactly one slot. A libhackrf callback is larger; capture
ingest splits it into 16384-sample slots without allocating. The block ring holds 64 slots of cf32
(8 MiB per capture, ~0.44 s at 2.4 MSPS). `FilePlaybackDevice` delivers the same block size.

## Capture pipeline

```
device (cu8/cs8/cf32) ──deliver──▶ convert to cf32 ──▶ BlockRing ──▶ DSP thread
                                                                   ├─▶ Channel[n]: NCO mix ▶ FIR↓D1 ▶ FIR↓D2 ▶ demod ▶ squelch ▶ sinks
                                                                   ├─▶ SpectrumLadder: window ▶ FFT(N) ▶ |X|² dB ▶ subscribers (rate-limited)
                                                                   └─▶ CaptureTaps: cf32 blocks (IQ recording / IQ bulk stream)
```

### Conversion

`.cu8 → .cf32`: `(u − 127.5) / 127.5`, done in one vDSP pass (`vDSP_vfltu8` with stride, then
`vDSP_vsmsa`). Portable kernel does the same loop. `.cs8 → .cf32`: `/128`; `.cs16 → .cf32`:
`/32768`. Before the
conversion, `deliver` walks the native block once more for the samples at the converter's rails
and the peak (`Kernels.countAtRails*`, the same plain loop on both platforms), which is where the
capture's level comes from ("Telemetry service" below).

### Timebase and anchor

`SampleTime.sampleIndex` is the count of samples delivered on this capture's timeline since the
capture first streamed. The `CaptureAnchor` is set when the first block arrives:
`hostTimeNsAtSampleZero = now − blockDuration`. Retune does not restart the stream and does not
touch the anchor. Sample-rate change restarts the stream: the index continues monotonically (no
reset) and a new anchor is published (`Event.anchor`). Device loss → `.detached`; rebind on
matching-serial replug continues the same `CaptureID` and index and publishes a new anchor.

**The daemon's wall clock.** `now` above is `WallClock.nowNs()`: CLOCK_REALTIME plus an offset
that is zero unless the development flag `leylined --wall-clock HH:MM` sets it. The flag sets the
offset once at startup, before any capture exists, to today's HH:MM in local time minus the real
time, so the daemon's clock reads HH:MM when it starts and advances in real time from there. Staged
screenshots use it to show a chosen time of day. Everything the daemon dates goes through the same
offset: capture anchors, and with them every frame's and decode record's wall clock, recording
start and end times and part names, job creation times, the record store's job times, and a
key's added, last-used and checked times and the usage ledger's report times. Real
elapsed time uses `WallClock.realNowNs()`: the retention cutoffs (`--store-age`,
`--recordings-age`), the don't-disturb window, the overrun log's rate limit, the daemon's start
time, an alert's validity check and the ULID timestamp. Clients compare dates against their own
clock, so under a shift `ley track --since` and `ley devices-seen` ages are off by the offset.

**A silent daemon.** `leylined --no-audio` makes every system audio sink a `SilentAudioSink`
(`SinkFactory.setSilenced`, once at startup): a client's sink is attached, reported and fed as
usual, a recording's playback paces as usual, and nothing is played. `leyshots` starts its daemons
with it, so a shot or a check run plays nothing through the speakers of the Mac it runs on.

**A slow sweep on a file.** A file device tunes only the point it was recorded at, so a scan on
one is a single step that ends a quarter of a second after it starts. `leylined
--file-scan-dwell MS` raises the dwell of a scan on a file device to MS milliseconds when it asks
for less (`JobStore.scanDwellMs`), so a check scene can press Stop or click elsewhere while the
sweep runs. The step ends once it has the rows that dwell implies, a whole number of row
intervals, so it lasts about MS; it gathers more rows at the same false-alarm budget per sweep. A
scan on any other driver keeps the dwell it asked for. `leyshots` passes it for a check scene's
`sweep_dwell`.

**The decoder list a person sees.** A `--no-hardware` daemon lists the decoders marked `test_only`
(`iqstat`, `speech-scripted`) beside the rest, so a test, an eval or a check scene can find them.
`leylined --hide-test-decoders` leaves them out of `ListDecoders` again, as a daemon with hardware
does (`Daemon.Config.listsTestOnly`); a job may still name one. `leyshots` passes it for every site
scene, so a picture of the Decoders sidebar lists what a person's app lists.

**Test radios that are held.** `leylined --no-hardware --test-held-radio SPEC` (repeatable, and
hidden from `--help` because it is a test fixture) lists a radio that reads as another program's:
`IN_USE` with `held_externally`, `held_by` and `held_by_pid`, as the registry marks a real dongle
it cannot open. SPEC is `MODEL` (nobody named), `MODEL,self` (the daemon's own pid under the name
`leylined`, the stale-handle case) or `MODEL,NAME,PID`. The radio (`HeldTestDevice`) refuses every
open with the `DEVICE_BUSY` sentence a real held radio gets, and stays held whatever the registry
decides. Its driver is `test-held` and it carries the `test_fixture` flag, and the daemon refuses
the flag without `--no-hardware`, so a made-up radio is never listed beside real ones. `leyshots`
passes one per entry of a check scene's `held_radios`.

**Capture-owned index base.** Devices number samples per stream: `RTLTCPDevice`, the rtl-sdr
callback and `FilePlaybackDevice` all restart at 0 on every `startStreaming`. The capture, not the
device, owns the timeline. `CaptureDSPCore` keeps an `indexBase`; `expectNewAnchor()` (called by
`DefaultCaptureEngine` before every stream start) marks the next delivered block as the start of a
new *device epoch*, and on that block the core sets `indexBase = lastDeliveredEnd − deviceIndex` so
the committed index `deviceIndex + indexBase` continues exactly where the previous epoch ended. The
anchor is computed from the rebased index, so `hostTimeNsAtSampleZero` and frame `SampleTime`s
agree. Before installing a new rate `setSampleRate` waits for the DSP thread to drain the ring
(`drainPending`) so no old-rate block is processed under the new plan, and the spectrum ladder
clamps each subscriber's `nextDue` to at most one interval past the current index so a shrunken
interval (or a rewound timeline from a misbehaving device) can never stall rows.

**Channels start over across a restart.** Alongside `expectNewAnchor()`, `DefaultCaptureEngine`
calls `captureStreamRestarted()` on every channel before the stream starts, which resets that
channel's `ChannelDSPCore`: filter history, NCO phase, demodulator, the meter's last block power and
the transmission in progress all go, and the capture forgets its band floor (`BandFloor.reset`) so
the first block of the new stream is read for a fresh one. The samples either side of the gap are not continuous, so filtering
the first blocks against pre-gap history, judging them against a floor measured on the old stream,
or reporting an open duration that spans the dead air would all report signal that was never received.
A squelch that was open when the reset is applied gets a close record stamped with the last block the
channel saw, so the transmission ends on the wire instead of vanishing and the sub-audible detector
drops the phase history it had been building. The reset needs nothing in flight: the device is
stopped and the ring drained first. That drain is bounded, and if it expires while the DSP thread is
still running the resets are skipped and logged rather than run against a block mid-flight.

### Channelizer plan

Given capture rate `Fs` and mode:

- Stage 1: `D1 = max(1, floor(Fs / 240_000))`, `r1 = Fs / D1` (≥ 240 kHz). Complex NCO mix at
  `−offsetHz` (phase accumulator, oscillator block generated with `vvsincosf`) then FIR low-pass +
  decimate (`vDSP_zrdesamp`, polyphase-efficient: only kept outputs are computed). Cutoff:
  `min(bw/2 + 5 kHz, 0.4·r1)` for narrow modes; `bw/2` for WFM (bw 200 k → 100 k < r1/2).
- Stage 2 (narrow modes only): `D2 = round(r1 / 48_000)`, `r2 = r1 / D2` (≈ 48 kHz). An anti-alias
  FIR (cutoff `0.45·r2`, transition `0.1·r2`, ~200 taps at `r1`) decimates to `r2`, then a
  non-decimating selectivity FIR at `r2` with cutoff `bw/2` (transition `≤ cutoff/2`, up to 2047
  taps) — that filter *is* the channel bandwidth, so a 500 Hz CW channel rejects a tone 1 kHz off
  by > 40 dB. Narrow-mode `bandwidthHz` above `0.9·r2` (43.2 kHz at 2.4 MSPS) is rejected with
  `INVALID_ARGUMENT` rather than silently clamped; wide channels use WFM. WFM demodulates at `r1`
  and decimates its audio by `D2` after the discriminator.
- The channel's `audioRate` is `r2` (≈ 48 kHz; exactly 48 000 at 2.4 MSPS). CoreAudio is told the
  true rate; AVAudioEngine converts to the device rate.
- FIR design: windowed sinc (Blackman), taps chosen from the transition width
  (`taps ≈ 4·rate/transition`, odd, capped at 1023 for the decimating stages and 2047 for the
  selectivity filter at `r2`). Filter history of `taps−1` samples is kept across blocks so
  decimation phase is continuous.
- SSB/CW: the NCO offset is shifted by `±bw/2` so the wanted sideband is centred at DC for the
  stage-2 low-pass, then the demodulator mixes back by `∓bw/2` (CW: to a 700 Hz BFO) and takes the
  real part.

### Demodulators (all vDSP-backed on macOS; see `DSP/Kernels.swift`)

- **NFM**: quadrature discriminator `arg(x[n]·conj(x[n−1]))` (`vDSP_zvmul` conjugate + `vvatan2f`),
  scaled so the channel's own full-scale deviation ≈ ±1.0 — `min(5 kHz, max(2.5 kHz, bw/5))`, so a
  12.5 kHz channel reads ±2.5 kHz and a 25 kHz one ±5 kHz, because a narrow-mode radio cannot send
  more than its channel carries and should be as loud on the trace and in the speaker as a wide one;
  a 300 Hz two-pole high-pass pushes CTCSS/PL tones under the voice (about 20 dB at 100 Hz, of which the make-up gain below returns some 6 dB), then 6 dB/octave de-emphasis above 300 Hz (τ ≈ 530 µs, matching transmitter pre-emphasis) with ×2 make-up gain, then a 1-pole LPF ≈ 4 kHz; output hard-limited
  to ±1 (unsquelched noise otherwise reaches ±2.4).
- **WFM**: same discriminator at `r1`, ±75 kHz deviation, 75 µs de-emphasis, FIR LPF 15 kHz +
  decimate by `D2`, output hard-limited to ±1. Mono in v0.
- **AM**: `|x|` (`vDSP_zvabs`), DC block (1-pole HPF ≈ 50 Hz), audio LPF ≈ 5 kHz, gain normalised
  by a slow envelope when `agc == .auto`.
- **USB/LSB/CW**: product detector as above, gain normalised by the same slow envelope of the
  channel IQ magnitude when `agc == .auto` (so a −30 dBFS SSB signal plays at the same level as AM).
- **rawIQ**: no demodulation; channel IQ is available to taps/stream sinks only (no audio).

`Demodulator.configure` allocates all scratch; `process` allocates nothing. Each demodulator keeps
one sample of history for the discriminator and IIR states in stored properties.

### The demod tap

`process` takes an optional second output, `rawOut`, and fills it with the detector's own stage
before any audio conditioning: the discriminator ahead of the 300 Hz high-pass for NFM (the very
samples the sub-audible tap reads, so a CTCSS tone is still on them) and, decimated to the audio
rate ahead of de-emphasis and the 15 kHz low-pass, for WFM (so the 19 kHz pilot survives); the
envelope with the carrier still in it as DC for AM; the product detector before AGC for USB, LSB
and CW; nothing for raw IQ. Both FM stages are scaled so full-scale deviation reads ±1.0 — the
channel's limit for NFM, 75 kHz for WFM — which makes the block's mean the tuning error in units of
full-scale deviation. The daemon reports that deviation in the audio descriptor's
`full_scale_deviation_hz` (0 for the amplitude modes), which is what a client multiplies by; no
client carries a full scale of its own. The callee sets
`rawOut.count`, because WFM decimates the tap through a filter of its own and handles its own
alignment; every buffer either needs is sized in `configure`, so a block nobody is tapping costs a
nil check.

`AudioSink` carries an `AudioTap`, and `ChannelDSPCore` keeps one sink table plus a cached
`hasDemodSink`, recomputed when the table is set: the conditioned block goes to `.audio` sinks, the
raw block to `.demod` sinks, and the demodulator is handed a raw buffer only while something asked
for one, so a channel nobody scopes pays a single branch per block. The squelch's zeroing is part
of what a listener hears, so it applies to `.audio` sinks alone; the demod tap keeps flowing through a
closed squelch, so a client can see what the transmitter sends between words.
Both taps stamp a block with the same `SampleTime` — the capture time the block started — but the
two taps are not sample-aligned. WFM's tap runs its
own decimator, which is reset alone when a tap attaches mid-stream, so from then on the two block
counts can differ by one, and the two filters have different group delay (about 0.3 ms) in any case.
That is acceptable for a scope; anything needing the two stages aligned to the sample needs a
daemon-side sink, not two subscriptions.

The squelch decision and the power and SNR telemetry still come from the channelized IQ, before
either tap; only the audio-level meter reads the conditioned block. A raw-IQ channel has no
detector, so attaching a `.demod` sink to one is `INVALID_ARGUMENT`, and so is a `TAP_DEMOD`
subscription over the bulk plane.

### The audio spectrum

A channel tap has a spectrum of its own, computed by `AudioSpectrumSink`: an `AudioSink` like any
other, so it rides the same sink table and the same tap rules, and a channel nobody is metering
does no work for it at all. It keeps a sliding window of `2 × bins` samples of whichever tap it
asked for, and whenever the window has advanced by `rate / rows_per_second` samples it Hann-windows
the newest window, runs it through the ladder's `FFTPlan` with a zero imaginary half, and emits the
first `bins` magnitudes in dB — 0 Hz to half the audio rate, DC first, not fft-shifted, because
half the row of a real signal is the mirror of the other half. The scale is `-20·log10(Σw/2)`,
where the half is the energy a real sine puts in its negative frequency, so a full-scale sine reads
about 0 dBFS at its own bin. Window and scratch are sized at subscribe: the write path copies,
transforms and calls the `SpectrumSink`, and allocates nothing.

A row rate faster than the window is long overlaps windows, a slower one leaves samples between
them unused, and either way the row is the newest window rather than a summary of the interval
it closed — which is what a meter wants, and the reason `accumulation` does not apply here.
`bins` rounds to a ladder size so every FFT reader's row layout holds, capped at 4096 because every
subscription on a tap runs its own transform, and rows are capped at 20 a second and default to 10
— a row is a whole transform, and a meter is read by eye. Over the bulk plane this is `kind = FFT`
with a `channel_id` source; the descriptor returns `center_hz = rate/4` and `span_hz = rate/2`,
`ROW_SNAPSHOT` with one look, and the tap it serves. A raw-IQ channel has no audio and refuses with
`INVALID_ARGUMENT`, as does an unknown tap, an unknown `accumulation`, or a channel with no audio
rate yet. Because the stream reads a channel tap, it ends exactly as a bulk audio stream does when
the audio rate under it can move. Each row is stamped with the index of the sample that completed
its window, so the rows one block yields carry different times and advance by exactly the hop;
a row stamped with its block's first sample would be the same instant as the row before it.

Two inaccuracies in the row are documented rather than corrected.
Bin 0 is DC, and the window puts a DC offset
there about 6 dB above a tone of the same amplitude, with no mirrored copy of it further up the
row — only the demod tap carries an offset worth naming (AM's carrier), and bin 0 sits below the
lowest band a meter draws, so nothing is subtracted for it. And a row is emitted from the window as
it stands when it comes due, so one that spans a retune straddles the two frequencies; at a couple
of tens of milliseconds the smear is over before the next row, and pausing the meter across a
retune would cost more than it buys.

### Squelch and meters

Per block the channel computes mean power of the post-filter IQ in dBFS (`10·log10(mean|x|²)`).
Squelch opens when power > threshold, closes when power < threshold − 2 dB (hysteresis). While
closed the channel writes zeros to sinks so audio timing stays continuous. Meter cadence: every
100 ms of samples, emit `.meter`; on state change emit `.squelch` with the exact block start time.
A retune closes an open squelch. An offset write, a capture centre move the channel follows, a new
width or mode all build a new `ChannelDSPCore`, and its squelch starts over; the transmission the
old core announced lives in the channel's `ChannelTransmission`, shared by every core the channel
builds, and the new core's first block ends it with a close record stamped with the old core's
last block and carrying its duration and peaks so far. That block then decides afresh, so a
signal at the new frequency opens a new transmission and a quiet one does not. A channel the
capture no longer covers has no core, and the DSP thread ends its transmission on the next block
(`ChannelTransmission.noCore`). Without that close, every client's log would keep the old
frequency's transmission running after a retune. Everything in `ChannelTransmission` belongs
to the capture's one DSP thread, which is also the telemetry queue's single producer. A channel
whose squelch is off reports no edges, before or after a retune, because it never announced one.
`snrDB` is the block's power over the band's floor at the channel's width: the capture's
`BandFloor` reads a 1024-bin row of its own four times a second on the DSP thread (one transform
and one selection per row; `CaptureDSPCore.processBlock` runs it before the channels so the first
meter has a floor), takes the median bin as the floor per bin and publishes it as a density,
dBFS per hertz, in one atomic; each channel adds `10·log10(bandwidth)` once per block. That is
the same number the Mac app's "over noise" and `ley tune`'s auto squelch compute from a 2048-bin
row (median bin plus `10·log10(bandwidth / bin width)`; the bin count cancels), so the meter and
the clients agree by construction. NaN until a row has been read, which is the first block of a
stream. The floor is the band's and not the channel's own running minimum, which on a carrier
that never stops is the carrier: a −12 dBFS signal would read 0 dB over noise. The squelch
never reads `snrDB`: it compares power to its threshold in dBFS. The FM demodulators keep a
`DiscriminatorInterval` (sum, count, high and low of the raw discriminator since the last meter,
folded in where the sub-audible tap reads, ahead of de-emphasis and the high-pass), and the meter
takes it: the DC times the hertz per unit is `freqErrorHz`, positive when the transmitter sits
above the channel (the discriminator is `arg(x[n]·conj(x[n−1]))` and the channelizer mixes the
offset down to zero), and the larger excursion from that DC is `deviationHz`. Both are NaN for
every other mode, and `freqErrorHz` is NaN while the squelch is closed, because noise has no
tuning error. WFM's interval is read at `r1` with 150 kHz per unit, since its discriminator puts
±75 kHz at ±0.5.

Telemetry records leave the DSP thread through `ChannelTelemetryQueue`, a fixed-capacity (64) ring
with per-slot seqlock versions. Policy is drop-oldest: a full ring evicts the oldest unread record
(the producer advances `head` by CAS and counts it in `dropped`) so a stalled drain always sees the
newest readings; the consumer re-checks the slot version and retries if the producer overwrote it
mid-copy. Push and pop are allocation-free and the ring itself is lock-free; the push's wake-up
poke is the one lock it takes ("Hot-path rules").

### Spectrum ladder

Sizes: 256, 512, 1024, 2048, 4096, 8192, 16384 (all ≤ one block). Per tick (max 30 Hz; tick rate
= highest subscriber rate) the ladder computes each *requested* size once from the most recent
block, Hann window, `vDSP_DFT_zop` on split complex, `|X|²` → dBFS with `10·log10(|X|²/(N·Σw)²)`
scaling so a full-scale tone reads ≈ 0 dBFS, fft-shifted so index 0 is `center − Fs/2`. Each
subscriber receives rows at ≤ its requested rate; `actualBins` is the nearest ladder size (rounded
up; capped to 16384), `actualRate` is `min(requested, 30)`.

## Devices

The two local USB libraries are runtime-loaded independently. `leylined` therefore builds and
starts with neither installed; the registry logs an unavailable backend once and continues with
the other local driver, `rtl_tcp`, and file playback. `LEYLINE_RTLSDR_LIBRARY` and
`LEYLINE_HACKRF_LIBRARY` can name an exact library path for tests or non-Homebrew installs. Loading
is once per process, so installing or replacing a library requires a daemon restart. The
`sdr-loader-test` gate exercises neither, each alone, and both with mock shared libraries.

### RTLSDRDevice (librtlsdr, libusb-backed — see docs/decisions/S3-usb-posture.md)

- Enumeration: `rtlsdr_get_device_count`, `rtlsdr_get_device_usb_strings` (no open needed). Tuner
  type and gain table need an open device: the registry opens each *unclaimed* device once at
  discovery, reads `rtlsdr_get_tuner_type` + `rtlsdr_get_tuner_gains`, closes, and caches on the
  `RTLSDRDevice`; later polls never re-open a successfully probed dongle. A dongle whose probe open
  fails is held by another program (rtl_tcp, SDR++, GQRX): the registry reports it `IN_USE` with
  feature `held_externally`, logs it once, and re-probes on a doubling backoff (2 s up to 60 s)
  rather than every poll, because each failed `rtlsdr_open` makes librtlsdr print its
  `usb_claim_interface` complaint to stderr. On macOS each failed open also asks the IORegistry
  who holds the interface (`USBHolder.lookup`: the `IOUserClientCreator` of an
  `AppleUSBHostInterfaceUserClient` under the device's `IOUSBHostInterface`; clients on the device
  itself are only listers, such as browsers) and publishes it as `held_by` and `held_by_pid`, which
  the `DEVICE_BUSY` message names too. Another process is preferred over the daemon's own pid; the
  own pid alone is a stale handle (libusb on darwin keeps the plugin of a claim that failed, and
  every later open fails with -1000), logged once as a warning: the radio stays `IN_USE` until the
  daemon restarts or the radio is replugged. A successful re-probe (or one of our own captures
  opening it) flips it back to `AVAILABLE` with the real tuner and gain table, and logs that the
  dongle "is available again". The poll cannot tell a dongle has been let go without trying to
  open it, so a capture often gets there first: `RTLSDRDevice.open` reads the tuner type and gain
  table from the handle it has just opened (`readTuner`, the table librtlsdr hard-codes when it
  gives none), and `markInUse` takes the descriptor from the device rather than keeping the
  listing's, publishes it as `changed` and returns it to the session store, so the capture's
  first gain write already sees the table. A manual level asked of a gain element with no table
  and no range (`GainElement.isKnown`) is refused `FAILED_PRECONDITION`, never clamped: the clamp
  into 0 to 0 dB set 0 dB whatever was asked (2026-11-03, an ADS-B job's 40 dB). The reverse also
  holds: when a capture's own `rtlsdr_open` fails with a libusb ACCESS/BUSY code (another program
  grabbed a dongle that had probed fine), `RTLSDRDevice.open` throws `DEVICE_BUSY` naming the other
  program and the session store calls `markHeldExternally`, so the dongle reads `IN_USE` and the
  backoff re-probe starts from there.
  `RTLSDRDevice.open` retries `rtlsdr_open` once after 50 ms when it failed on the claim, so a
  transient claim does not fail the capture; any other failure is not retried there (below).
- Descriptor: driver `"rtlsdr"`, model from USB product string, serial from USB serial (Nooelec
  dongles often ship `"00000001"` — stable IDs key on `(serial, usbLocation)` where
  `usbLocation` is the enumeration index-independent USB strings tuple; identical duplicates fall
  back to index order and are flagged in `features["serial_collision"]`). Tuning range by tuner
  (R820T/R828D: 24 MHz–1.766 GHz; E4000: 52–2200 MHz with the 1.1–1.25 GHz gap as two ranges;
  FC0012/13: 22–948 / 22–1100 MHz). Sample rates: `[250_000, 1_024_000, 1_536_000, 1_800_000,
  1_920_000, 2_048_000, 2_400_000, 2_560_000, 2_880_000, 3_200_000]`. Native format `.cu8`,
  advertised on the wire as `CS8`. Gain element `"TUNER"` with `validDB` from the tuner gain table
  (tenths of dB → dB), `supportsAuto = true` (`rtlsdr_set_tuner_gain_mode(0)`). Features:
  `bias_tee` (flag, settable), `direct_sampling` (integer 0/1/2), `ppm_correction` (integer),
  `tuner` (text), `rtl_agc` (flag).
- Streaming: `rtlsdr_reset_buffer` then `rtlsdr_read_async(cb, ctx, 32, 32768)` on a dedicated
  thread; `stopStreaming` waits for the thread's `started` handshake, calls `rtlsdr_cancel_async`
  until it takes (it is a no-op before the thread reaches `rtlsdr_read_async`) and joins with a
  bounded wait — never unbounded, and on a `BlockingWork` thread, since the whole sequence can take
  about 4 s; a `rtlsdr_read_async` failure clears `streaming`, is exposed as
  `streamError`, and reports `.disconnected` through the state-change hook so the capture detaches
  like a physical unplug. The callback context is an
  `Unmanaged` pointer to the device; the callback must not touch Swift concurrency.
- Retune and gain changes are applied directly while streaming (librtlsdr supports this).
  `setSampleRate` refuses with `DEVICE_BUSY` while a stream is live (or while a detached USB thread
  is still recorded): the caller stops the stream, sets the rate and starts again, and that restart
  is what re-anchors the capture timeline.
- Hot-plug: the registry polls enumeration every 1 s while idle (cheap USB descriptor reads) and
  publishes `arrived`/`removed`. IOKit arrival notifications are a later refinement.
  `leylined --no-hardware` never starts the poll: the daemon hosts only what is attached to it
  (file devices, rtl_tcp), for a run that must see nothing but its test radios, such as an eval's.
- **A radio that stops answering** is left alone until it is replugged (2026-11-09: a dongle in a
  front port failed its descriptor reads, dropped off the bus, came back as "Generic RTL2832U OEM"
  with no serial and timed out its register writes, while the daemon re-opened it every 2 to 60 s
  and a keyboard on the same internal hub stopped). The reset is librtlsdr's: `rtlsdr_open`
  claims the interface, makes a dummy register write, and calls `libusb_reset_device` ("Resetting
  device...") when that write fails. Every `rtlsdr_open` reaches it: the registry's probe in
  `RTLSDRDevice.enumerate`, and a capture's open, which used to try twice. So the daemon's own
  opens are what is bounded. `DefaultDeviceRegistry.noteFailure` counts, per device, failures to
  answer since the last successful open: a probe open that fails with anything but a claim code
  (-3 and -6 stay the `IN_USE` re-check above), USB strings that read empty
  (`RTLSDRProbe.descriptorsUnreadable`: no product or no serial), a capture's open or rebind that
  fails `DEVICE_IO` (a -7 timeout in the open's register writes lands here), and a stream that dies
  under its capture while the dongle stays listed (`rtlsdr_read_async` returning on its own, -4 or
  -5). A failed probe open goes on the 2 to 60 s backoff. The third makes the device
  `NOT_ANSWERING` (`markNotAnswering`, logged once at warning) with `state_detail` "<model> is
  not answering: unplug it and plug it back in, ideally into a port on the back of the Mac" ("…:
  check the rtl_tcp server, then detach it and attach it again" for rtl_tcp). From then the
  probe gate never opens it, `createCapture` refuses it `DEVICE_IO` with that sentence before
  opening anything, the planner passes over it with the same words, its captures are detached as
  for an unplug, and letting go of a capture leaves the state alone. Only a re-enumeration ends
  it: a poll that does not list it removes the entry, and the next one that does is a new arrival
  with a clean count. A successful open (probe or capture, `markInUse`) resets the count.
  Strings that read empty never key a new identity while a known dongle is missing from the pass:
  the probe is matched to the known entry at its index (or the only one missing), which stays
  listed and is counted against, so a failing dongle no longer leaves and comes back as a
  nameless radio. A probe that matches nobody is listed under what it gave and never opened. While
  one of our captures streams from the dongle the descriptor reads do not count; its stream does
  (below). A stream that dies with the dongle still listed marks the entry `awaitingRevive`: after
  the backoff the poll gives it a fresh `RTLSDRDevice` and publishes `arrived`, the session
  rebinds the capture onto it (a failed rebind counts and asks for another revive), and the engine
  closes the device object it is rebound away from, so a dead handle is never kept. A device that
  never leaves the USB tree and stops delivering (2026-11-09, 16:15: `PLL not locked`, libusb -4
  on register writes, the dongle still at its address) sends no hot-plug event at all; the
  capture's stall check below is what notices it.

### HackRFDevice (libhackrf, libusb-backed)

- Enumeration: `hackrf_device_list` supplies stable serials. The registry briefly opens an
  unclaimed radio once to read its board id, which distinguishes HackRF Pro from the USB-compatible
  HackRF One, then caches the probe. Claimed devices are listed without opening; another program's
  claim is reported as `IN_USE` and retried with the same 2–60 s backoff as RTL-SDR.
- Descriptor: driver `"hackrf"`; HackRF Pro advertises its 100 kHz–6 GHz operating range and other
  boards the common 1 MHz–6 GHz range. The discrete rates Leyline offers are 2, 2.4, 4, 8, 10,
  12.5, 16 and 20 MSPS. Native format is `.cs8`, libhackrf's backwards-compatible interleaved
  signed 8-bit I/Q mode. Gains are three manual elements: `LNA` (0–40 dB, 8 dB step), `VGA`
  (0–62 dB, 2 dB step), and `AMP` (off or approximately 11 dB). HackRF has no RX AGC and opens
  at the conservative `hackrf_transfer` defaults of LNA 8 dB, VGA 20 dB and AMP off.
- Open applies the cached sample rate, frequency and all three gain stages before exposing the
  handle. `hackrf_start_rx` owns the transfer thread and calls the allocation-free Swift callback;
  `hackrf_stop_rx` joins it before the borrowed callback state is cleared. Retune and gain changes
  are live; sample-rate changes refuse while streaming so the capture can stop, change, restart and
  publish the new anchor.
- libhackrf's legacy queue is four 262144-byte transfers, or 524288 complex samples. That bound is
  `inFlightSamples`, so scan settling discards samples the driver requested before a retune.
- This is receive support only. HackRF hardware is half-duplex and advertises `tx_capable`, but a
  future transmit implementation composes the separate transmit protocol; `RadioDevice` stays RX.
  HackRF Pro's extended-precision and half-precision modes are also later work; the basic path is
  the compatibility mode documented by Great Scott Gadgets.

### FilePlaybackDevice

Reads the IQ file format in `docs/reference/iq-files.md` (`<name>.cf32` + `<name>.json`). Descriptor: driver
`"file"`, model = file name, serial = path hash, one tuning range `[center, center]`, one sample rate,
native `.cf32`, no gain elements, features `loop`, `duration_s`, `path`. Streaming is paced to real
time by default (sleep per block); `realtime: false` (tests, `leyline` internal only) delivers as fast
as the consumer drains. At EOF: loop if configured, else stop delivering and mark the device
`disconnected` (the capture goes `detached`, exactly like an unplug).

### RTLTCPDevice (remote dongle over rtl_tcp)

A dongle served by osmocom's `rtl_tcp` on another machine, presented as a virtual device. Clients
attach one with `Control.AttachDevice{rtl_tcp{host, port}}` (see "Remembered devices"); a foreground
run can also name endpoints with `leylined --rtltcp host:port` (repeatable; env `LEYLINE_RTLTCP`,
comma-separated). Both paths go through `DeviceRegistry.attachVirtualDevice`, which identifies a hosted
virtual device by driver and address alone — an endpoint hosted before it responds cannot report
its tuner, and the model string must not make it appear as a second radio.
A server that cannot be reached
at startup is hosted `DISCONNECTED` for the reconnect poll to pick up, never fatal.

This is a supported backend, not a contingency (`docs/decisions/D2-licensing.md` requires this,
because it is the fallback if a proprietary daemon is ever required). Its
coverage: `RTLTCPTests` and `RemoteDeviceTests` against `TestSupport`'s fake server, and
`TestRemoteRadioAgainstRealDaemon` in the e2e, all part of `make check` on both CI hosts.

- Transport: BSD sockets (no Network framework, so it builds and tests on Linux). `open()` connects
  with a 5 s timeout, reads the 12-byte header (`"RTL0"`, u32be tuner type, u32be gain count), sends
  the initial sample rate (`0x02`) and frequency (`0x01`), then starts one reader `Thread`
  (`leyline.rtltcp.<host>:<port>`). Commands are 5-byte `opcode + u32be` frames, never acknowledged;
  they are written from the control plane under the device lock and never contend with the reader.
- Descriptor: driver `"rtltcp"`, model `rtl_tcp <host>:<port> (<tuner>)`, serial `<host>:<port>`
  (the registry identity), empty `usbLocation`. Tuning ranges by tuner code use `RTLSDRDevice`'s
  table; sample rates are `RTLSDRDevice.sampleRates`; native `.cu8`. Gain element `TUNER` carries
  librtlsdr's fixed table for the reported tuner (R820T/R828D 29 entries, E4000 14, FC0012 5,
  FC0013 23, FC2580 and unknown `{0}`); the header's gain count is only cross-checked against it
  (a mismatch is logged — the remote is not stock librtlsdr). Features: `tuner`, `remote` (read-only),
  `bias_tee` (`0x0e`), `direct_sampling` (`0x09`), `ppm_correction` (`0x05`), `rtl_agc` (`0x08`).
  `setGain`: auto → `0x03/0`; dB → snap to the table, `0x03/1` then `0x04` tenths.
- Streaming: the socket flows from the moment of connect (rtl_tcp serves one client and drops one
  that stops reading), so the reader always drains. It recv's straight into one preallocated
  32768-byte `SampleStorage` (exactly 16384 cu8 samples, partial reads accumulated) and, once per
  full block, snapshots `(streaming, deliver, captureID, generation)` under the lock and calls
  `deliver` with the lock released — or discards the block when not streaming. `startStreaming`
  only arms delivery and restarts the sample index at 0; `stopStreaming` disarms it, waits for any
  in-flight `deliver` call to return (the reader raises `inDeliver` in the same critical section
  as the snapshot; the device lock is an `NSCondition`), and the connection stays up. `open()`
  connects and reads the header with the lock released. No allocation and no Swift concurrency on
  the reader.
- Loss: a read that times out (5 s) or a peer close makes the exiting reader close the socket and
  clear the fd/thread slots itself (a concurrent `close()` keeps ownership of the socket and the
  reader only signals the join), then report `.disconnected` through the same state-change hook
  `FilePlaybackDevice` uses, so the registry publishes `changed` and the capture detaches. `close()`
  shuts the socket down and joins the reader without waiting for a read timeout; the join, and
  `stopStreaming`'s wait for a `deliver` in flight, run on a `BlockingWork` thread.
- Reconnect: `DefaultDeviceRegistry.poll()` gives every hosted `RTLTCPDevice` in `.disconnected` one
  `open()` attempt per poll (a detached task, so the 5 s connect timeout never blocks the actor; at
  most one attempt in flight per device). On success the entry is `.available` and `arrived` is
  published under the same id, which `SessionStore` handles like any device arrival: a capture left
  detached by the loss rebinds through `deviceRebound`. A failed attempt is retried on the next poll.
- Retune, gain and sample-rate changes are sent live; the sample index does not reset on a rate
  change.

## Daemon

### Client identity and ownership

gRPC has no connection identity, so clients declare one: every RPC carries metadata
`leyline-client-id` (a `cli_` ULID the client generates once per process), `leyline-client-kind`
(`cli` | `app` | `mcp` | `job`) and `leyline-client-label`. A server interceptor parses these into a
task-local `ClientContext.current`; missing metadata gets a fresh id per RPC and kind `"unknown"`.
Every event's `caused_by` is that context.

Presence: a client is *present* while it has at least one open streaming RPC (`WatchEvents`,
`Telemetry.Subscribe`, `Bulk.Stream`, `WriteParams`). Non-persistent channels (and their sinks) owned
by a client are torn down 5 s after its presence ends; clients that only make unary calls are
present for 5 s after each call. `ley tune` holds `WatchEvents` open for its lifetime, which is what
keeps its channel alive; `ley tune --persistent` creates a persistent channel and exits.

### SessionStore

One actor owns the tables: devices (mirrors the registry), captures (`CaptureEngine` per
`CaptureID`), channels, sinks, and the monotonically increasing event sequence. Every mutation goes
through it and emits exactly one event carrying the full new state of the changed object. Subscribers
(`WatchEvents`) get an `AsyncStream` with `bufferingNewest(256)`; a client that observes a `seq` gap
re-fetches `GetState`. The store also retains the last 256 events: `WatchEvents` with `since_seq`
(a `GetState` snapshot's `event_seq`) replays the retained events newer than it, scope-filtered and in
order, before the live subscription — on the actor, so the two cannot interleave — which is how
"GetState then WatchEvents" misses nothing. Go clients pass `leyline.ScopeSince(scope, state.EventSeq)`.

Activity: `last_interactive_write_ns` is updated by any capture/channel write whose client kind is not
`job`; `live_audio_sinks` counts attached system-audio sinks. This is the don't-disturb signal.

Claims (`SessionStore+Claims.swift`, `../design/claims.md`): each `CaptureEntry` keeps a ledger of
what every consumer needs from the capture's tuning, oldest first, and `captureProto` puts it on the
wire as `Capture.claims`, so `GetState` and every capture event carry it and a destroyed capture
takes its claims with it. `CapturePlanner` (below) places by it, a move marks what it displaces, and a job's
move is undone by it when the job lets go (below).
Every consumer makes its claim when it starts and releases it when it ends, cancel and failure
included, and each change publishes the capture:

| consumer | made by | kind, priority | need |
|---|---|---|---|
| a channel | `createChannel`, released in `destroyChannel` | CHANNEL, PERSON for an interactive owner and JOB for `job:<id>` | covers: the channel's absolute frequency and bandwidth, read from the channel on every publish |
| a recording of somebody's channel (`RecordConfig.channel_id`) | the record job, released when it ends | CHANNEL, JOB (IQ, JOB for a `RAW_IQ` recording) | the borrowed channel's span, read as a channel's is (the capture's centre when it started, for IQ) |
| an IQ reader (IQ decode, `ley record --iq`) | the allocator's `captureIQ` lease, released by the lease | IQ, JOB | at the rate it was handed: an IQ recording covers its frequency (`followsRetune`); a dedicated decoder is `centred` within 1 kHz of its frequency; any other IQ decoder is `centred` exactly on the centre it was handed, which its plugin's descriptor names |
| a capture's FFT, persistence or IQ bulk stream | `StreamRegistry.subscribe`, released on close (unsubscribe, reap, teardown) | SPECTRUM, VIEW | none; its arrival and release ride the next capture event, or one published `viewCoalesceNs` (1 s) later |
| a sweep or monitor | `claimSweep`, released after the lease has put the capture back | SWEEP, JOB | covers the range |
| a person's presence | `touchActivity` and a system-audio sink | LISTEN, PERSON | none |

The presence is one claim per capture per interactive client. A write starts its window
(`presenceWindowNs`, the 60 s don't-disturb window); a lapse task ends the claim when the window
has run out and the client has no channel and no live audio sink on the capture, and a channel
destroyed or a sink detached after the window ends it on the spot. Only a person has one:
`notePresence` ignores a job's write or sink. A claim's `state` is computed on
publish: DISPLACED when the capture no longer gives it what it needs (a channel `OUT_OF_CAPTURE`,
a frequency outside the span, an off-centre capture or the wrong rate), SATISFIED otherwise.

Every capture event carries `Capture.tuning_generation` (`CaptureSnapshot.tuningGeneration`:
every retune, rate change, loss and rebind), and the first event that sees the centre or rate
changed records the move (`CaptureEntry.lastMove`): who made it is the mover named by
`willMove` before the engine was touched (a person's write, the allocator's retune or restore,
a sweep's lease), else the event's writer, else the daemon. A claim that goes DISPLACED gets
`displaced_by` (the last mover) and `displaced_since_ns`; a later move updates the mover and keeps
the time; satisfied again, both clear. `whoMoved` says it for a job's DEGRADED detail, once the
latest move is published: "paused: the app tuned NESDR SMArt v5 to 146.520 MHz; resumes when
1090.000 MHz is back in the capture" (a decode on a channel or IQ), "paused since 14:05:10: …"
(a recording); until the move is published, and for a radio that went away, the detail says what
moved as before. A channel's audio streams ride on the
channel's claim, and `isSwept` (which `refuseIfSwept` and `createCapture` read) is "a SWEEP claim
is on the capture".

`CapturePlanner.plan(request, state)` (`CapturePlanner.swift`, `../design/claims.md`, "One
decision") answers every placement question from a `GetState` snapshot and the time, and changes
nothing. A request is a job's channel, a job's IQ reader (dedicated or not), a sweep, or a retune
of a capture by a person or a job; the answer is SHARE a capture, CREATE one on an idle radio,
RETUNE a capture (with the claims the new tuning leaves unsatisfied, a view or a presence never
among them), or DECLINE with the reason, the code and the blocking claims (every claim but a view
on the capture that stopped it). `walk` is the same decision as an ordered list: every candidate
the allocator would try and every one it passed over with why. `SessionCaptureAllocator` carries
out the walk, attempt by attempt, because carrying one out can fail (a radio that will not open, a
retune the tuner refuses, a dedicated capture that did not land centred); the decline names the
last reason met, a failed attempt's included, which keeps every reason as it was before the
planner. `Control.Plan` returns `plan`'s answer.

The order is the allocator's, and the don't-disturb test (`refusal`) reads what a job's retune
would displace (CL-3): a person's or another job's CHANNEL or IQ claim the new tuning leaves
unsatisfied declines it ("<who> is listening on <f>", "another job is reading this radio
(decode <name>)"), and so does a person at the controls (a live audio sink, a write in the last
60 s), whose presence takes the capture as it is; a claim the retune leaves satisfied, and a
view, never does. A sweep displaces every claim that needs the tuning. A radio a sweep holds is
DEVICE_BUSY for a channel or IQ request, `take_over` or not: "a scan is sweeping <model>; it is
free again when the scan ends" (or "a monitor"). "Cannot reach this frequency" is `NO_DEVICE`
however it arises ("<model> cannot tune <f>", "cannot tune to" for a dedicated decoder), and
"in use" is `DEVICE_BUSY`; a walk's decline gives the last reason it met with that reason's code.
A retune by a person is declined only by a sweep (`DEVICE_SWEEPING`), a tuning range or a rate
the radio lacks, and does not count the writer's own claims as displaced; a job's is declined by
the don't-disturb test unless it takes over. The clients' confirmations are CL-5.

Returning and sharing (`SessionStore+Returns.swift`, CL-4). When the allocator moves a capture
for a job (a channel's or an IQ reader's retune, `take_over` or not, and a sweep's lease), it
notes a `ReturnPoint` on the capture: the job's claim, and the centre, rate and gains it found
(gains only when the job set its own; a sweep's always) with the gains it left. When a claim is
released (`releaseClaim`, a channel destroyed), `claimReleased` first destroys a capture the
allocator made (`heldByClaims`) that no CHANNEL, IQ or SWEEP claim holds any more, whoever made
the claims: a view or a presence does not keep a radio open. Otherwise it walks the points newest
first; a point whose claim is still held waits, and one whose job has let go returns the capture
to its tuning, rate first, then centre, then the gains if they are still the ones the job left:

1. If a person has moved the capture since the point was noted, there is no point: a move
   recorded with a person as the mover (`notePersonMove`) clears every point, so nothing returns
   over their head.
2. If the last move was the point's own job's (or a return), it goes back unless that displaces
   a claim satisfied now: a claim made on the new tuning keeps it.
3. If anybody else moved it since (another job, the daemon), it goes back only when every claim
   left is satisfied there.

A point that cannot return yet stays and is tried again at the next release on the capture, so a
capture another job joined goes back when that job lets go too; one that returns takes every
newer point with it. Each "stays" is logged with the claims in the way. A point is noted only if
no person moved the capture between the job reading where it found it and noting it (the
capture's `personMoves` count), so a person's move during a job's allocation leaves no return.
The return is published as a write is, attributed to the job that moved the capture: displaced
claims come back SATISFIED with `displaced_by` cleared, a channel is back in capture, a job
leaves DEGRADED and an IQ recording opens a new part. A sweep's claim stays on the ledger until
its return is done, so no write lands in between. This replaces the channel lease's
`restoreCenterHz`, the sweep lease's restore and the decode job's gain restore (DA-12).

A return is carried out under the capture's `settling` flag, and a person's tuning or gain write
waits for it (`awaitReturn`) and lands after it, so no step of a return overwrites a person's
move. Before each step (rate, then centre) the ledger is read again: a claim made since the
return was decided that the return would displace stops it. A stopped return, and one the radio
refuses (an unplugged device, a tuning error), puts the capture back where the return found it as
far as the radio lets it, logs why, and keeps its points for the next release; the capture is
never left half way. Gains unwind newest point first while each job's are still the ones it left,
so two stacked jobs that each set a gain give back the gain the first found in either order, and
a gain somebody else wrote since stays; when a newer job that set a gain still holds its claim,
it keeps its gain, and the unwound gains wait for its release in a point of its own.

A destroyed capture is marked `closing` for the awaits of its teardown: it takes no claim
(`addClaim`, `claimSweep`) or channel, a snapshot leaves it out so the planner makes a new capture
on its device, `createCapture` waits for it to go, and an IQ lease is handed over only with its
claim made, so no lease keeps a stopped engine. An allocation whose walk met a capture that began
closing after its snapshot walks once more.

### A capture whose stream stops

The decode jobs' stall rule (`StreamStall`, below) applied at the capture
(`SessionStore+Stalls.swift`). A task looks at every capture once a second: a capture that is
attached, not closing, whose tuning has not changed and whose `CaptureStats.blocksReceived` has not
moved for 5 s is published `CAPTURE_STALLED` with `state_detail` "no samples from <model> for 5 s"
(the seconds fixed when it was first reported, so the event goes out once). The first block back
publishes `CAPTURE_ACTIVE` again. Its claims ride the same capture event, so every holder sees it,
and a decode job on it goes `DEGRADED` with the same words from its own rule. After 30 s stalled
the device is closed and opened again once (`DefaultCaptureEngine.reopenDevice`, which keeps the
capture ID and the sample index, as a rebind does). A reopen that throws leaves the capture
detached and the device `NOT_ANSWERING`; a reopen that opens but still delivers nothing for
another 30 s makes it `NOT_ANSWERING` too, which detaches the capture. A block arriving gives the
stall its reopen back. `Daemon.Config.captureStallAfter` and `captureReopenAfter` shorten both
for tests.

### Control service

- `CreateCapture`: one capture per device (`DEVICE_BUSY` otherwise). Validates centre/rate against the
  descriptor. `sample_rate == 0` → device default (2.4 MSPS for RTL-SDR, file rate for playback).
- `CreateChannel`: validates `|offset| + bw/2 ≤ Fs/2` (`OFFSET_OUT_OF_CAPTURE`). `bandwidth_hz == 0` →
  mode default. Owner = calling client.
- `AttachSink`: `system_audio` → `CoreAudioSink` (`PLATFORM_UNSUPPORTED` off macOS); `stream` →
  the sink is the bulk-plane handle (clients use `Bulk.Subscribe` on the channel instead — v0
  returns `UNIMPLEMENTED` for attaching a stream sink directly); `file` → `UNIMPLEMENTED`, and
  stays so: a recording is a job's output (`Jobs.StartJob(RecordConfig)`, "Recording" below), because
  a sink attached to a channel dies with that channel's owner and leaves a file nothing indexes.
- `WriteParams`: `WriteCoalescer` keeps last value per `(target_id, param case)` and applies every
  20 ms. Rejections become `WriteRejected` events with the client tag. `gain` writes target the
  capture's device, and an empty `element` is the first the device lists (`common.proto`); the
  confirmed value comes back in the `Capture.gains` field of the capture event under that name.
  A `mode` write re-decides `subaudible_detect` (on for NFM, the only mode CTCSS is sent under,
  off otherwise), so a channel that started in another mode looks for a tone once it is NFM.
  `squelch_auto_db` is a level the writer measured from the noise floor: it is applied as
  `squelch_db` is (NaN is refused, since off is `squelch_db`'s), shares its coalescing key, and
  marks the channel `squelch_source` `SQUELCH_AUTO`; a `squelch_db` write marks it
  `SQUELCH_MANUAL`, and a squelch that is off has no source. The source lives on the session's
  channel entry, not in `ChannelConfig`, because the DSP never reads it; the record and decode
  jobs that measure a squelch themselves mark it `AUTO` when they publish the channel.
  On a channel that is `OUT_OF_CAPTURE` every non-offset write (`bandwidth_hz`, `mode`, `squelch_db`)
  is stored and used by the rebuild when the capture moves back over the channel — the channel stays
  `OUT_OF_CAPTURE` at its absolute frequency; only an `offset_hz` write is checked against the capture
  right away.
- `AttachDevice`: a `file` source is the `AttachFileDevice` path (ephemeral); an `rtl_tcp` source
  opens an `RTLTCPDevice` with the 5 s connect timeout and hosts it. `AttachFileDevice` and
  `DetachFileDevice` stay as sugar; `DetachFileDevice` only matches file devices, so any other
  device is `DEVICE_NOT_FOUND` there.
- `Plan`: `JobStore.plan` checks the request as `StartJob` checks it (an unknown decoder, a
  recording with no frequency and a malformed device id are the same RPC errors; a decode of a
  stored recording needs no radio and is `INVALID_ARGUMENT`), turns it into the `PlanRequest` the
  job would give the allocator, and returns `CapturePlanner.plan` against a fresh snapshot
  ("Claims" above). A recording of a channel is SHARE of that channel's capture. A `retune` is the
  caller's: PERSON for an interactive client, so it is declined only by a sweep, a centre outside
  the radio's range or a rate it lacks. Nothing is created, claimed or retuned, and the call is
  not an interactive write.
- `DetachDevice`: any device a client attached, file or remote radio, closed with its captures. A
  dongle plugged into this machine is `INVALID_ARGUMENT` ("unplug it"), rejected before anything is
  touched (`DeviceRegistry.isDetachableVirtualDevice`).
- Errors: `RPCError(code:message:)` with the `EngineError.code` string in the message and the
  proto `ErrorDetail` serialised into trailing metadata key `leyline-error-bin`.

### Remembered devices

Persistence follows intent (invariant 8): a file a client plays is gone with the daemon, a radio it
attached is part of the station. `AttachDevice{rtl_tcp}` writes `host`/`port` to `devices.json`
beside the socket (`{"rtl_tcp":[{"host":"pi.local","port":1234}]}`), rewritten on every change;
`DetachDevice` takes it out. At startup the daemon opens the `--rtltcp` endpoints and then the
remembered ones, deduplicated on `host:port`, so an endpoint named both ways is opened once. Attach
dedupes the same way before constructing anything: a second attach of a hosted endpoint returns the
existing descriptor, and a second attach of an endpoint whose connect is still in flight waits on
that one rather than opening a second socket. A server that cannot be reached by an attach is
`DEVICE_IO` naming the endpoint with nothing remembered — an endpoint that never connects is usually
a typo.
Detach and attach can overlap, so the order is fixed: detach drops the device from the session table
before it forgets the endpoint, and both attach paths re-check the table after their awaits and take
the line back out if it has gone. Whichever runs last, a detached radio stays detached.

The registry records how each hosted virtual device arrived. A radio named by `--rtltcp` is operator
configuration: `DetachDevice` refuses it with `INVALID_ARGUMENT` naming the flag, because the
daemon's command line would re-attach it at the next start. Attaching that endpoint
over the protocol makes it the client's — the descriptor comes back unchanged, the endpoint is
remembered, and from then on it persists and detaches like any other.

An endpoint that is unreachable at startup, remembered or flagged, is hosted anyway as a
`DISCONNECTED` device, so the registry's reconnect poll — which only retries devices it holds —
brings it in as soon as it responds; the log line says the daemon is waiting for it. One dead remote
never keeps the daemon from serving local dongles. An unreadable `devices.json` is read as an empty
list: losing the remembered remote endpoints is better than refusing to serve local dongles.

### Credentials and usage

Model calls run on the user's own provider key, and the daemon holds the keys so a kept job can use
one with no client attached and every client sees the same list (invariant 7). The contract can
write a key and never read one: `Credentials` returns a `Credential` with the provider, label, the
secret's last four characters (none for a secret of four or fewer) and the times, and no reply, event,
error or log line carries the secret. On macOS the secret is a login-keychain item `leylined`
creates (service `com.leysdr.leyline`, account the provider, readable after first unlock);
elsewhere it is `secrets/credentials.json` in the data directory, mode 0600, in a `secrets`
directory the daemon creates 0700 and sets back to 0700 if it finds it otherwise: the data
directory itself may already be 0755, made by the record store or the recordings (`SecretStore`,
`FileSecrets`, `KeychainSecrets`). What a listing shows is `ai.json` in the data directory, the
proto3 JSON of `AIState`, so a listing never opens the keychain (`CredentialStore`). The key file,
`ai.json`, a rewritten ledger and each kept conversation ("Assistant" below) are written to a temporary file created 0600 and renamed over the
old one, so each stays 0600 (`writePrivateFile(_:to:)`); a temporary key file a crash left is
removed the next time the key file is read. The data directory is `--data`, by default
`~/Library/Application Support/Leyline` on macOS and `$XDG_DATA_HOME/leyline` (or
`~/.local/share/leyline`) elsewhere. `--secrets file` (or `LEYLINE_SECRETS=file`, which the flag
overrides) keeps the keys in that file on macOS too, so a daemon that tests or the eval runner start
never writes to the login keychain; `--secrets keychain` names the keychain, and any other value of
the variable is the platform default (`SecretsKind`, `defaultSecretStore`). Before it listens the daemon logs
`AI keys in <path>`, or `AI keys in the login keychain`; every test harness and `daemonrun` read
that line and refuse a daemon that does not name a file under its own `--data`.

A keychain call that fails is logged with the Security framework's words and its `OSStatus`
(`KeychainSecrets`), and a read that fails reaches the caller as `CREDENTIAL_MISSING` in those
words, `cannot read the openai key from the keychain: User interaction is not allowed. (OSStatus
-25308); add it again with ley ai add openai`, rather than as "no openai key is set". The keychain
refuses a program its item's access list does not name with `errSecAuthFailed`,
`errSecInteractionNotAllowed`, `errSecInvalidOwnerEdit`, `errSecNoAccessForItem` or
`errSecUserCanceled`; a source build signed ad hoc is a new program after every relink, so when a
daemon in a build directory or in `make reload`'s copy gets one of those the remedy is `run make
reload, then add the key again` (`KeychainFailure`, [setup](setup.md), "The edit-build-try loop").

The daemon makes no model call. A check runs `ley worker check --provider P [--endpoint E]` with
`LEYLINE_SOCKET` set to the daemon's socket, writes the secret and a newline to its stdin and reads
one JSON line, `{"outcome": "accepted"|"rejected"|"unavailable", "message": "…"}`, within 30 s
(`WorkerProcess`). `ley` is `--ley` or `LEYLINE_LEY`, else the one beside `leylined`, else `PATH`
(`ProgramLocator`, the lookup a decoder's bare `executable` uses). No `ley`, no answer or an answer
that does not parse is an `UNAVAILABLE` outcome with the reason, never an RPC error. The answer's
message and the worker's stderr have the secret replaced before they are logged or stored, as
does the last stderr line of a decoder that refuses ("Decoders" below), in three forms: as it
stands, JSON-escaped and percent-encoded (`WorkerProcess.redacting(_:in:)`). A worker or plugin
that transforms the key any other way is not caught. `SetCredential` stores the
key and then checks it; `CheckCredential` checks the stored one. Both return the `Credential` with
the outcome in `last_check`, a rejected key included, and fail only with `CREDENTIAL_MISSING` when
there is no key to check, as `DeleteCredential` does when there is none to delete. Deleting a key
ends every live decode job whose manifest names that `credential_provider`, `FAILED` with
`CREDENTIAL_MISSING`, and a decode job whose provider's key was last checked `REJECTED` is refused
at start with `CREDENTIAL_REJECTED` in the provider's words. `SetFeatureModel` takes `assistant`
or `speech`; an empty provider and model clears the choice.

Which provider serves which feature, and the model a feature gets when nobody named one, is one
table (`ProviderDefaults`): `openai` serves the assistant with `gpt-5` and speech with `whisper-1`,
`anthropic` the assistant with `claude-sonnet-5-5`. The names are placeholders until the assistant evals
and the speech spike confirm them. `ley` and the fake daemon keep the same table in
`go/pkg/leyline/providers.go` and the app in its provider catalogue (`ProviderCatalog`), and Go's
`TestProviderTablesAgree` reads the two Swift sources as text and holds all three equal, so a
change to one is a change to the three. After `SetCredential`'s check, every feature the
provider serves and that has no provider chosen gets the table's model, and the `AIState` is
published again; a choice is never overwritten, and a key the provider rejected sets nothing. A
key whose check could not run does set them, since nothing else would once a later check
succeeds. A key with an endpoint sets nothing: the table's models are the provider's own, and a
gateway or a local server names its own. The reply is the `Credential` as before; `ley ai add` and the app see what was set in
the state. `SetFeatureModel` refuses with `INVALID_ARGUMENT` a provider that cannot serve the
feature, naming those that can: a provider serves a feature the table gives it, speech is also
served by the `credential_provider` of any installed `SEGMENTED` decoder (so a third-party speech
plugin's choice stands), and a provider the table does not list serves the assistant as an
OpenAI-compatible server, refused once its key is stored with no endpoint. A conversation started
with no assistant model chosen is `FAILED_PRECONDITION` naming the command to paste, built from
the keys there are: `ley ai use assistant openai` for the table's first provider with a key, `ley
ai use assistant <provider> <model>` for a server's key, else `ley ai add openai (or
anthropic)`.

The ledger is `<store>/usage.jsonl`: one `UsageReport` per line as proto3 JSON, appended as each
arrives with one `write(2)` (`Ledger`). That reaches the kernel, not the disk: a power cut can
lose the last reports, a daemon crash cannot. The append happens on the path of the record that
carried the usage, so a slow disk slows record delivery of a speech job. At start the file is folded into `UsageLine`s by provider, model, feature, scope
(the job or conversation) and UTC day, the day the providers' consoles count, and reports older
than 400 days are dropped and the file rewritten. A report names a job or a conversation or
neither (a key check has no scope), never both. A report arrives by `Usage.ReportUsage` from a
worker, or on a decode record (`DecodeRunner`, "Decoders" below); either way `UsageRecorder` adds
it, dates it by the daemon's clock on arrival (a reporter's `at_ns` is replaced, because the
reporter's clock does not carry `--wall-clock`), publishes the whole line and sets
`last_used_at_ns` on the provider's key to that time. `GetUsage` filters
by provider, feature, scope and the UTC day `since_ns` falls on, sorted by day then provider.

Every change to a key or a feature model publishes `Event.ai` with the whole `AIState`, so a deleted
key is a shorter list rather than a tombstone (invariant 6); every report publishes `Event.usage`
with the line it changed. `GetState` carries both. Two changes that race to the store are published
in the order they were made: each carries its store's version, and an older one is dropped
(`SessionStore.publishAI(from:by:)`, `publishUsage`).

### Assistant

A conversation with the assistant is daemon state the daemon keeps on disk (`ConversationStore`),
and the model runs in a worker the daemon spawns for it, as a key check does: the daemon makes no
model call and holds no provider SDK. `Assistant` (`AssistantService`) maps the RPCs onto the
store, and any client may watch, answer, end or delete any conversation, so one client carries
on a conversation another started, before a restart or after.

`StartConversation` takes the request's provider and model, else the `assistant` feature's; with
neither it is `FAILED_PRECONDITION` naming the command that chooses one ("Credentials and usage"). No key for the provider is `CREDENTIAL_MISSING`, and a key whose last check was `REJECTED`
is `CREDENTIAL_REJECTED` in the provider's words. An empty model is the worker's default for the
provider. The daemon then mints `conv_<ulid>` and runs `ley worker assistant --conversation <id>`
(`WorkerProcess.startAssistant`, the same `ley` lookup as a check) with the daemon's environment
plus `LEYLINE_SOCKET` and `LEYLINE_KEY_ON_STDIN=1`. Both directions of its stdio are
varint-delimited protobuf, framed as a decoder plugin's are (`AssistantWorker`). On stdin the
worker reads, in order: one `SetCredentialRequest` (provider, secret, endpoint), one
`WorkerEvent.start` (`WorkerStart`: the conversation id, provider, model, endpoint, the client's
view tools, the socket, the transcript path and `resume`), then `WorkerEvent`s until stdin
closes. Both are written before the
reply, into the pipe, so the worker may read them at its own pace; the key is never an argument
or a variable. On stdout it writes `WorkerMessage`s. Its tool calls and its `ReportUsage` go over
the socket like any client's, with the conversation id as the usage scope; the daemon reports no
usage for a conversation itself. A worker that cannot be found or started is
`PROVIDER_UNAVAILABLE` and leaves no conversation behind. The reply is the conversation `IDLE`.
Every write to the worker goes through a queue of its own, in order, so no RPC waits on a pipe;
a write the worker takes nothing of for 2 s fails that conversation alone, `INTERNAL` "the
assistant is not reading its input", and stops its worker.

The daemon derives the state from the turns the worker writes. A `Turn` replaces the turn with
its id, or is appended when the id is new; its role is set to the assistant's whatever the worker
wrote, and a turn that names a user turn's id is ignored with a warning. A turn marked `done`
makes the conversation `IDLE`; one whose last call is `AWAITING_APPROVAL` or `AWAITING_CLIENT`
makes it `WAITING` with that call copied into `pending`; any other makes it `THINKING`. A
`WorkerFailure` makes it `FAILED` with the worker's error (`INTERNAL` when the worker gives no
code). What the worker writes, turns and errors alike, has the key replaced as a check's answer
does: the text, each call's tool name, id, arguments, result and reason, and the error's code,
message and target.

The clients move it only by what they send. `SendMessage` is `FAILED_PRECONDITION` unless `IDLE`;
it adds the user turn `t<n>`, one past the highest `tN` so far, writes `UserMessage` with that id
and makes the conversation `THINKING`. The worker names its own turn; the fake worker and the
daemon's tests use `t<n+1>`. `ResolveAction` and `AnswerViewTool` are `FAILED_PRECONDITION`
unless the conversation is `WAITING` on that call and the call is of their kind (an approval, a
view tool); each writes `ActionResolved` or `ViewToolAnswer`, marks the call `RUNNING`
(approved), `REFUSED` (declined) or `DONE` with the client's answer until the worker's next turn
says otherwise, and makes the conversation `THINKING`. `StopTurn` writes `WorkerStop`, which the
worker answers by marking the turn done, and waits up to 2 s for that. Then, whether the worker
answered or not, the daemon closes the turn: it is marked done, a call still `AWAITING_APPROVAL`
or `AWAITING_CLIENT` becomes `REFUSED`, one still `RUNNING` becomes `DONE` with `is_error` and
the result "stopped", and the conversation is `IDLE`. It closes only the turn it stopped (the
assistant's newest, or `t<n+1>` when the worker had not written one yet), and only while that turn
is still the newest, so a message sent in the meantime keeps its own turn; a later `Turn` from the
worker for the closed turn is ignored. On an `IDLE` conversation `StopTurn` changes nothing, and on
an ended or failed one it is `FAILED_PRECONDITION`.

`SetApprovalMode` is allowed in every state but `ENDED` and `FAILED`, where it is
`FAILED_PRECONDITION`. It sets `mode` (anything but `AUTO` is stored as `ASK`), which is saved with
the conversation and goes into every later `WorkerStart`, and writes `WorkerEvent.set_mode` to a
running worker. The daemon holds no policy, but on a `WAITING` conversation set to `AUTO` with a
question pending (not a view tool) it marks that call `RUNNING`, clears `pending` and makes the
conversation `THINKING` itself, as `ResolveAction` does, before the worker's next write; the worker
approves the call once and its next turn says how it ended. `ResolveAction`'s `scope` must be one
of the pending call's `offers` (unset is `ONCE`; a call with no offers accepts `ONCE`), or it is
`INVALID_ARGUMENT` and the question stays open.

Every change bumps the conversation's own `seq` and goes out whole (invariant 6): to each
`WatchConversation` stream, then as `Event.conversation`. The event is version-guarded like
`Event.ai`: a state no newer than the one last published for that conversation is dropped
(`SessionStore.publishConversation`). `WatchConversation` first catches the client up from
`since_seq`: 0 sends the current state alone, the current `seq` sends nothing, and any other
sends every version after it from the last 64 the daemon keeps per conversation; a `since_seq`
older than those, or newer than the conversation, sends the current state. The stream then goes
live and ends after it delivers `ENDED` or `FAILED`, or at the daemon's shutdown.
`ListConversations` is every conversation the daemon keeps, the one started last first;
`GetState.conversations` is the same list.

A conversation is kept (invariant 8: the user started it and comes back to it). Each one is a
directory `<data>/conversations/<id>/`, created 0700 (and set back to 0700 if found otherwise, as
`secrets` is), holding two files. `conversation.json` is the `Conversation` as proto3 JSON,
written through `writePrivateFile` (0600, a temporary file and a rename) whenever a turn is done, a
call is asked, answered or changes state, a turn or the pending action is added or cleared, or the
state changes: whenever the conversation differs from the last one written other than in its
`seq`, its last-turn time and the text of a turn still being written (`ConversationStore.milestones`),
so a text delta writes nothing and a crash mid-turn loses that turn's latest text. The shutdown
writes each one whose `seq` moved past the file's, so the next daemon's `seq` is never behind what
a client saw. `transcript.jsonl` is the worker's model transcript, which the worker appends to and
the daemon only names and removes (`docs/dev/assistant.md`, "The transcript"). Neither holds the
key: the turns are redacted as above before they are kept, and the worker redacts its lines.

At start, before the listener opens, `load()` reads every `conv_*` directory: each conversation
comes back with its `seq` and no worker, and one whose file is missing, cannot be parsed (a write
a crash cut short cannot leave one, since the file is replaced by a rename, but a disk fault or a
hand edit can) or names another id, is logged and left on disk unlisted. Such a directory is not
counted against the retention below and stays until it is removed by hand. One the last daemon left `THINKING` or `WAITING` is closed: its
last turn, the assistant's, is marked done with "(the daemon restarted during this turn)" after its
text, a call still waiting on someone is `REFUSED` and one still running is `DONE` as an error,
"stopped"; when the worker had not written its turn yet, a done assistant turn `t<n+1>` with the
note alone answers the user's. It is then `IDLE`, its `seq` bumped once, and written back. The
retention runs there too: of the conversations by last turn (their start when they have none),
the newest 100 are kept and none whose last turn is more than 90 days old
(`keptConversations`, `keptDays`); the rest are deleted with their directories. A new conversation
past 100 deletes the one used longest ago that has no worker. The replay history is in memory
only, so a loaded conversation replays nothing older than its load and a `since_seq` from before
it gets the current state.

A conversation's worker comes and goes with use. `SendMessage` to an `IDLE` conversation with no
worker (loaded at start, or whose worker was stopped) first starts one, with the key as it stands
now and `WorkerStart.resume` set, so the worker loads its transcript before the model's first call;
it fails as `StartConversation` does (no key, a rejected one, no `ley`), and then the conversation
is as it was. After 30 minutes `IDLE` (a sweep every 30 s; `ConversationStore.Timing` takes both
and the clock, for tests) the worker is stopped and the conversation stays `IDLE`, with no new
`seq`: nothing a client sees has changed. A worker that exits between turns leaves the
conversation the same way. A worker that exits while `THINKING` or `WAITING` fails its own
conversation, `INTERNAL` "the assistant stopped unexpectedly (status N)", and no other; a worker the
store stopped itself (by an end, a failure, the sweep or the shutdown) is no longer the
conversation's when it exits, and its exit and anything it still writes change nothing.

A conversation ends (`ENDED`) only when a client calls `EndConversation`; `FAILED` is as above.
Ending closes the worker's stdin, gives it 2 s to exit, then sends `SIGTERM` and, a second later,
`SIGKILL`; `EndConversation` replies once the worker has gone. An ended or failed conversation
stays listed and on disk, without a replay history. `DeleteConversation` ends a conversation still
going, so its watchers and the event plane see it `ENDED`, then forgets it and removes its
directory; nothing is published for the deletion itself, so a deleted conversation simply stops
being listed (`GetState`, `ListConversations`), and a mirror holds it until its next snapshot. The
daemon's shutdown stops every worker and ends every `WatchConversation` stream straight after the
listener stops, and leaves each conversation as it stands; one stopped mid-turn is closed by the
next daemon's load. An unknown `conversation_id` (never known, deleted, or past the retention) is
`INVALID_ARGUMENT` to every RPC. The worker's stderr is logged a line at a time under
`leyline.assistant.<conversation id>` with the key replaced; the store's own lines are
`leyline.assistant`.

### Automations

An automation (`automation.proto`) is a rule the daemon keeps and carries out itself, with nobody
connected: a `when`, a `then` and two limits. `AutomationStore` holds them and `Automations`
(`AutomationsService`) maps the four RPCs onto it. A `when` is a `Schedule`, or something on the
radio (a carrier, a decoded record, a job); a `then` is a wake, listen, record, note and notify
(`docs/plans/automation.md`, AU-2 and AU-3). The store keeps the clock and the wakes;
`AutomationRuntime` ("The radio side" below) watches the radio and carries out the actions that
need it.

`CreateAutomation` checks everything before it keeps anything, `INVALID_ARGUMENT` unless said: a
name of 1 to 100 characters; a schedule that is `once_at_ns` in the future and before the expiry,
`every_ms` of at least 60000 and shorter than the automation lasts, or `daily_at_minute` under
1440; a carrier range with max above min, no wider than the fastest rate of the radios here can
watch in one capture (0.35 of it, with the monitor's words; with no radio here nothing is
refused and the automation waits), a `min_snr_db` of 0 or more and no `RAW_IQ` mode; a record
`when` naming a job or a protocol, not both; a job `when` naming a job or a kind (`scan`,
`decode`, `record`, `monitor`), not both; at least one action and each kind at most once, a wake
whose note is at most 4000 characters, listen and record only on a carrier `when` whose edge is
not `DOWN`, a note whose name passes `NoteStore.validName` and whose template is at most 1000
characters, a notify that is `macos_notification` or an http(s) webhook; a `conversation_id` the
daemon keeps, required with a wake and optional otherwise, `FAILED_PRECONDITION` when it has ended
or failed or already holds 8 active automations; `lasts_ms` at most 7 days. `lasts_ms` 0 is 24 hours and `max_firings`
0 is 100. An automation is `auto_<ulid>`, `ACTIVE`, with `next_fire_at_ns` set: `once_at_ns`, the
creation plus `every_ms`, or the next such local minute (`Calendar.nextDate`, so a daylight-saving
change keeps the wall-clock time). `CancelAutomation` ends one `CANCELLED` (`ended.by` is the
client) and drops a wake that waits; an ended one is returned as it is. An unknown id is
`INVALID_ARGUMENT`.

A tick, once a second (`AutomationStore.Timing`, which a test gives its own clock and no tick, then
calls `tick()`), does four things in order. An `ACTIVE` automation at or past `expires_at_ns` ends
`COMPLETED`, `EXPIRED`, without firing. One whose `next_fire_at_ns` has come fires: `firings` and
`last_fired_at_ns` move, each wake action folds an `AutomationEvent` ("the schedule fired (every
1 h)") into `pending_wake`, and the next time is worked out; a once schedule then ends `COMPLETED`,
`ONCE`, and one at `max_firings` ends `COMPLETED`, `MAX_FIRINGS`. A firing more than a minute after
it was due says it was late (the daemon was not running), and an `every_ms` schedule then steps to
its first multiple still ahead, so a daemon that was down fires once rather than once for each it
missed. Then each conversation with a wake that waits is offered the oldest one, before the
firings are written and published, so a wake left waiting says why as soon as it can be read.
Ended automations older than 7 days are dropped. Times are `WallClock.nowNs`, so `--wall-clock`
shifts them as it shifts everything else the daemon dates. A radio `when` has no
`next_fire_at_ns`; it fires as it happens (`radioFired`), and the tick only expires it.

A firing, the clock's or the radio's, goes the same way (`carryOut`): counted (a `BOTH` trigger's
down edge is not), the actions other than the wake carried out by the runtime in order, what each
did appended to the event's text ("carrier up at 146.400 MHz (ch18, GMRS), peak 32 dB SNR:
listening on 146.400 MHz on a channel of its own, recording job_…, noted in gmrs-log.md"), the
event folded into the wake, the same words in `last_result.summary` with the first action's error
in `last_result.error`, and the automation ended if that was its last firing. A note or a notify
on a schedule works too; listen and record need a carrier.

A wake is `ConversationStore.wake` (`ConversationStore+Wake.swift`): `send` as the daemon, with
the user turn's `origin` (`SCHEDULE_WAKE` for a schedule, `RADIO_WAKE` for a carrier, a record or
a job, which the worker treats as received text) and
`automation_id` set, and `UserMessage` carrying both and `no_view_tools`, since the app may be
closed and a view call nobody answers would wait for ever. A message `send` has accepted holds the
conversation from that instant (`accepting`), while its worker starts and before it reads
THINKING, so neither a wake nor a second message gets in ahead of it. Only an `IDLE` conversation
takes one:
`THINKING` and `WAITING` (a question in a woken turn included) leave it in `pending_wake`, `ENDED`
or `FAILED` or a deleted conversation cancel the automation (`CONVERSATION_GONE`), and a wake the
conversation store refuses for another reason (no key, no `ley`) is dropped with its error in
`last_result`. A waiting wake keeps the newest 20 events and counts the rest in `dropped`; it
outlives the automation reaching a limit, so what the last firings caught still arrives, but not a
cancel. One wake goes in at a time for each conversation, and the rest wait for that turn to end.
The conversation store's events reach the automation store through `ConversationHearing`
(`Server.swift`), each on a task of its own: an idle conversation is offered its waiting wakes at
once rather than at the next tick, and an ended or deleted one cancels its automations.

The text of a woken turn is one block:

```
<wake automation="auto_01J…" name="hourly GMRS summary">
The daemon started this turn, not the user: your automation "hourly GMRS summary" fired.
Your note: summarise what monitor caught and append it to gmrs-log.md
What happened (2 events, oldest first):
- 2026-11-29 14:00:00 -08:00 the schedule fired (every 1 h)
- 2026-11-29 15:00:00 -08:00 the schedule fired (every 1 h)
It also did: nothing else; waking you is its only action.
Firing 2 of at most 100; it expires 2026-11-30 13:00:00 -08:00 and fires next 2026-11-29 16:00:00 -08:00.
</wake>
```

with a line `- N earlier events not listed` first when some were folded away, and `<wake` or
`</wake` inside the name, the note or an event written with a space so they cannot close the block.
An automation with actions besides the wake says "It also does, each time: listen, record, note
gmrs-log.md; what each did is after its event." in place of "It also did: nothing else".

#### The radio side

`AutomationRuntime` arms every active automation whose `when` is on the radio: at create, and at
start for those `load()` read back, so a carrier automation holds its range again after a
restart. The store disarms one when it ends (the commit of any automation not `ACTIVE`), which
cancels its monitor and its recordings and destroys the channel it kept of its own. At shutdown
the watching stops and the jobs are left to `JobStore.cancelAll`, so a recording ends as a
restart. Everything the runtime starts acts as the automation (`identity`: kind `job`, id the
automation's, label its name), so none of it is a person at the controls (`isInteractive`), no
client's departure ends it, and `describe` names it "the automation \"…\"".

- **A carrier `when`** holds a monitor on its range: a `MONITOR` job owned by the automation
  (`JobStore.startHeldMonitor`, `JobStore+HeldMonitor.swift`), whose detections go on the
  telemetry plane as any monitor's do and to the runtime's `CarrierFold`. The fold expires on a
  250 ms tick; each up edge, and each down edge the trigger's `edge` asks for, is a firing. A
  `ley monitor` keeps each carrier's strongest reading and counts its `looks_possible` from the
  start of the watch, which is what its log reports; a held monitor has no end, so it forgets a
  carrier it has not detected for the trigger's `hang_ms` and counts `looks_possible` from the
  row that first saw it (`MonitorFold`, `MonitorRunner.swift`). Each detection it publishes then
  carries the SNR, centre and look counts of one transmission, not of everything heard on that
  frequency since the automation began.
- **A record `when`** subscribes to `RecordHub` (all, one job or one protocol, live only) and
  fires on each record `matches` its predicate.
- **A job `when`** reads the event plane and fires once for each job and state it names (the
  terminal states when it names none).

`CarrierFold` (`CarrierFold.swift`) is `ley monitor`'s fold run as the detections arrive. A
detection joins the nearest carrier within scan's merge tolerance (`max(5 kHz, the narrower width
/ 2)`), which keeps the strongest reading's centre and width, its peak SNR and the largest look
counts. A carrier goes up the first time its peak SNR has reached `min_snr_db` (8 dB by default),
it has been seen for `min_hold_ms`, and it is not the skirt of a carrier 25 dB stronger within
`max(that carrier's width, 30 kHz)`; one centred in an excluded range never goes up but still owns
its skirt. It goes down `hang_ms` (2 s) after its last detection and is forgotten, so the next
detection there is a new carrier with an up edge of its own: one firing per carrier per up edge.
`ley monitor` tests the skirt once over the whole watch, so a weak carrier that came up before the
strong one beside it was already up here and is hidden there; otherwise the two agree, which
`CarrierFoldTests` and `TestMonitorFoldMatchesTheRecordedSequences` check against the same
recorded detection sequences (`fixtures/detections/`, recorded from a daemon playing `scan_band`
and `band_keyed`). `Automation.radio.carriers` are the carriers up now; `AutomationEvent.carrier`
is the one that fired, with ON AIR as `on_air` and the plan channel the trigger named.

A held monitor yields the radio. A `ley monitor` is exclusive for the seconds it runs, as a sweep
is; an automation lasts hours, so `SessionCaptureAllocator.allocateWatch` holds the range by an
`IQ` claim of `JOB` priority that covers it. It shares a capture whose analysable window already
holds the range, either side of the DC hole, as it is. Next it shares one with somebody's channel
on it by moving it (below); otherwise it takes the sweep's walk (an idle radio, opened at its
fastest rate with the gain pinned, or a capture nobody is using, with a return point) and tunes it
10% of the span below the range, as `ley monitor` does, unless the radio's centre already makes
the range watchable, where it stays (a file radio, which cannot move, is watched where it plays).
A decline gives the move's reason when one was weighed, since it says why the person's capture
would not do.

Sharing by moving (`CapturePlanner.shareWatch`, `CapturePlanner+Watch.swift`;
`SessionCaptureAllocator.moveToShare`). A person's tune centres the capture on their channel, so
a range around that channel, GMRS channel 18 inside `gmrs-462`, is never watchable as the capture
is. When the channels on the capture and the range fit one capture, the allocator moves it: the
centre nearest where it is that puts the range on one side of it, off the DC hole
(`SweepPlan.guardFraction`) and inside the analysed edge, and keeps every channel within
`SweepPlan.edgeFraction` of the rate of it, on a 1 kHz grid inside the radio's tuning range; at the
capture's own rate first, then each faster rate the radio lists (never above 2.4 MSPS on an RTL-SDR
or an rtl_tcp radio, which drop samples there). The move is the job's writes (`applyWrite`, rate
first), so it is an ordinary in-capture retune: the channels keep their absolute frequencies as
offset channels, their audio streams go on (a rate change re-plans them and ends their bulk audio
streams, as any rate write does), the capture's tuning generation moves, and a return point notes
where it was, so it goes back when the automation lets go (CL-4). `radio.detail` says it:
"watching 462.538 MHz to 462.738 MHz on HackRF One, sharing the radio with the app's channel on
462.625 MHz; moved the radio's centre to 462.417 MHz to fit both" ("and its rate to 16.0 MSPS" when
it moved). It does not move, and the automation waits with the reason, for a sweep ("a scan is
sweeping …"), a file radio ("<model> plays a recording made at <f> and cannot move, and a watch
there cannot see <range>"), a recording on the capture, audio or IQ, which a move would glitch ("a
recording is running on this radio (job_…), and moving the radio's centre to fit <range> beside it
would glitch it"), another IQ reader ("another job is reading this radio (decode ism), and moving
the radio's centre would move the band it reads"), and channels too far from the range ("a
terminal is listening on 146.520 MHz, and 462.550 MHz to 462.725 MHz and 146.520 MHz do not fit
in one capture of NESDR SMArt v5 at up to 2.4 MSPS"). A decoder on a channel of its own moves
with the capture, as a person's channel does. When: at the watch's first placement, at create or
when the daemon arms it again at start, at once, since making the automation is the person's own
ask, so a write of theirs in the last minute does not hold it back; and later whenever the watch
waits or has been displaced, every 5 s, once nobody has tuned the radio for a minute ("both fit
once the radio's centre moves to …, which it does once nobody has tuned the radio for a minute"),
so a person who tunes somewhere both still fit shares again after the minute. A live audio sink
does not stop a move, as it stops a job's retune: the move keeps the person's channel in the
capture, which is what they asked to share. A person who tunes within the capture's span moves no
capture and nothing happens; one who tunes away moves it, and the watch follows if the range is
still watchable, else pauses as below. Other jobs
cannot move it without `take_over`, a decoder or recording in span shares it, and a person's
tune, which only a sweep refuses, displaces it. The monitor polls its capture twice a second;
when it has moved, the job goes `DEGRADED`, "paused: a terminal tuned NESDR SMArt v5 to 150.000
MHz; goes back to 146.000 MHz once nobody is using the radio", keeps its claim, and every 5 s
asks `CapturePlanner.plan` for a job's retune back: while a person is at the controls (a channel
the move would displace, a live audio sink, a write in the last minute) the plan declines and the
detail adds why; once it allows, the monitor tunes back, says so in the log and goes on. A
capture moved somewhere that still holds the range is followed rather than moved back. A capture
destroyed under it, a radio that cannot be had ("waiting for a radio: …; tries again every 5 s")
or a tune that fails is allocated again on the same schedule. `Automation.radio` carries all of
it: `HOLDING` or `WAITING` with the detail and since when, the monitor job, the capture, the
carriers up, the channel listen tuned and the recordings running, published with the automation
on every change.

The actions:

- **listen** tunes a channel on the monitor's capture to the carrier, at the plan channel's
  frequency when the trigger names one within 6 kHz, in the trigger's mode (NFM when unset). The
  owner is whoever started the automation's conversation (`Conversation.started_by`), else the
  client that made it; the owner's channel on that capture, the first by id, is moved by an
  offset and mode write as the automation. When the owner has none there, the automation keeps a
  persistent channel of its own with a system audio sink (silent under `--no-audio`), moved by
  later firings and destroyed when the automation ends. `FIRST_HOLDS` (the default) leaves the
  channel on the carrier it is on while that carrier is up, and when it goes down moves it to the
  strongest one still up; `STRONGEST` moves it to a stronger carrier as it comes up.
- **record** starts a squelch-gated record job (`RecordConfig`, auto squelch, the trigger's mode
  and device) on the carrier's frequency, which shares the monitor's capture, and cancels it
  `hang_ms` (500 ms) after the carrier's down edge; one that heard nothing is discarded as any
  is. An automation runs at most 3 recordings at once (`maxRecordings`): a carrier beyond that is
  not recorded and the firing says so. When a recording's job ends (looked for every 250 ms, on a
  task of its own so a cancel of the automation does not stop it) and its recording is on disk, it
  goes on the automation's `recording_ids` as `ley://recordings/<job_id>`, newest last, the newest
  200 kept (`AutomationStore.maxRecordingIDs`), and stays there after the job is trimmed, a restart
  and the automation's end; one that heard nothing is gone before its job ends and is never listed.
  The recordings a daemon was making when it went (`radio.record_job_ids` in the file) are listed
  at the next start when the restart repair kept them. A recording deleted since stays listed;
  clients check it is there.
- **note** appends one line to the note (`NoteStore.append`) from its template (`{time} {event}`
  when empty), each `{field}` filled from the event and anything else left as written: `time`
  (local, HH:mm:ss), `date`, `automation` (the name), `event` (the event's words), and for a
  carrier `frequency` ("146.400 MHz"), `mhz` ("146.4000"), `band`, `channel`, `snr` ("32 dB"),
  `held` ("2.0 s"), `on_air` ("94%"), `edge` (up or down); `record` and `job` for a record, `job`
  and `state` for a job; a field the event lacks is `-`. A newline in the result is a space.
- **notify** goes through `Notifier`: the event as proto3 JSON to the webhook, or a macOS
  notification titled "Leyline: <name>" with the event's words, detached so a slow webhook never
  holds the firing. Never a shell hook.

The mode, the band's name and the plan channels are on the trigger (`CarrierTrigger.mode`,
`band`, `channels`) because the daemon keeps no band plan: `ley automations create` fills them
from `ley`'s when the request leaves them out. The runtime's lines are
`leyline.automations.radio`.

Every change writes `<store>/automations.json` whole (a `ListAutomationsResponse` as proto3 JSON,
through `writePrivateFile`) and goes out as `Event.automation`, version-guarded as
`Event.conversation` is (`SessionStore.publishAutomation`); `GetState.automations` and
`ListAutomations` are every automation kept, the one made last first. At start, after the
conversations, `load()` reads the file back whole, waiting wakes included, and drops ended ones
older than 7 days; a file that cannot be read is logged and left, and the daemon starts with
none. The store's lines are `leyline.automations`.

### Error codes

Every stable code a daemon puts in `ErrorDetail.code`, and the gRPC status it is served with. This
table is the contract: `ProtoMapping.statusCode(for:)` and `leyline.GRPCCode` each follow it, a test
on each side holds its switch against these rows, and the same tests assert that the two registries —
`EngineError.Code.all` and `leyline.DaemonCodes` — are the same set. A consumer that reads the status
rather than the trailer (a retry interceptor, a mesh policy, a client in a fourth language) then gets
the same result from `leylined` and from the fake daemon. `FAILED_PRECONDITION` is deliberate where
`RESOURCE_EXHAUSTED` would read as natural: the latter is retriable under default gRPC retry policies,
and neither a radio someone else is using nor a provider account at its limit may be retried blind.

| Code | gRPC status | Raised when |
| --- | --- | --- |
| `DEVICE_NOT_FOUND` | `NOT_FOUND` | no device with that id |
| `DEVICE_BUSY` | `FAILED_PRECONDITION` | the device already has a capture, or another program holds it |
| `DEVICE_SWEEPING` | `FAILED_PRECONDITION` | a scan job holds the device; it is free when the scan ends |
| `DEVICE_DETACHED` | `UNAVAILABLE` | the dongle went away and may come back |
| `DEVICE_IO` | `UNAVAILABLE` | the driver failed a read or a control transfer |
| `NO_DEVICE` | `FAILED_PRECONDITION` | no radio here can serve the request (job allocation) |
| `FREQ_OUT_OF_RANGE` | `INVALID_ARGUMENT` | the frequency is outside every tuning range |
| `RATE_UNSUPPORTED` | `INVALID_ARGUMENT` | the sample rate is not one the device offers |
| `OFFSET_OUT_OF_CAPTURE` | `INVALID_ARGUMENT` | the channel does not fit inside the capture bandwidth |
| `BLIND_SPOT` | `INVALID_ARGUMENT` | the span lies inside the device's own DC guard (job allocation) |
| `GAIN_ELEMENT_UNKNOWN` | `INVALID_ARGUMENT` | no gain element by that name on this device |
| `CAPTURE_NOT_FOUND` | `NOT_FOUND` | no capture with that id |
| `CHANNEL_NOT_FOUND` | `NOT_FOUND` | no channel with that id |
| `SINK_NOT_FOUND` | `NOT_FOUND` | no sink with that id |
| `STREAM_NOT_FOUND` | `NOT_FOUND` | no bulk stream with that id |
| `JOB_NOT_FOUND` | `NOT_FOUND` | no job with that id, and no recording either: a recording's id is its job's, so `RESOURCE_NOT_FOUND` does not exist |
| `SCAN_NOT_FOUND` | `NOT_FOUND` | no scan result with that id (sixteen are kept) |
| `DECODER_NOT_FOUND` | `NOT_FOUND` | no installed decoder by that name (`ley decoders` lists them) |
| `DECODER_FAILED` | `FAILED_PRECONDITION` | the decoder's program could not be started: missing, not executable, or exited before reading its descriptor |
| `CREDENTIAL_MISSING` | `FAILED_PRECONDITION` | the feature or decoder needs a provider's key and none is set, or the store cannot give it up (the message then carries the store's words and status); the message names `ley ai add <provider>` |
| `CREDENTIAL_REJECTED` | `FAILED_PRECONDITION` | the provider refused the key itself |
| `PROVIDER_UNAVAILABLE` | `UNAVAILABLE` | the provider, or the worker that calls it, could not be reached |
| `PROVIDER_REFUSED` | `FAILED_PRECONDITION` | the provider refused a request for its own reason, such as a rate or spend limit; the message is the provider's |
| `MODE_UNSUPPORTED` | `UNIMPLEMENTED` | the demodulator is not built into this daemon |
| `UNIMPLEMENTED` | `UNIMPLEMENTED` | the RPC or option arrives in a later milestone |
| `PLATFORM_UNSUPPORTED` | `UNIMPLEMENTED` | the feature needs macOS frameworks |
| `FAILED_PRECONDITION` | `FAILED_PRECONDITION` | a precondition the caller can see and fix, where no code above fits |
| `INVALID_ARGUMENT` | `INVALID_ARGUMENT` | an argument the caller can fix, where no code above fits |
| `INTERNAL` | `INTERNAL` | a fault the caller did not cause and cannot act on |

`SOCKET_IN_USE` is daemon-local: `leylined` refuses to start when another one holds the socket's
lock or is listening on it, so no client ever receives it and it is not in the registries.

### Telemetry service

`Subscribe` merges the per-channel drains and capture activity into one stream with a monotonic
`seq`. Delivery is drop-oldest with visible gaps across all three telemetry buffers: the channel's
telemetry ring (64, `telemetryDropped`), the engine's per-subscriber fan-out buffer (256,
`ChannelTelemetrySubscription.dropped` — `AsyncStream.Continuation.yield` reports the discard), and
the service's merged buffer (64, a discarded item is folded into a counter along with the gap it
carried). Each drain diffs the ring and fan-out counters between records, the consumer diffs the
merged counter before every message, and `seq` advances by `lost + 1`, so every record lost anywhere
between the DSP thread and the wire shows up as a hole in `seq` (a gap accrued behind a filtered-out
type carries over to the next message sent). The RPC ends when the client cancels
(`withRPCCancellationHandler` finishes the merged stream — gRPC cancellation is not task
cancellation) or when the daemon shuts down and finishes the event stream.

`CaptureLevel` is the capture's raw level, and the clipping authority: the loudest FFT bin is a
proxy that reads near full scale on a strong steady carrier at auto gain when nothing is wrong.
`CaptureDSPCore.deliver` counts the rails on the native block before the ring (a block the ring
drops is one the converter still saw): `Kernels.countAtRails{CU8,CS8,CS16,CF32}` walk the block
once and return the complex samples with I or Q at a rail (a cu8 byte at 0 or 255, cs8 at −128
or 127, cs16 at the int16 extremes, a cf32 component at or beyond ±1) and the largest component
magnitude in full-scale units — samples, not components, so a sample with both at a rail is one
clipped sample and the fraction against `total_samples` is a fraction of time. `CaptureLevelMeter`
(`DSP/CaptureLevel.swift`) accumulates them in device-thread scalars and publishes one reading per
`sampleRate / 4` samples (the `BandFloor` cadence) through a seqlock of four atomics, so neither
side allocates or locks (invariant 4); a stream restart drops the interval in progress with the
floor. `TelemetryService` polls the meter every 100 ms per capture-scoped subscription and sends a
reading once, by generation, as `CaptureLevel{clipped_samples, total_samples, peak_dbfs}` with
`time` at the interval's end (invariant 5); a silent interval's `peak_dbfs` is floored at −200
like the meter's audio peak. It rides with `CaptureActivity` on capture and daemon scopes, never on
a channel scope. The clients take the fraction: `ley levels`' OVER and `ley tune`'s failure line
(`clippingFloor`, one in ten thousand) report clipping only when the count shows it,
and fall back to the loudest-bin rule only when no `CaptureLevel` arrives
(an older daemon). A record job is the one in-process reader besides the telemetry service:
`RecordRunner.followLevel` reads the same meter at the same 100 ms and hands each new generation to
`PartWriter`, whose `ClipLedger` charges each part its `clipped_ms` at the same one-in-ten-thousand
floor (`docs/design/recording.md`, "The part sidecar"). It is a seqlock read of four words, not a
reader on the DSP ring.

### Bulk service

`Subscribe` returns an authoritative `StreamDescriptor`. v0 rules: transport is always
`grpc` (SHM_RING requests are downgraded — the ring is a later milestone); `start` must be `live`
(`UNIMPLEMENTED` otherwise); policy defaults to `LATEST_WINS`, `GAP_MARKED` honoured by emitting `Gap`.
FFT: bins/rate via the ladder; bin format `DB_F32` (little-endian f32) or `DB_U8`
(`clamp(round((db + 120) · 2), 0, 255)`). An FFT whose source is a channel is that channel's audio
spectrum instead of the band's (see “The audio spectrum”), and is torn down with the audio streams
rather than with the ladder's. Audio: channel `audioRate`, `S16` or `F32` mono; a
requested `sample_rate` that is neither 0 nor the channel's rate is `INVALID_ARGUMENT` (no
resampling in v0, and the daemon never upgrades). Any write that re-plans a channel at a new audio
rate — a capture-rate write, a retune that brings the channel back into capture, a mode, bandwidth
or offset write — rebuilds that channel's system-audio sinks under their existing ids and ends its
bulk audio streams, both taps. A write that leaves the audio rate alone but moves what the
descriptor answered — a bandwidth write that rescales the NFM detector's `full_scale_deviation_hz`,
or a mode write — ends the bulk audio streams too (the system-audio sinks keep playing at the rate
they have), because a client converting to hertz with the old number would be wrong by the ratio
for as long as it stayed subscribed. A capture-rate write ends every bulk audio stream on the capture even
when no audio rate moved: audio frames scale their sample spans by the capture rate, and two capture
rates can plan to the same audio rate. Re-subscribe for a fresh descriptor. IQ: capture rate only,
`CF32` only (no resampling in v0). `Stream` writes frames until the client cancels; `Unsubscribe`
tears the subscription down; a subscription with no `Stream` reader for 10 s is reaped. A
capture-scoped FFT, persistence or IQ subscription holds a VIEW claim on its capture for the
subscribing client ("Claims" under SessionStore) until it closes, however it closes. A retune or a
capture-rate write does not end those streams: each of their frames carries `center_hz`,
`span_hz` and `tuning_generation` as the capture's core held them when the frame was made (a
persistence frame, its newest row's), so a client labels every row where it was taken; the
descriptor's `center_hz` and `span_hz` are the tuning at subscribe time. A channel's audio and
audio spectrum frames carry none.

### Jobs service and lease lifecycle

`StartJob(ScanConfig{once})` is implemented, and so are `StartJob(DecodeConfig)`
("Decoders" below), `StartJob(MonitorConfig)` and `StartJob(RecordConfig)` ("Recording" below); a
`watch` config and `GetTranscript` still return `UNIMPLEMENTED`. A scan job never touches a capture directly
(invariant 9): it asks `SessionCaptureAllocator` for a range, and the allocator either hands back a
`CaptureLease` or a declined result with a reason. Allocation prefers a device with no capture at all
over borrowing one that has one, because creating and destroying a capture affects no other
client. Borrowing an existing
capture is refused by the don't-disturb check unless the caller passed `take_over`.
`CapturePlanner.refusal` reads the claims the retune would displace, in this order: a CHANNEL
claim ("<who> is listening on <frequency>"), a person's presence while a live audio sink plays
("audio is playing from this radio"), an IQ claim ("another job is reading this radio (decode
<name>)", or "(record)"), and a person's presence with an interactive write in the last 60 s
("somebody was tuning this radio N s ago"); a claim the retune leaves satisfied and a VIEW claim
are never a reason. A leased capture carries the sweep's SWEEP claim, made and checked in one
step on the store (`claimSweep`), so two scans racing for one tuner cannot both take it, and
`refuseIfSwept` rejects interactive `WriteParams`/`CreateChannel` calls on it for as long as the
claim holds. The other two allocations skip a capture with a SWEEP claim. `SweepPlan.edgeFraction` widens a device's tuning range slightly
when deciding whether it can cover a request, which is how a `FilePlaybackDevice` — whose "range" is
the single frequency its fixture was recorded at — can still serve a sweep. Releasing the lease
releases the SWEEP claim: a capture the allocator made for the sweep is destroyed, and a borrowed
one goes back to the centre and gains the sweep found before the claim leaves the ledger
("Returning and sharing" under SessionStore).

### Decoders

A decoder is an out-of-process plugin the daemon spawns (`docs/design/decoders.md`, "Decisions").
Nothing about it runs on the DSP thread (invariant 4): the channel's existing `AudioFrameSource`
callback is the only hot-path code, and every byte that reaches a plugin is written by a task
draining its ring.

`DecoderRegistry` reads `manifest.json` — the proto3 JSON form of `DecoderManifest` — from every
directory on the search path and executes nothing, so a plugin whose binary is broken still lists
and a manifest that does not parse costs a log line. The search path is `--decoders` (repeatable),
then `LEYLINE_DECODERS` (colon-separated), then the platform default
(`~/Library/Application Support/Leyline/decoders` on macOS, `$XDG_DATA_HOME/leyline/decoders`
elsewhere), then `../Resources/decoders` relative to the `leylined` executable with symlinks
resolved (`decoderSearchPath`, `bundledDecodersPath`): an app bundle keeps code only in
`Contents/Helpers`, so its manifests sit in `Contents/Resources`. Names are unique and the first
directory wins. `executable` resolves against the plugin's directory, then `leylined`'s own
directory (`DecoderRegistry.programDirectories`, where the bundle keeps the decoder executables),
then `PATH`.

`PluginProcess` is one spawned child: stdin carries one varint-delimited `StreamDescriptor` then
varint-delimited `Frame`s (`AUDIO`, `F32`, mono, the channel's rate, `GAP_MARKED`, the tap the
manifest asked for), stdout carries varint-delimited `DecodeRecord`s, and stderr is prose logged
under `leyline.decoder.<name>`. The framing is protobuf's own delimited convention, coded by hand
because `BinaryDelimited` takes Foundation streams and a pipe file descriptor is not one. A plugin
whose manifest names `credential_provider` reads one varint-delimited `SetCredentialRequest`
(`provider`, `secret`, `endpoint`) before the `StreamDescriptor`, and is spawned with
`LEYLINE_KEY_ON_STDIN=1` in its environment exactly then (the variable is removed otherwise),
because the installed manifest may name a provider the binary's own does not
(`PluginProcess.environment`). The runner reads it from
`CredentialStore.pluginCredential` each time it spawns the plugin, restarts included, so a replaced
key reaches the next start; a key that cannot be read then ends the job `CREDENTIAL_MISSING` with
the store's words. The plugin's stderr is logged with the key replaced (`WorkerProcess.redacting`). When the user has
chosen a speech model on that provider (a `FeatureModel` for `speech` with a non-empty `model`),
`--model <model>` is appended to the manifest's `args` at every spawn (`pluginArguments`); that is
the only way the model reaches a plugin.
`stop()`
closes stdin, waits 2 s, then `SIGTERM`, then `SIGKILL`; a write to a dead pipe is an error return,
never a signal.

`JobStore.startDecode` looks the decoder up (`DECODER_NOT_FOUND`), refuses `SLOT_ALIGNED` with
`UNIMPLEMENTED`, refuses a manifest whose `credential_provider` has no key with
`CREDENTIAL_MISSING` (naming `ley ai add <provider>`) and one whose key the provider refused with
`CREDENTIAL_REJECTED`, and asks `SessionCaptureAllocator` for `AllocationRequest.channel`. That path takes
a capture that already covers the frequency on any device, else a device with no capture (creating
one centred `frequency − Fs/8`, so the channel sits clear of the tuner's DC spike and inside the
flat part of the passband), else a capture the don't-disturb test calls free (retuned), else it
declines with the reason a sweep would give unless `take_over`. The channel is persistent with
`required_hz` set and is owned by the job, not by the client. Releasing the `ChannelLease` destroys
the channel and its claim; a capture the allocator made goes when no claim holds it, and one the
job retuned goes back (CL-4, "Returning and sharing" under SessionStore).

A decode job's gain (`JobStore.decodeGains`) is `DecodeConfig.gains` (or `gain`) when it sends one,
else the recipe's `GAIN_FIXED` `gain_db` on the first stage, else none; `GAIN_AUTO` sets nothing
yet. It rides in the allocation request (`.channel` and `.captureIQ` both take `gains`), and the
allocator sets it only on a capture of step 2 or 3, the one it created or retuned, never on a
capture that already covered the frequency: that gain is its owner's. A retuned capture's gains
are read before they are set and put back by the return, with the centre and rate, while they
are still the ones the job set. The lease's `gainOutcome` tells
the job what happened: `leftAsFound` puts "gain left at the radio's 27 dB" after the count in the
running `status_detail` (`DecodeLiveness.note`); a refusal of a gain the config sent fails the job
with the device's code and "the gain asked for could not be set: …", as a recording's does; a
refusal of the recipe's is said in the detail, except on a radio with no gain stages (a file
radio), where there was nothing to set.

`DecodeRunner` then holds one drain task (ring to plugin, with a `Gap` on every frame that follows a
drop), one reader task (plugin to `RecordHub` and the store writer), a meter subscription and a
channel-state watch. The daemon stamps `record_id` (`rec_<ulid>`), `job_id`, `seq` (1-based and
contiguous per job), `channel_id` and `rssi_dbfs`/`snr_db` from the channel's latest meter; a
plugin's own values for those are overwritten. A plugin that exits is spawned again after 1 s,
doubling to 30 s, with the job in `DEGRADED` and `status_detail` saying so; the drain outlives the
restart, because `AudioFrameSource.poke` has one iterator and a second one would feed the new plugin
nothing. Exit status 75 (`EX_TEMPFAIL`, `DecodeRunner.refusedExitStatus`) is the plugin saying its
provider refused a request, with the provider's words as its last stderr line: a kept job waits it
out on the same backoff with `status_detail` "the provider refused: …", and any other job ends
`FAILED` with `PROVIDER_REFUSED`. Exit status 3 (`DecodeRunner.inputRefusedExitStatus`, the Go
SDK's `plugin.RefuseInput`) is the plugin saying it cannot decode the input its descriptor names,
with why as its last stderr line: a restart would read the same descriptor, so the job, kept or
not, live, IQ or stored, ends `FAILED` with `FAILED_PRECONDITION` and that line as its
`status_detail`, and the plugin is not spawned again. A record carrying `usage` goes to the ledger before the predicate
judges it, since a call the filter discards was still paid for, under feature `speech`, the job's
id, and the manifest's `credential_provider` when the plugin left the provider empty.
A channel that goes `OUT_OF_CAPTURE` degrades the job and comes back to `RUNNING` with the
capture, and only then: records still arrive after the move, so the record count's republish and a
plugin restart keep the job `DEGRADED` while the channel is away. `keep` jobs are not cancelled when their client goes; cancel stops the plugin, closes the
writer and releases the lease.

A live job, audio or IQ, also watches its capture's stream (`StreamStall`): when the count of
blocks the device has handed the capture (`CaptureStats.blocksReceived`) stays put for 5 s while
the capture is attached and its tuning has not changed, the job goes `DEGRADED` with "no samples
from <model> for 5 s", and the first block back returns it to `RUNNING`. Five seconds is fifteen
of the slowest blocks any radio here delivers (a file at 48 kS/s, 16384 samples every 341 ms; an
RTL-SDR at its lowest 250 kS/s hands over a transfer every 66 ms), and longer than the bounded stop
a rate change waits on. A rate change or retune restarts the count, and a detached capture is
reported as away instead. This is not "no records": a quiet band yields none and the job stays
`RUNNING` (DEC-16). The away detail outranks the stall's. The capture says the same
(`CAPTURE_STALLED`, "A capture whose stream stops" above), on the same 5 s. A recording (`RecordRunner`) does not
watch for this yet: a stalled stream leaves it `RUNNING` with its elapsed time standing still.

**IQ input.** A manifest with `input.signal = SIGNAL_IQ` asks for `AllocationRequest.captureIQ`
instead: a capture whose span covers the frequency on any device, else a device with no capture
(a capture created centred on the frequency, at the recipe's `sample_rate` or the device's
default), else a free capture retuned onto it, else the decline. With `needs_dedicated_capture`
the first step takes only a capture centred within 1 kHz of the frequency
(`SessionCaptureAllocator.centredToleranceHz`) at exactly the rate the job would open one at, and
the third step also sets the rate; a rate that lands under a retune that fails is set back, with
the centre, before the step moves on. A device that cannot be centred there is no candidate for
the second or third step, `take_over` or not: a file radio, whose only tuning is where its
recording was made, and a tuner whose range stops short of the frequency. After a created capture
opens and after a retune, the allocator reads where the capture actually is, and one that did not
land within 1 kHz at that rate is destroyed or put back as it was. Either way the decline is
"<model> cannot tune to 1090.000 MHz", with "(a file radio plays what it recorded)" for a file
device, as `NO_DEVICE` when that is the last reason and `DEVICE_BUSY` otherwise. Every `captureIQ` lease (an IQ decode job, an IQ recording) holds an IQ claim on the
capture until it is released, and the planner refuses a retune that would displace one
("another job is reading this radio (decode iqstat)", or "(record)"): an IQ decoder's claim is
the centre it was handed, so a dedicated decoder retunes a capture another decoder reads only
under `take_over`, while an IQ recording's is its frequency in span, so centring the capture on
that frequency displaces nothing and the recording goes on in a new part. A lease that retuned a capture puts the gain back on
release only when no other IQ claim is left on it. `IQDecodeRunner` taps the whole capture (`IQFrameTap` into a `FrameRing`), one capture
block of cf32 per frame. The descriptor names the capture's centre and rate as they were when
the job started, and the wire cannot change them mid-stream, so the runner reads the capture
every 100 ms and treats any departure from that tuning as the capture moving away: off the
frequency, recentred where it still covers it, at another rate, or detached. Once the move is
published the detail names who made it ("paused: the app tuned NESDR SMArt v5 to 146.520 MHz;
resumes when 1090.000 MHz is back in the capture", "…; resumes when the capture is back on
100.100 MHz"); until then it says what moved ("the capture moved away from 1090.000 MHz; waiting
for it to come back", "the capture moved from … to …"). The job
is `DEGRADED` with that detail, its frames are withheld, and the first frame the plugin gets after
the capture is back carries the `Gap`. A retune away and back between two reads leaves centre and
rate as they were, so the runner also compares `CaptureSnapshot.tuningGeneration`, which every
retune, rate change, loss and rebind bumps: a change while the tuning still matches withholds the
next frame, and the one after it carries the `Gap`; the job stays `RUNNING`. Respawning the plugin on the new tuning would lose its
decode state and, for a dedicated decoder, decode the off-centre band it said it cannot.

**Segmented input.** A manifest with `input.mode = SEGMENTED` (audio only; an IQ one is
`UNIMPLEMENTED`) is fed one over at a time. A segment starts `pre_roll_ms` before the squelch
opened and ends `hang_ms` after it closed, 500 ms each when the manifest leaves them 0, and a
squelch that reopens inside the hang continues the segment. Its first frame carries
`segment = SEGMENT_START` and audio, the frames after it carry no mark, and one last frame carries
`SEGMENT_END`, an empty payload and the `time` of the sample after the segment's last. Nothing is
written while the squelch is shut. On a channel, `Segmenter` (`Jobs/Segmenter.swift`) sits behind
the drain and follows the squelch the way `RecordRunner.followSquelch` does: squelch records and
meters arrive by the telemetry subscription, frames wait until the telemetry has been heard through
their end, and each frame is walked in sample order, so an edge or a hang that ends inside a frame
cuts it at its own sample. While the squelch is shut the audio goes into a pre-roll ring of
`pre_roll_ms`; a segment never reaches back before the last one ended, and the pre-roll goes out
in frames of at most 4096 samples, the first marked START, so the 2 s stall limit, which applies
to each frame, is never one slow read of a large frame. The first meter opens a
segment at once when the squelch was already open, and a meter that disagrees with the state is
the edge the follower missed. A frame left waiting 2 s behind the newest audio goes on without
its telemetry. A frame the pipe cannot take waits up to 0.5 s for room
(`DecodeRunner.segmentedWritePatience`), because the cut at `max_segment_ms` lets what it held go
at once, more than a pipe holds; one that still cannot go is dropped and reported on the next frame
that does, and the frames after it are not waited for until one goes through. On the wire a
segment exists only between a START the plugin took and its END: a START the pipe cannot take
skips the segment, an END it cannot take is owed before anything else, and a restarted plugin gets
nothing of a segment opened on the one before. A segmented job's own
channel gets the recorder's auto squelch when it has none, because a squelch that is off has no
edges; when no level can be measured, or the channel refuses it, the job runs `DEGRADED` with
"no level measured; squelch left as it was" (or the refusal) for its whole run. A channel the job
makes in a mode with no squelch gate (anything but NFM and AM, `RecordingSource.gatedModes`) gets
no auto squelch, so its meter says open throughout. A job on a borrowed channel
(`DecodeConfig.channel_id`) follows that channel's squelch as its owner set it, in any mode, adds
none, holds a JOB claim of kind CHANNEL beside the owner's, and ends COMPLETED, "channel ended",
when `followChannel` finds the channel gone.

With `max_segment_ms` set, every piece of an open segment passes through `held`, and the ones
that end before the lookback go out as they come; the lookback's audio waits. The lookback is
`Segmenter.lookbackMs`, a quarter of the limit and at most 5 s (`quietLookbackMs`): 2 s at the
speech manifest's 8 s, 5 s at any limit from 20 s up. A quarter keeps every piece but a
transmission's last at least three quarters of the limit long; a lookback that covered the whole
segment found the quiet of the pre-roll and cut slivers of a tenth of a second. When the
audio reaches the limit, `cut` finds the quietest 200 ms of what is held (`Segmenter.quietest`),
sends what lies before its middle and an END there, and opens the next segment on that sample with
the rest as its START, `continues` in `starts` so `emit` can set the record's FLAG field
`continues`. The START itself carries `Frame.continues` (`Piece.continues`, set for a START that
`cut` makes or a START owed since one), so the plugin knows before it decodes; the speech plugin
puts the previous piece's last words in its prompt then (`docs/design/ai.md`, "A segment has a
maximum length"). A squelch close or a hang that ends sends what is held first. Audio that never reached
the segmenter is a `Gap` on the next piece the plugin gets, whether a cut falls between them or
not. A hole is a frame flagged as following a drop, or one that starts more than two audio samples
after the last one ended: the ring counts a drop on the frame read after it, and the time the drop
took can show on a later frame. Inside a segment the plugin fills the gap with silence; on a START
it lies before the segment, and a segment whose first audio comes after a hole starts on that
audio, not on the cut. So from one piece to the next, the audio and the gaps the plugin was told of
cover the timeline. The stored path cuts the same way with `Segmenter.limit` and the same
lookback, reading it from the part's WAV (`RecordingSource.QuietFinder`), and its START frames
carry the span's `continues`; a part with no openings, or a recording in a mode
with no gate, is one span across the part, continuing the part before when that one was read whole
and ended where this one starts.

**The clips.** A live segmented job also records its channel as a gated audio recording under its
own id (`Jobs/LiveClips.swift`), so `ley://recordings/<job_id>` holds the audio of the overs whose
words `ley://records/<job_id>` holds. The recorder is `RecordRunner` itself, driven as a component
rather than through a record job: `JobStore.openClips` builds it on a `BorrowedChannelLease` over
the decode job's own `ChannelLease`, so the job makes one allocation and the channel carries two
sinks, the decoder's and the recorder's (invariant 9). Its gate is a record job's default, 500 ms
of pre-roll, a 500 ms hang and one part per transmission, with the sidecar's `squelch_opens` and the
manifest's `squelch_open_ms` as any gated recording has them. The recorder starts before the
decoder's sink is attached, so its first frame is never later than the segmenter's, and it stops
before the lease is released. Its status is not the job's: the job's state is the decoder's, and
a recorder that stops on its own (a full disk) is logged while the words go on without clips. The
job's `result_uris` lists `ley://recordings/<job_id>` while it runs, after `ley://records/<job_id>`
when it is kept.

A record from a live segmented job carries `clip_uri`, the part that holds its segment, and
`over`, the 1-based index of the segment's first opening in that part's `squelch_opens`: the
stored path's rule, so transcribing the clips later gives the same overs. The record's `time` finds
its segment, the newest that started at or before it or less than 1 ms after it
(`Segmenter.overTolerance`), so a plugin's rounding does not move a record into the over before.
The segment's first sample then finds the opening (`PartWriter.clip(forSegmentAt:)`): the first
interval in the recording that was still open at that sample. A segment reaches back a pre-roll
before its first opening and never before the previous segment ended, a hang after that segment's
last close, so every earlier interval had closed by then. The recorder's part boundaries (a 5 s
hang) and the segmenter's (500 ms) differ by design; `over` indexes openings, which both read from
the same squelch records. A record waits up to 2 s for a recorder that has not reached its opening
yet, and goes out with no clip and `over` 0 if it never does; it does not wait at all once the
recorder has stopped (by the job's stop or on its own, which its status reports) or when no part
is open and the last closed part ended after the segment's opening could have been
(`PartWriter.ClipLookup.never`). The writer keeps the intervals of the last 64 closed parts for
this. The clips hold every over the squelch opened on, including those a watch's predicate drops.

The clips are bounded: they may hold a tenth of the record store's cap
(`JobStore.clipsShareOfStoreCap`; `--store-cap`, 2 GiB by default, so about 200 MiB), and each
time a part closes past it the recording's own oldest parts are removed, files and sidecars, the
newest always kept (`PartWriter.trimToCap`). Parts are also cut at half that share in time, so
the part being written never holds more; a transmission across such a cut is listed in the part
it began in, as any `part_ms` cut does. A job that runs for weeks keeps its latest overs, and its
clips never push the user's other recordings out of the recordings store. A record whose part was
removed keeps a `clip_uri` that no longer resolves.

The clips persist only when the job is kept (invariant 8): an unkept job's recording is deleted
when the job ends, however it ends, a daemon shutdown included, after `RecordRunner.stop` has
returned, which waits for a teardown the recorder began on its own, so the directory is never
removed under a manifest write. Unkept clips carry `"keep": false` in `recording.json`, and a
daemon killed before it could remove them leaves an orphan that the next boot's repair deletes
instead of closing it as a restart. A kept job the daemon takes down
closes its recording with `ended_by = restart`; when `kept-jobs.json` brings the job back,
`RecordingStore.carryOn` opens the same recording again, clears `ended_by`, adds the new capture's
anchor beside the old, and numbers the new parts after the old ones. A kept job whose recording is
gone (the last run heard nothing, or retention took it) starts a new one under the same id. A
recording whose job is still running cannot be decoded (`FAILED_PRECONDITION`) or deleted, so
`ley transcribe <job_id>` reads the clips once the job has been cancelled.

**A stored recording.** `DecodeConfig.source_uri = ley://recordings/<id>` decodes an audio
recording instead of a radio (`Jobs/RecordingSource.swift`). `startDecode` reads the manifest and
plans the job there, so a missing recording is `JOB_NOT_FOUND` as `ResolveLocalPath` gives it, an
IQ recording for an audio decoder is `UNIMPLEMENTED` (there is no offline demodulator), an audio
recording for an IQ decoder is `INVALID_ARGUMENT`, both naming the decoder and what the recording
holds, a recording whose job is still running (no
`ended_by` yet) is `FAILED_PRECONDITION`, and a part URI or any URI that is not
`ley://recordings/<id>` is `INVALID_ARGUMENT`. The branch comes before the frequency check, since
a speech manifest names no frequency. It makes no
allocation, channel or lease, so a `--no-hardware` daemon runs it. Under `SEGMENTED` input each
part is cut by `Segmenter.cut` from its sidecar's `squelch_opens` with the live rule, clamped to the
part, so a recording decoded later yields the segments the live job would have sent; under any other
input each part goes whole, with a `Gap` for the time between parts. A capture sample is placed in
the WAV by the sidecar's two rates (the anchor's capture rate and the file's audio rate), and a
START is dated by its segment's exact first sample. `WAVReader` reads 4096 samples a frame and the
runner writes them patiently: a full pipe is waited out rather than dropped, since nothing here is
live and the plugin sets the pace. The fd lock covers one non-blocking write at a time, never the
wait for room, and the wait watches a closing flag, so a cancel or a daemon shutdown never queues
behind a plugin that has stopped reading; such a plugin gets 0.5 s after its input closes and is
then killed. When every part has gone the plugin's stdin is closed, its
records are read until it exits, and the job ends `COMPLETED`; a recording with no squelch
openings sends nothing and ends `COMPLETED` with no records. A plugin that has not exited 30 s plus
2 s per unanswered segment after its input closed (`DecodeRunner.sourceExitAllowance`) is stopped
and the job fails `DECODER_FAILED` naming the decoder. An item counts as done when a record for it
comes back (a segment's record arrives at its END, so the segment and every one before it are
done; a whole part only every one before it), so a plugin that dies is restarted at the first item
it has not answered: a segment it took but died on is sent again, and an item that legitimately
yields no record may be sent twice. Duplicates are preferred to losses. Restarts are bounded here,
unlike a live job's: a fourth exit in a row with the cursor where the previous start left it
(`DecodeRunner.maxFruitlessSourceExits`, 3; a refusal not counted) fails the job
`DECODER_FAILED` with "<decoder> exited 4 times without decoding ley://recordings/<id>; last status
<s>: <last stderr line>", the line with the key replaced. A part that cannot be read
fails the job. The descriptor is
`AUDIO`, `F32` mono at the recording's rate, centred on its frequency, with `stored` set. An IQ
recording read by an IQ decoder goes the same way, with an `IQ`, `CF32` descriptor at the
recording's rate and centre (`stored` set) and one capture block of cf32 a frame, as the live IQ
path frames it; its parts go whole, a file sample to a capture sample, with a `Gap` for the
samples between two parts, starting where the part before actually ended when its file holds less
than its manifest entry says, and are written as patiently. A part whose sidecar gives another
centre or rate than the manifest's is skipped, its time inside the gap, and the job's final detail
counts them ("2 parts at another tuning skipped"): the descriptor names one tuning for the stream.
`ley decode <decoder> --recording <id>` runs either kind, kept, and ends when the job does: it
follows the job's end on the event stream, reads the store back a page at a time (`until_ns`,
since the store has no cursor), and exits non-zero when a cancel fails. Records carry `clip_uri`
(`ley://recordings/<id>/<part>`) and `over` (the index in that part's `squelch_opens` of the
segment's first opening, 0 when not segmented), found by the record's `time` with the same 1 ms
tolerance as the live path; `channel_id` is empty and the levels are NaN. A kept
job's records are dated by the recording's own anchors. A kept source job the daemon restarts reads
the recording again from the start.

`RecordHub` is the live plane: drop-oldest, 256 deep, scoped to everything, one job or one protocol,
with the last 256 records per job replayed for `since_seq` — replay and live delivery both happen on
the actor, so a subscriber cannot see them interleaved. `RecordStore` is the kept plane: a kept job
writes `<store>/records/<job_id>.records` (varint-delimited records, flushed every 32 records or
second) beside `<job_id>.json` holding the config, the decoder's name and version, every
`CaptureAnchor` that was in force and the count. The anchor is the capture's own: one read while
the job was being allocated can be the placeholder at host time zero that a capture holds until
its first block, so the writer replaces it once the capture has its real one
(`RecordWriter.settleAnchor`, before each kept record until then). A query scans the sidecars, skips the files whose
protocol or wall-clock span cannot match, filters the rest in memory, sorts newest first and cuts at
`limit` (default 1000). There is no index, and there will be a SQLite one when a query is measured
to be slow, not before. Retention (`--store-cap`, default 2 GiB; `--store-age`, default 90 days)
runs at daemon start and whenever a kept job starts: age first, then the oldest until the store
fits.

### Recording

A recording is a job's output (`docs/design/recording.md`); `Control.AttachSink(file)` stays
`UNIMPLEMENTED`, because a sink attached to somebody's channel dies with that channel's owner and
leaves a file nothing indexes. `RecordRunner` is built like `DecodeRunner` and is the only runner
for both forms: the audio form borrows or leases a `ChannelLease` and reads it through the same
`AudioFrameSource` (a `CallbackSink` into a `FloatRing`) the bulk audio path uses, and the IQ form
takes a `CaptureIQLease` and an `IQFrameTap` into a `FrameRing` exactly as `IQDecodeRunner` does,
stamped by the capture's core with the tuning each block was made at. A block at a new tuning
generation closes the open part at its first sample, so two tunings never share one file: when
the capture still covers the recording's frequency at its rate the next part opens at that block
with the new centre (`PartWriter.retarget`), and when it does not the recording is DEGRADED and
writes nothing until a block arrives that does, the span between marked `out of capture` in
`coverage_gaps`.
Nothing new runs on the DSP thread: the drain task pops the ring and hands blocks to `PartWriter`,
which converts f32 to S16, accumulates peak and mean, and writes the files.

The channel form borrows: `BorrowedChannelLease.release()` does nothing, so recording what
somebody is listening to leaves their channel and their radio exactly as it found them, and the
runner polls `SessionStore.channelEngine` so that deleting the borrowed channel ends the job
`COMPLETED` rather than orphaning a sink. The frequency form takes a real lease from the
allocator, which is what hands the radio back when the job ends.

`RecordGateMachine` is the squelch gate and has no clock and no DSP: it is driven by the channel's
own squelch transitions (through `telemetrySubscription`, never a second reader on the DSP-side
ring) and by the drain's progress along the capture timeline, and it returns actions --
open a part at *this* sample, note an over, close the part at the close transition plus the hang,
end the job on quiet. Deciding at frame granularity sets the accuracy: a cut lands within one
capture block of the transition (16384 samples, 6.8 ms at 2.4 MSPS). Audio arriving while no part
is open goes into a pre-roll ring allocated once at start, so a part can begin before the squelch
did. The squelch record and the audio reach the runner by two tasks with no order between
them, so a gated recording holds each frame in `RecordRunner.waiting` until the telemetry has been
heard through the frame's last block, then applies the records before the frame's end, then the
frame: the edges meet the audio in sample order however far the telemetry falls behind
(docs/design/recording.md, "The squelch's records are applied in sample order"). The squelch follower only queues the machine's actions and the drain applies them between
frames, because an open applied from the follower leaves an await between opening a part and
writing its pre-roll, and a frame the drain writes there lands ahead of the pre-roll. A gated part is written through `HeldAudio`, a
delay line of two capture blocks plus a 5 ms ramp, allocated at start; a close
edge of the squelch's own (`RecordGateMachine.Action.silenceTail`) silences the held audio in the
two blocks before it, because the squelch closes up to one block plus 0.21 ms after the key-down
and the discriminator's output in between is full-scale noise. Each open edge of the squelch's own
(`fadeIn`, re-opens inside the hang included, never a seeded open) fades the held audio in from
the open sample over two capture blocks, because the open block holds floor noise up to the
key-up and the key-up's click, and on `nfm_keyed` that noise ran to 6 ms after the open
(docs/design/recording.md, "The squelch's edges"). Transition samples are unchanged, the part timer cuts on what has been written so
held audio carries over, and closing a part flushes it. The drain takes each frame as the
squelch's queued edges, then the frame's audio, then the hang and quiet timers, so a hang that ends
inside a frame closes the part on that frame's audio. `AudioFrameSource` dates a frame back from
the end of the newest block it has seen, so a frame spanning several blocks starts where its
first sample does. The first meter seeds the gate: a squelch already open when the recording starts sends no
transition (a broadcast carrier holds it open), so the part opens at the first frame, and a meter
that later disagrees with the gate is applied as the edge it missed (docs/design/recording.md, "The
gate"). A gated recording with no squelch on its channel, or one asking for NaN, measures one from
the channel's own meter and sits 10 dB above the band's floor at the channel's width (the meter's
power less its SNR), which is `ley tune`'s auto squelch done where the channel is; the channel's
own power is the fallback before the capture has a floor.

`duration_ms` is a count of capture samples: the drain cuts the frame or block that crosses it at
that sample and ends the job, so the part spans exactly the duration however far behind the drain
has fallen. The clock is only a backstop for a radio that stops delivering -- a file device at the
end of its file, a dongle unplugged -- which would otherwise leave a job that asked for five
minutes running for ever: once the duration has passed on the clock, the job ends when the drain
has not moved for 500 ms (`RecordRunner.deliveryStall`).

`PartWriter` owns one open file at a time: a WAV opens with placeholder lengths that are patched
from the file's own size on close, a cf32 is appended raw, and the part's sidecar and the manifest
are written when it closes. Closing a gated part also writes its `squelch_open_ms`: the sidecar's
`squelch_opens` intervals summed on the capture's timeline and turned into milliseconds once at the
anchor's rate, so the figure is the sidecar's sum and not a sum of rounded intervals. A
transmission that straddles a cut made by `part_ms` is listed in the first part with its close at
the cut, and is not listed in the next part, which opens with the squelch already open and no
entry for it. A stored decode therefore ends that over's segment at the first part's end and sends
nothing of its rest, where the live cut carried on through it. The manifest is rewritten atomically on every change, so a client
reading a running recording always sees a consistent file. `RecordingStore` is the directory
(`--recordings`, default beside the record store), its retention (`--recordings-cap`, default
20 GiB; `--recordings-age`, default 0) and the restart repair: at boot, any manifest with no
`ended_by` has its unlisted part files' headers patched from their lengths, those parts joined to
it, and `ended_by = restart` written. A recording is a bounded artefact and does not resume;
whoever wanted a longer one starts another. The one exception is a kept speech job's clips, which
go on with the job ("Decoders", "The clips"). Retention runs when a recording opens and when one
ends, and never removes a recording whose job is running.

**Playing one back.** `PlaybackEngine` (`Recording/PlaybackEngine.swift`) is the one place the
daemon reads a file for sound. `WAVReader` takes the mono 16-bit PCM `PartWriter` writes and
nothing else -- it walks the chunks rather than assuming the canonical layout, and a `data` chunk
whose length is still the placeholder is read to the end of the file, the same rule the restart
repair follows. A task reads 20 ms blocks, converts S16 to f32 and pushes them into the same
`CoreAudioSink` a channel's audio goes to, pacing against the start so jitter never accumulates;
the sink's ring is the buffer, so a late tick is absorbed without an audible gap. There is no DSP
thread in this path at all. `SessionStore` owns the table, publishes `Event.playback` and reaps a
departing client's playbacks beside its channels, which is what makes Ctrl-C in `ley play` stop
the sound. An IQ part is refused `INVALID_ARGUMENT` (those are tuned), and a host with no
AVFoundation returns `PLATFORM_UNSUPPORTED` exactly as `AttachSink(system_audio)` does.

`Resources` is implemented over these manifests plus the kept-decode store: `ListResources` returns
`RECORDING` and `RECORDS` from disk and `SCAN` from the jobs the daemon still remembers,
`GetResource` the same shapes by URI, and `ResolveLocalPath` the recording's directory
(`ley://recordings/<id>`) or one part's samples file (`ley://recordings/<id>/<part>`). Nothing is
streamed: a client on this machine opens the file (invariant 3).

`NOTE` comes from `Notes/NoteStore.swift`: the files of `<data>/notes`, each a `ley://notes/<name>`
that `ResolveLocalPath` turns into the file and `DeleteResource` removes. The `Notes` service only
appends (`AppendNote` opens the file `O_APPEND`, creating it 0600 in a 0700 folder) and reads one
back whole (`ReadNote`); nothing in the contract truncates a note. The folder is the store, as the
recordings directory is: a note deleted in Finder is gone, and a file whose name breaks the rules
(lower-case letters, digits and `-`, then `.md`, `.txt` or `.csv`) is not listed. A note stops at
1 MiB and the folder at 64 notes, `FAILED_PRECONDITION` with a message that says which.

### Detections on the telemetry plane

A scan's carrier detections (`SpectrumDetect.detect` in `DSP/EnergyDetector.swift`, driven off the
FFT ladder rows the sweep already collects) and a channel's sub-audible measurements both reach
clients as telemetry, not as job results: `JobStore` fans live `Detection` messages out to
subscribers (drop-oldest, 64 deep, optionally filtered to one capture) the moment each is found, and
`TelemetryService` merges that stream into `Subscribe` alongside `SubAudible` and the rest. The
aggregate a finished scan returns from `Jobs.GetScan` is the same detections folded into one summary,
not a second source of truth.

The sub-audible measurements come from two detectors reading the same 128-sample hop of the NFM
chain's sub-audible tap in the channel's detached utility-priority task, never on the DSP thread:
`SubAudibleDetector` (`DSP/SubAudible.swift`, CTCSS) and `DCSDecoder` (`DSP/DCS.swift`, DCS). The
decoder removes the tuning error with a one-second one-pole tracker, recentred on the middle of the
eye once a word has read, slices the tap at 134.4 bit/s from eight phases within a bit, and locks
when three consecutive 23-bit words at one phase are Golay codewords reading as one of the 104
standard codes; its buffers are allocated at init and a hop allocates nothing. A lock publishes
`kind = SUB_AUDIBLE_DCS` and suppresses the CTCSS claim for as long as it holds
(`SubAudibleResult.merged`); both detectors are reset when the squelch closes. The task stamps each
message, and `first_seen`, with the capture sample index the core last processed less what is still
unread in the tap (`ChannelDSPCore.sampleIndexEnd`, one relaxed atomic store per block).

### Persistence stream

`Bulk.Subscribe(persistence)` is the phosphor view: a per-bin amplitude histogram
(`DSP/Persistence.swift`'s `PersistenceAccumulator`) that decays by half over a caller-chosen
half-life instead of showing one row. The caller states the scale — `floor_db` and `range_db` (a
first FFT row supplies both; `range_db` must be positive or the daemon refuses the request rather
than guess one) — because a persistence frame on the wrong scale does not look obviously wrong.
`levels` clamps to 2...256 (default 32); `bins` rounds the way FFT bins do (default 256); accumulation
always runs at the ladder's fastest rate regardless of the requested `rows_per_second`, because the
histogram wants every row and a viewer only needs a couple of redraws a second. The daemon echoes the
resolved values in `PersistenceParams` on the stream descriptor.

### Daemon lifecycle

- Socket: `~/Library/Application Support/Leyline/leyline.sock` on macOS; `$XDG_RUNTIME_DIR/leyline.sock`
  or `/tmp/leyline-<uid>.sock` elsewhere. `--socket` overrides. Before anything else the daemon takes
  an exclusive `flock` on `<socket>.lock` and holds it until it exits; a second daemon on the same
  socket finds it held and exits 2 with `SOCKET_IN_USE`, naming the holder's pid, which the lock
  file carries. The connect() probe alone let two daemons started in the same second both pass it
  and both open one radio. A stale socket file (no listener) is then removed; a live one aborts with
  a clear error.
- Pidfile next to the socket (`leylined.pid` by default; `ley daemon start` passes `--pidfile` named
  after the socket, `leyline.pid` / `/tmp/leyline-<uid>.pid`, so two sockets in one directory never
  share it). `SIGTERM`/`SIGINT` → graceful stop (captures stopped, devices closed, socket unlinked).
- Stop order: the listener stops accepting first, because an RPC admitted during teardown builds
  state the store that owns it is about to drop; then every assistant conversation ends and its
  worker is stopped ("Assistant"), jobs are cancelled (a running sweep gets its
  seconds to hand a capture lease back), streams close, the store shuts down and the registry stops.
  The socket and pidfile are unlinked last, after the devices are closed — while those paths exist a
  replacement daemon takes itself for the live one and races this one for the radios. Teardown runs
  in the process's own task, never in a child that the serve loop's return could cancel.
- Data directory: `--data`, `~/Library/Application Support/Leyline` on macOS and
  `$XDG_DATA_HOME/leyline` (or `~/.local/share/leyline`) elsewhere; it holds `ai.json` and, off
  macOS, `secrets/credentials.json` ("Credentials and usage"). `--ley` (or `LEYLINE_LEY`) names the `ley`
  the daemon runs for its workers.
- Logs to stderr via swift-log. The plist `ley daemon install` writes has launchd redirect it to
  `~/Library/Logs/Leyline/leylined.log`; the app's launch agent cannot name a path under `~`, so it
  passes `--log-file ~/Library/Logs/Leyline/leylined.log` and the daemon appends stdout and stderr
  there itself (`appendOutput(toLogFile:)`).
- `ley daemon install` writes `~/Library/LaunchAgents/com.leysdr.daemon.plist` (KeepAlive, RunAtLoad)
  pointing at the `leylined` binary, with the installing `ley` as `--ley` because launchd's `PATH`
  holds no Go bin, and bootstraps it (`daemon start`'s bare spawn passes the same flag); `start` and `stop` drive launchctl when
  that plist exists or launchd has the `com.leysdr.daemon` label loaded (the app's agent has no
  plist there), and fall back to spawning/killing the binary directly (pidfile) when neither.

## Platform posture

The product is Mac-only and uses vDSP, AVFoundation, os_signpost directly (AGENTS.md). Files that
import those frameworks are wrapped in `#if canImport(Accelerate)` / `#if canImport(AVFoundation)` /
`#if canImport(os)` with a portable branch that exists only so the non-DSP core compiles and the
control plane can be exercised on Linux, in CI and in a development container. `DSP/Kernels.swift` is the one
place with two implementations of the same primitives; the Accelerate one is the product, the
portable one is the reference the macOS parity tests compare against (`KernelParityTests`). The
demodulators and ladder call kernels only — no `vDSP_*` outside `Kernels.swift` and `FFT.swift`.
