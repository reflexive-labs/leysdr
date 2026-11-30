# Troubleshooting

Every error `ley` prints is one line that says what happened and what to run next:
`ley: <what went wrong>. <what to do next>`. When the daemon refused something, its stable code
follows in brackets (`[DEVICE_BUSY]`). The exit status says which kind of failure it was:

| exit | meaning |
|---|---|
| 0 | success, including a Ctrl-C that ends a live session |
| 1 | the daemon refused or failed; the line includes the daemon's code in brackets |
| 2 | usage: a bad flag, argument, value or preset; nothing was sent to the daemon |
| 3 | the daemon is not running |
| 130 | interrupted before the live phase began |

[`ley` reference](../reference/cli.md) has the full statement, and `ley help scripting` the short one.

## The daemon is not running

`ley: the Leyline daemon is not running (socket ...). Start it with: ley daemon start` (exit 3)
means nothing is answering on the socket. `ley daemon start`; if it says a stale socket is in the
way, `ley daemon stop && ley daemon start`. `ley daemon status` prints one line whose first word is
the daemon's state, and `ley daemon logs` shows why a start failed. Under launchd a clean stop stays
stopped and a crash is relaunched; `ley daemon install` is how the daemon comes back at login
([Installing](install.md)).

In the app, a window reading "The engine is not running" has a Restart engine button that does the
same as `ley daemon start`; for a daemon built from source and installed with `ley daemon install`
the button is Start engine, which loads that job into launchd if it is not loaded and starts it.
One reading "Login Items has the engine switched off" means the daemon is switched off in System
Settings > General > Login Items & Extensions; its Open Login Items button opens that page. Only
a daemon that was never installed reads "The daemon is not running" with `ley daemon start` and
no button.

## No radio in `ley devices`

`(no radios found)` with the dongle plugged in. Check, in order:

- Plugged in; try another port or cable.
- The Leyline app carries its own copies of both driver libraries, so the next two items apply
  to a daemon built from source.
- For RTL-SDR, install `librtlsdr` and restart the daemon, then check that `rtl_test -t` sees it.
- For HackRF, install `hackrf` and restart the daemon, then check that `hackrf_info` names the board
  and firmware.
- `ley daemon logs` says `RTL-SDR backend unavailable` or `HackRF backend unavailable` once when a
  native library could not be loaded. The other backend remains usable. Homebrew's standard paths
  are searched automatically; a nonstandard install can be selected with
  `LEYLINE_RTLSDR_LIBRARY=/path/to/librtlsdr.dylib` or
  `LEYLINE_HACKRF_LIBRARY=/path/to/libhackrf.dylib` in the daemon's environment.
- Nothing else has it open. A row reading `IN_USE (other program)` with a `0..0dB` gain column
  while nothing of yours is tuned, or `DEVICE_BUSY: another program has the <radio>`, means another
  process (SDR++, GQRX, `rtl_tcp`) holds it. On macOS the daemon can usually name it:
  `ley devices` reads `IN_USE (SDR++)`, `ley state` reads `in use (SDR++, pid 412)`, and a tune
  says `SDR++ (pid 412) has the HackRF Pro; quit it and retry`. Quit that program; the daemon
  re-checks with a backoff of up to 60 s (the `usb_claim_interface error` lines in the daemon log
  are librtlsdr reporting each check), or tune: a capture that opens the dongle clears the flag at
  once.
- `a second leylined (pid 2289) has the <radio>` (`IN_USE (another leylined)`) means two daemons
  are running, each on its own socket: a second daemon on the same socket refuses to start, with
  `another leylined (pid N) is serving <socket>`. Stop the one you did not mean to run
  (`kill 2289`) and retry.
- `IN_USE (stale handle; restart the daemon)`, or `the daemon is holding a stale handle on the
  <radio>`, means the daemon's own failed claim on the radio was never let go, and nothing can open
  it until the daemon restarts (`ley daemon stop && ley daemon start`) or the radio is unplugged
  and plugged back in.
- In the app, the device menu says the same things in its own words: "SDR++ is using the HackRF
  Pro" names the program; "The engine lost its hold on" the radio is the stale handle, cleared by
  the menu's Restart engine button or by unplugging the radio and plugging it back in; "A second
  Leyline engine (pid N)" is the second daemon, which you can quit in Activity Monitor.
- `NOT_ANSWERING` means the radio is still plugged in but failed to answer three times running:
  its USB descriptors read empty, its opens failed, or its stream stopped and would not restart.
  The daemon stops opening it, because each open can make the driver reset it, and a dongle being
  reset over and over can stall other devices on the same hub. Unplug it and plug it back in,
  ideally into a port on the back of the Mac rather than a front port or a hub; the daemon tries
  it again when it reappears.
- A capture that reads `STALLED` ("no samples from <radio> for 5 s") is open but receiving
  nothing. It goes back to `ACTIVE` when samples return; after 30 s the daemon closes and reopens
  the radio once, and a radio that still sends nothing goes `NOT_ANSWERING`.
- `ley daemon logs` for other driver errors.

Nooelec dongles often ship with serial `00000001`. Two identical serials get distinct ids by
enumeration order and a `serial_collision` feature flag; set unique serials with `rtl_eeprom -s`.

## No audio

`ley state` must show a `system_audio` sink on your channel. Check the Mac's output device, then
`ley set volume 1`. The daemon plays through AVAudioEngine's default output. Full-scale static the
moment `tune` starts means the squelch is off (`--squelch off`, a non-voice mode, or no spectrum
row arrived to measure the floor): `ley set squelch auto`.

## `ley decode` says there is no decoder

`ley: there is no decoder called "aprs". ley decoders lists the ones installed [DECODER_NOT_FOUND]`
means the daemon found no plugin by that name. Decoders are not built into the daemon; they are
installed beside it. Run `make install-decoders` (or `make reload`, which does it), then
`ley decoders` lists what is installed and the directory it searched. If a decoder you wrote is
missing, check its `manifest.json` parses and names an `executable` the daemon can run;
[Writing a decoder](../reference/writing-a-decoder.md) has the contract.

## A remote radio drops

A radio attached over `rtl_tcp` that stops answering goes `DISCONNECTED`, its capture detaches, and
the daemon retries about once a second. When the server is back the device is `AVAILABLE` under the
same id and the capture rebinds by itself. An endpoint that never answered is refused at attach
time and not remembered, so a typo is an error on the spot. `rtl_tcp` serves one client at a time and
drops one that stops reading, so do not point two daemons at the same server.

## Messages `ley` prints

The ones a newcomer meets first:

| you see | what it means | do this |
|---|---|---|
| `no radio found. Check, in order:` under an empty `ley devices` table | the daemon runs but sees no radio | the checklist above |
| `ley: 1.800 GHz is outside what Generic RTL2832U (R820T) can tune (24.000 MHz – 1.766 GHz); did you mean 1.800 MHz (160 m amateur)? write 1800k [FREQ_OUT_OF_RANGE]` | a bare number is MHz, so `1800` was 1800 MHz | type the unit: `ley tune 1800k` |
| `... this device cannot tune below 24.000 MHz; HF needs an upconverter or a device with direct sampling` | the frequency is real, the radio just cannot reach it | an upconverter, or a radio that can |
| `ley: "146,52" is not a frequency; use a dot for decimals (146.52) or a unit (146520k), not a comma` | commas are refused | `ley tune 146.52` |
| `ley: no preset called "noa"; did you mean noaa1, noaa2, noaa3? Check with: ley help presets; or give a frequency such as 146.52 (MHz)` | not a preset | `ley tune noaa`, or the frequency |
| `ley: "foo" is not a setting. Settings: ...` | `set` got a parameter it does not know; the list follows | pick one from the list |
| `ley: squelch "5" is above full scale; levels are dBFS, 0 is loudest; try -40 or auto` | squelch levels are negative numbers | `ley set squelch -40` or `auto` |
| `ley: 2 channels are playing; pick one with --channel: ...` | several channels, none clearly yours | `ley set squelch -40 --channel 2` |
| `ley: no channel matches "3" (a full id, id prefix, row number or frequency); pick one:` then rows `1  chan_…  146.520 MHz NFM` | the selector fit nothing; the rows are what exists | pick a row number or id from the list |
| `ley: retuning to 101.100 MHz would pause a terminal's channel on 146.520 MHz; --retune moves it anyway` | another channel, a decoder or a recording needs the radio where it is, and your frequency is outside its band | `ley tune 101.1 --retune`, or stop what it names first (`ley stop all`, `ley jobs cancel`) |
| `1010 MHz is not a band I know; for 1010 kHz AM broadcast type 1010k` (a warning, tune continues) | a bare number is MHz, and 1010 MHz is not in any known band | `ley tune 1010k` if you meant AM broadcast |
| `ley: the radio is busy: another client holds it; ley state shows who, and ley tune reuses a capture when the frequency fits [DEVICE_BUSY]` | another client holds the radio on a band that does not cover your frequency | `ley state` shows who; tune inside its band, or stop it |
| `ley: no command or topic named "tunee".` with `Did you mean this?` and `tune` (exit 2) | a typo in the verb | take the suggestion; with no near match the topic list and `ley --help` follow instead |
| `ley: job_01J… is an audio recording, and play attaches raw samples as a pretend radio. Play the WAV with your own player: open /…/…wav` | `ley play` tunes IQ; an audio recording is a WAV | open it in any player, or record with `--iq` next time |
| `ley: --hang needs --gate squelch: without a gate nothing is watching the squelch` | the gate flags describe a gate that was not asked for | add `--gate squelch`, or drop the flag (a WFM, IQ or `--squelch off` recording has no gate unless you ask for one) |
| `ley: somebody was tuning this radio 12 s ago. ley scan --take-over sweeps anyway, and hands the radio back afterwards` | a sweep owns the radio for seconds, so it declines a radio in use rather than interrupting | wait, stop the channel, or `--take-over` |
| `ley: all of that range sits within 120.000 kHz of 146.000 MHz, where this radio's own DC spike is; a scan does not look there` | scan never reports the tuner's own centre; on a radio with one tuning point (a recording) that blind spot cannot be covered from elsewhere | `ley spectrum` draws that span instead, DC spike and all |

## When the message is not enough

`ley state` is the whole picture: every device, capture, channel and sink the daemon knows, and
who created each. `ley daemon logs -f` follows the daemon. `ley --socket PATH` talks to a daemon
on another socket. A bug report should carry `ley version` and `ley daemon status`, which identify the
exact build.
