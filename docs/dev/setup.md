# Developer setup

Two halves, two toolchains. The engine (Swift) only *runs* on macOS; the Go clients build anywhere.
Everything meets at the checked-in generated code for `leyline.v1`.

## macOS host (the real thing — needed to talk to an RTL-SDR or HackRF)

Requirements: macOS 26+, Xcode 26 or later (Swift 6.2 toolchain), Homebrew, Go 1.27+. [Installing Leyline](../guide/install.md) is
the user's version of this section: the same build, plus the LaunchAgent, a remote dongle over
`rtl_tcp`, and where the daemon keeps its files.

```sh
brew install go
brew install librtlsdr               # only if testing a local RTL-SDR
brew install hackrf                  # only if testing a local HackRF
git clone https://github.com/reflexive-labs/leysdr.git && cd leysdr
make go                              # → go/bin/ley, go/bin/leyfix
make swift-release                   # → engine/.build/release/leylined
make fixtures                        # IQ fixtures for hardware-free tests (make swift-test / make e2e need them)
make check                           # what CI runs: proto drift, Go tests, lint, engine build + tests, e2e, the app
make app-run                         # the Mac app, straight from app/ (or: open app/Package.swift in Xcode)
```

The app is its own SwiftPM package at `app/`, depending on the engine package for the generated
contract only; `make app` builds it, `make app-bundle` lays out `app/dist/Leyline.app`, and
`make app-test app-e2e` runs its suites, the second against a `leylined --no-hardware` playing a
fixture. [App internals](app.md) is the page for working on it.

`make check` never skips silently: `swift-test` depends on `fixtures` so the fixture round-trips run,
and `make e2e` builds `ley` and `leylined` and drives the daemon over UDS (`go/internal/e2e`, which
skips itself when `LEYLINED_BIN`/`LEY_BIN` are unset — the Makefile target is the only place it
runs). `FIXTURE_DURATION=0.5` shortens the fixtures for a quick pass; the record end-to-end tests expect the default 1 s, so CI and `make check` use that.

CI runs a few checks that `make check` leaves out because they need the network or a Mac:
`make vulncheck` (govulncheck: known vulnerabilities in code `ley` calls), `make workflow-lint`
(actionlint over `.github/workflows`) and, on macOS, `make hot-path` (allocations per block in the
release S2 harness; invariant 4). `make docs-check` is in `make check`: every relative link and
backticked repository path in the docs must exist (plans and the changelog are exempt). Pull
requests also run `scripts/check-dco.sh`, which needs every commit signed off (`git commit -s`).

Dependabot opens one update pull request a week per ecosystem (actions, Go modules, SwiftPM). A
protobuf or gRPC bump fails CI's drift check until `make proto` is run, and a Go module change
fails `make license-check` until `third_party/licenses/MANIFEST.txt` and the vendored licence
texts match.

### The edit-build-try loop

After a change, `make reload` is the whole loop: it rebuilds `ley` and the release `leylined`,
copies both to `~/Library/Application Support/Leyline/bin/` and signs the copies, stops the daemon
that is running (launchd job or bare spawn), reinstalls the LaunchAgent on the copy and prints
`ley daemon status` so you can see the version it came up with (`scripts/reload.sh`).

Never point the LaunchAgent at a build directory. `make app-check`, `make hot-path` and every other
release build relink `engine/.build/release/leylined` under a daemon running from it, and a
keychain read from a process whose file has changed under it fails: Settings and the assistant
then say the key cannot be read while `ley ai` still lists it. `ley daemon install --bin
engine/.build/...` does exactly that; `make reload` does not.

The copies are signed with `CODESIGN_IDENTITY`, the build Mac's Developer ID (the Makefile names
it; `security find-identity -v -p codesigning` lists what the keychain holds), under the
identifiers the app's helpers carry, so a key the daemon stores in the keychain stays readable
after the next reload. Without that identity `make reload` warns and signs ad hoc: each reload is
then a new program to the keychain, and a key has to be added again after it (`ley ai add
<provider>`, or Settings). The copies are not signed with the hardened runtime, whose library
validation would refuse Homebrew's `librtlsdr`. `DRY_RUN=1` prints what the script would do.

The Leyline app's agent uses the same launchd label, `com.leysdr.daemon`, so only one daemon runs.
The LaunchAgent `make reload` writes, `~/Library/LaunchAgents/com.leysdr.daemon.plist`, wins: an
app that finds it registers nothing and connects to the source build's daemon, and never restarts
it after an update. When the app registered its agent first, `make reload` (like `ley daemon
install`) refuses before it stops anything; switch Leyline off in System Settings > General >
Login Items & Extensions and run it again. To go back to the app's daemon, run `ley daemon
uninstall` and open the app.

### Test and check daemons

A test, a check scene or an eval runs on a Mac where a person may be using their own app, daemon,
keys and radio, so these rules hold for people and agents alike:

- **Every test or check daemon is hermetic.** It runs `--no-hardware --secrets file --data <tmp>`
  (in-process, the same settings) on a socket of its own. `go/internal/daemonrun`,
  `app/Tests/LeylineClientDaemonTests/DaemonHarness.swift` and
  `engine/Tests/LeylineDaemonTests/DaemonTestHarness.swift` start daemons that way; `daemonrun`
  refuses one that names the keychain, and the engine's harness also one on the default
  directories.
- **Nothing touches the person's setup.** No test uses the default socket, `launchctl`, the login
  keychain or a real radio.
- **Tests run in the foreground.** An agent that waits on a test it started in the background can
  stall until it is interrupted.
- **Stop only the processes you started, by pid.** Never `pkill` or `killall` the app or the daemon
  by name: that stops the person's own.
- **Give each daemon its own socket path.** A daemon removes its socket file when it stops, even
  when another daemon has since bound that path, which leaves the second one unreachable.

Something not working on the Mac (no radio listed, a busy dongle, no audio)?
[Troubleshooting](../guide/troubleshooting.md).

### Previewing a view without a terminal

`ley … --color always` under `COLORTERM=truecolor` and a UTF-8 `LANG` writes the same escapes a
terminal would get, and `scripts/ansi2html.py` turns a capture into an HTML block with the real
level-ramp colours, so a picture can be reviewed in a browser or attached to a review. The guide's
transcripts are plain text; this is for the colour.

### Regenerating the protos

`make proto` needs only `protoc` from outside the repo (`brew install protobuf`; any current version).
`scripts/gen-proto.sh` installs the pinned plugins into `.tools/<os>-<arch>/bin` (gitignored, per host so a
checkout shared with a Linux machine keeps separate binaries): `protoc-gen-go` and
`protoc-gen-go-grpc` from the `tool` directives in `go/go.mod`, and `protoc-gen-swift` /
`protoc-gen-grpc-swift-2` built from the `LeylineProto` package's resolved dependencies
(`swift/LeylineProto/Package.resolved`, rebuilt when that file changes). Nothing on your `PATH`
influences the output, so `make proto-check` fails only on real drift. To bump a plugin: `cd go &&
go get -tool <module>@<version>` or update that package's dependency, then `make proto` and commit
the regenerated code.

### Stale builds

`engine/` and `app/` build `swift/LeylineProto` as a local dependency, and an incremental
`swift build` has gone wrong after a contract change in two ways. Both happened on 2026-11-29.

- **A target that imports a module without listing it is not recompiled when that module
  changes.** SwiftPM reruns a target's compile when its sources or its listed dependencies'
  modules change. LeylineClientTests and LeylineApp imported LeylineProto through LeylineClient
  only, so a message that gained a field left them compiled against its old layout, and the tests
  crashed with SIGSEGV in `initializeWithCopy for Leyline_V1_Turn` until `.build` was removed. Every
  target in either manifest lists each package module it imports, the transitive ones included
  (`app/Package.swift` says why). A new `import` of a package module comes with that dependency.
- **A file added to or removed from LeylineProto is not seen until the build is planned again.**
  The old plan compiles the package without the new file ("cannot find type
  'Leyline_V1_Automation' in scope") or looks for the removed one ("missing inputs"). The make
  targets, `scripts/bundle-app.sh` and the Claude Code build hook run
  `scripts/replan-on-proto-files.sh`, which touches the manifest when the generated files differ
  from the last run's list; a bare `swift build` after such a change wants a `touch Package.swift`
  first.

A crash in generated code, or in code that copies a generated message, right after a pull or a
`make proto` is checked first with a fresh scratch path (`swift build --scratch-path
/tmp/fresh-build`), which needs no clean of the checkout's own `.build`.

### Cutting a release

The root `VERSION` file is the one number. `make go` stamps it into `ley` and `leyfix` at link time,
adding the git description of the tree (`0.1.0+3-gd34db33`) for anything that is not a build of the
tagged commit; `make version` writes it into `engine/Sources/LeylineDaemon/Version.swift`, which is
committed because Swift has no link-time equivalent. `make version-check` (part of `make check` and
of CI) fails if the generated constant or the Go fallback literal has drifted.

To release: bump `VERSION`, edit `defaultVersion` in `go/internal/cli/root.go` to match, run `make
version`, commit the three files, then tag `v<VERSION>`. Builds from that commit print the bare
number. `docs/dev/release-checklist.md` has the rest, including what a binary release must carry under
the licences.

### Licences

`make license-check` (part of `make check` and of CI) runs `scripts/check-licenses.sh`: every source
file carries an `SPDX-License-Identifier` line matching its directory (GPL-3.0-or-later under
`engine/`, Apache-2.0 everywhere else, the generated `LeylineProto` included because it inherits the
line from the `.proto` and lives outside `engine/`), `third_party/licenses/MANIFEST.txt` equals what
`go.mod` and the three `Package.resolved` files pull in, each vendored text still matches the
module's own (and so does its NOTICE, where it ships one), `NOTICE` names every row, and nothing
outside `engine/` imports copyleft code. A module whose files are under two licences lists both,
comma-separated (`Apache-2.0,MIT`), and each must be allowed. `scripts/check-licenses.sh
--fix` adds a missing header to a new file. Adding a dependency means adding its manifest row,
copying its licence text (and NOTICE, if it ships one) beside it, and naming it in `NOTICE`; the
check tells you which of those you forgot. `docs/decisions/D2-licensing.md` is the decision.

## Linux (including a Moat container)

Linux builds the Go clients, runs the contract tests, and compiles and tests most of the engine and
the app's client façade. Any Linux machine or container works. [Moat](https://majorcontext.com/moat)
is one option: `moat.yaml` at the root is an example configuration for it, and grants are per user.

The Swift side needs a Swift 6.2 toolchain and `protoc`. No SDR libraries are needed:
`engine/Sources/CRTLSDR/loader.c` loads librtlsdr at runtime, so a `leylined` built without it
starts and lists no USB radios. A recipe that needs no root:

```sh
# a Swift 6.2 toolchain from swift.org for your distribution and architecture
curl -LO https://download.swift.org/swift-6.2-release/<platform>/swift-6.2-RELEASE/swift-6.2-RELEASE-<platform>.tar.gz
mkdir -p ~/swift-toolchain && tar -xzf swift-6.2-RELEASE-*.tar.gz -C ~/swift-toolchain --strip-components=1
export PATH=~/swift-toolchain/usr/bin:$PATH
swift --version                       # if it fails on a missing shared library (libncurses.so.6, say),
                                      # extract it from the distribution's package into a directory
                                      # and add that directory to LD_LIBRARY_PATH
make check GOBIN=/tmp/ley-bin         # the whole gate; GOBIN keeps Linux binaries out of go/bin
```

`make e2e` and `make app-e2e` start `leylined` from `go test` and `swift test`, so the same
`PATH` and `LD_LIBRARY_PATH` must be exported in the shell that runs them.

- Go side: `make go go-test lint`. `ley` is tested against `go/internal/fakedaemon`, an in-memory
  implementation of the contract.
- App side: `make app app-test app-e2e` builds the client façade (`app/`, the `LeylineClient`
  target) and runs its suites against the Linux-built daemon; the SwiftUI target is declared only
  on macOS, so nothing under `app/Sources/LeylineApp` is compiled here (the same blind spot as
  Accelerate below). `make app-e2e` needs the same `LD_LIBRARY_PATH` as `make e2e`: the tests
  spawn `leylined` themselves.
- Swift side: the package builds on Linux with a Swift 6.2 toolchain and no SDR development
  packages. Accelerate/AVFoundation
  code is compiled out; the portable DSP kernels run the DSP tests and the daemon's control plane
  end to end (`go/internal/e2e` drives a Linux-built `leylined` with `ley`). System audio is
  `PLATFORM_UNSUPPORTED` there by design.
- `make swift-test` compiles tiny
  mock libraries and proves all four runtime combinations: neither driver, RTL-SDR only, HackRF
  only, and both. A checkout shared with a Mac should run the
  gate with a scratch install directory (`make check GOBIN=/tmp/ley-bin`) to keep the Linux
  `ley`/`leyfix` out of `go/bin`; `.tools/` and SwiftPM's build products are already per host.
- `make swift-test` runs the engine's suite optimised (`swift test -c release -Xswiftc
  -enable-testing`, in its own scratch path `engine/.build/release-testing`), nearer the daemon
  people run: a debug daemon on a shared runner fell behind 2.4 MSPS playback and the real-time
  tests read the dropped samples as a bug. `EngineCoreTests` then run again in debug, which is
  where `assert` and the unoptimised kernels are compiled. A test that times real-time work states
  its margin.
- A bare `swift test` silently skips the fixture round-trips (`FixtureTests`, `ChannelTests`) when
  `fixtures/*.cf32` is missing, and a bare `go test ./...` silently skips the `go/internal/e2e`
  package when `LEYLINED_BIN`/`LEY_BIN` are unset — both report the skip only under `-v`. `make
  swift-test` (depends on `fixtures`) and `make e2e` (builds both binaries and sets the env) are the
  gate; a green bare `test` run does not exercise either suite.

### What a Linux build cannot check

Linux has no Accelerate, so **everything under `#if canImport(Accelerate)` is never
compiled there**: `AccelerateKernels` in `DSP/Kernels.swift`, the vDSP half of `DSP/FFT.swift`, and
`KernelParityTests` itself. A green Linux build does not check any of it.

This has already cost one broken macOS build: a `dbToPower` kernel used `vvexp10f`, which does not
exist — it was assumed by analogy with `vvlog10f`, which does. So:

- **Adding a kernel means adding it to `KernelParityTests`.** That test is the only thing that
  compiles the Accelerate path, and it also checks behaviour parity.
- **Prefer an Accelerate symbol already used in the tree** (`grep -o 'vDSP_[a-zA-Z_]*'`). vForce is
  the risky family: only `vvatan2f` and `vvsincosf` are proven here.
- **A scalar loop is appropriate** when a kernel is off the hot path. `dbToPower` delegates
  to `PortableKernels` on both platforms, with a comment explaining why.
- Two more things a Linux build gets wrong: the Glibc overlay has `Float` overloads of the math
  functions and Darwin's does not (use the `f`-suffixed forms — `powf`, `log10f`, `sinf`), and the
  package builds `swiftLanguageModes: [.v5]`, so an actor-isolation mistake is a warning here and
  an error under Swift 6. Read the warnings that say *"this is an error in the Swift 6 language
  mode"* rather than filtering them out.

## Spikes (docs/plans/build-order.md)

- **S1 latency chain** — not run; `docs/plans/app.md` tracks it (the Metal waterfall over the
  gRPC FFT stream, signposts on both ends, a dongle on the Mac).
- **S2 throughput** — measured and passed (`docs/decisions/S2-throughput.md`): 20 MSPS sustained for
  ten minutes on 19% of one core, no overruns, Accelerate kernels. The harness is
  `swift run -c release s2-throughput --seconds 600` (synthetic 20 MSPS → NFM → null sink); numbers
  from a Linux build are not meaningful, because it builds the portable kernels rather than
  the vDSP ones the gate is about. The allocations criterion passed as well, at 0.0165 per block:
  `scripts/hot-path-allocations.sh` is the half-minute terminal check (it differences allocation
  counts across two run lengths, so only per-block allocation shows) and is worth running after any
  change to a kernel or the capture path. Instruments' Allocations track shows where an allocation
  happens, and cannot attach to a SwiftPM binary until it is re-signed with `get-task-allow`; the
  decision note has the command.
- **S3 USB posture** — decided: `docs/decisions/S3-usb-posture.md` (one host-side check outstanding).
