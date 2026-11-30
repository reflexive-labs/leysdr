// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/fakedaemon"
	"github.com/reflexive-labs/leysdr/go/internal/testutil"
	"github.com/reflexive-labs/leysdr/go/internal/ui"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// harness starts a fake daemon on a temp UDS and returns its socket path plus
// a helper client for assertions.
func harness(t *testing.T, opts fakedaemon.Options) (string, *leyline.Client) {
	t.Helper()
	return harnessSeeded(t, opts, nil)
}

// harnessSeeded is harness with seed run on the daemon before it serves, for a store that needs
// recordings in it the fake's own record job does not write.
func harnessSeeded(t *testing.T, opts fakedaemon.Options, seed func(*fakedaemon.Daemon)) (string, *leyline.Client) {
	t.Helper()
	sock := testutil.SocketPath(t, "d.sock")
	ctx, cancel := context.WithCancel(context.Background())
	if opts.PresenceGrace == 0 {
		opts.PresenceGrace = 200 * time.Millisecond
	}
	// The fake's recordings default to one fixed directory under /tmp, which tests in another
	// checkout share; each daemon gets its own.
	if opts.RecordingsDir == "" {
		opts.RecordingsDir = t.TempDir()
	}
	d := fakedaemon.New(opts)
	if seed != nil {
		seed(d)
	}
	served := make(chan error, 1)
	go func() { served <- d.Serve(ctx, sock) }()
	c, err := leyline.Dial(ctx, sock, leyline.WithKind("cli"), leyline.WithLabel("test"), leyline.WithClientID("cli_test"))
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := c.State(ctx); err == nil || time.Now().After(deadline) {
			if err != nil {
				t.Fatalf("daemon never came up: %v", err)
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Cleanup(func() {
		_ = c.Close()
		cancel()
		<-served
	})
	return sock, c
}

// run executes ley in-process with captured output and an empty environment.
func run(t *testing.T, ctx context.Context, sock string, args ...string) (string, string, error) {
	t.Helper()
	return runEnv(t, ctx, sock, nil, args...)
}

// runEnv is run with the environment a verb reads. A verb that writes a user's file -- the
// labels and bookmarks stores -- is pointed at a temp one this way, so a test never writes the
// machine's.
func runEnv(t *testing.T, ctx context.Context, sock string, env map[string]string, args ...string) (string, string, error) {
	t.Helper()
	var out, errb bytes.Buffer
	app := &App{Stdout: &out, Stderr: &errb, LookupEnv: func(k string) (string, bool) { v, ok := env[k]; return v, ok }}
	withoutLaunchd(t, app)
	err := Execute(ctx, app, append([]string{"--socket", sock}, args...))
	return out.String(), errb.String(), err
}

// withoutLaunchd points app's launchd at nothing: no plist and no loaded job, and any other
// launchctl call fails. Without it the daemon verbs on a Mac with ley's LaunchAgent installed
// drive that agent, kickstarting and stopping the machine's own daemon. A stand-in the test set
// already is kept.
func withoutLaunchd(t *testing.T, app *App) {
	t.Helper()
	if app.launchAgentPlist == "" {
		app.launchAgentPlist = filepath.Join(t.TempDir(), "com.leysdr.daemon.plist")
	}
	if app.launchctlPrint == nil {
		app.launchctlPrint = func(context.Context, string) (string, error) {
			return "", errors.New("exit status 113")
		}
	}
	if app.launchctlRun == nil {
		app.launchctlRun = func(_ context.Context, args ...string) error {
			return fmt.Errorf("launchctl %v: a test must not reach launchd", args)
		}
	}
}

// runEnvIn is runEnv with stdin holding the given text.
func runEnvIn(t *testing.T, ctx context.Context, sock string, env map[string]string, stdin string, args ...string) (string, string, error) {
	t.Helper()
	var out, errb bytes.Buffer
	app := &App{
		Stdout: &out, Stderr: &errb, Stdin: strings.NewReader(stdin),
		LookupEnv: func(k string) (string, bool) { v, ok := env[k]; return v, ok },
	}
	withoutLaunchd(t, app)
	err := Execute(ctx, app, append([]string{"--socket", sock}, args...))
	return out.String(), errb.String(), err
}

// mustSay is mustRun for an assertion about prose. A live verb's prose is on
// stderr and its ids are on stdout, so "what a person saw" is both streams.
func mustSay(t *testing.T, sock string, args ...string) string {
	t.Helper()
	out, errOut, err := run(t, t.Context(), sock, args...)
	if err != nil {
		t.Fatalf("ley %v: %v\nstdout: %s\nstderr: %s", args, err, out, errOut)
	}
	return out + errOut
}

func mustRun(t *testing.T, sock string, args ...string) string {
	t.Helper()
	out, errOut, err := run(t, t.Context(), sock, args...)
	if err != nil {
		t.Fatalf("ley %v: %v\nstdout: %s\nstderr: %s", args, err, out, errOut)
	}
	return out
}

func TestDevicesTableAndJSON(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	out := mustRun(t, sock, "devices")
	// MODEL leads and STATE follows it: the ids and serials are behind --wide.
	if head := strings.Fields(out)[0]; head != "MODEL" || !strings.Contains(out, "RTL") {
		t.Fatalf("unexpected table:\n%s", out)
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) != 2 {
		t.Fatalf("want header + 1 device, got:\n%s", out)
	}
	if strings.Contains(out, "dev_") {
		t.Fatalf("the default table must not lead with ids:\n%s", out)
	}
	wide := mustRun(t, sock, "devices", "--wide")
	if !strings.Contains(wide, "DRIVER") || !strings.Contains(wide, "SERIAL") || !strings.Contains(wide, "rtlsdr") {
		t.Fatalf("--wide must add driver, serial and id:\n%s", wide)
	}
	out = mustRun(t, sock, "--json", "devices")
	var resp struct {
		Devices []map[string]any `json:"devices"`
	}
	if err := json.Unmarshal([]byte(out), &resp); err != nil || len(resp.Devices) != 1 {
		t.Fatalf("json devices: %v %s", err, out)
	}
	if resp.Devices[0]["deviceId"] == nil || resp.Devices[0]["state"] != "AVAILABLE" {
		t.Fatalf("json shape: %s", out)
	}

	// A dongle another program holds: the daemon never opened it, so its gain
	// table is unreadable and the STATE column must say who has it.
	held := fakedaemon.HeldRTLSDR()
	sock, _ = harness(t, fakedaemon.Options{ExtraDevices: []*leylinev1.DeviceDescriptor{held}})
	out = mustRun(t, sock, "devices")
	lines = strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) != 3 {
		t.Fatalf("want header + 2 devices, got:\n%s", out)
	}
	var heldLine string
	for _, l := range lines {
		if strings.Contains(l, "IN_USE") {
			heldLine = l
		}
	}
	if !strings.Contains(heldLine, "IN_USE (other program)") || !strings.Contains(heldLine, "TUNER unknown") || strings.Contains(heldLine, "0 dB") {
		t.Fatalf("held device row must read IN_USE (other program) / TUNER unknown, got:\n%s", out)
	}
	if !strings.Contains(out, "TUNER 0–49.6 dB auto") || strings.Contains(out, "AVAILABLE (other program)") {
		t.Fatalf("built-in device row must be unchanged:\n%s", out)
	}
	if out = mustRun(t, sock, "state", "--wide"); !strings.Contains(out, "IN_USE (other program)") || !strings.Contains(out, "TUNER unknown") {
		t.Fatalf("ley state --wide devices block must match ley devices:\n%s", out)
	}
	if out = mustRun(t, sock, "state"); !strings.Contains(out, "in use (other program)") {
		t.Fatalf("ley state tree must say what holds the radio:\n%s", out)
	}
	// --json stays the plain proto3 mapping: no invented strings.
	out = mustRun(t, sock, "--json", "devices")
	if err := json.Unmarshal([]byte(out), &resp); err != nil || len(resp.Devices) != 2 {
		t.Fatalf("json devices: %v %s", err, out)
	}
	// The table's own words -- who holds the radio, and the placeholder it prints for a gain
	// table it could not read -- are the renderer's, not the daemon's. ("unknown" alone is the
	// daemon's: a dongle it never opened reports its tuner that way.)
	if strings.Contains(out, "other program") || strings.Contains(out, "TUNER unknown") {
		t.Fatalf("--json must not carry table-only wording: %s", out)
	}
	for _, d := range resp.Devices {
		if d["deviceId"] == held.DeviceId && (d["state"] != "IN_USE" || d["features"].(map[string]any)["held_externally"].(map[string]any)["flag"] != true) {
			t.Fatalf("held device json shape: %s", out)
		}
	}
}

// TestDevicesWatchJSON: `devices --watch --json` prints the same wrapped
// ListDevicesResponse `devices --json` prints as its first line, then Event
// lines (never bare DeviceDescriptors).
func TestDevicesWatchJSON(t *testing.T) {
	sock, _ := harness(t, fakedaemon.Options{})
	// The watch is ended once its first line has printed, which is the moment
	// the verb opens its event stream: an end that lands during that setup is
	// still a clean exit, as Ctrl-C there is. The timeout only bounds a hang.
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	var outb, errb bytes.Buffer
	app := &App{Stdout: &cancelAfterLine{w: &outb, cancel: cancel}, Stderr: &errb, LookupEnv: func(string) (string, bool) { return "", false }}
	err := Execute(ctx, app, []string{"--socket", sock, "--json", "devices", "--watch"})
	out, errOut := outb.String(), errb.String()
	if ctx.Err() == context.DeadlineExceeded {
		t.Fatalf("devices --watch --json never printed its first line")
	}
	if err != nil || errOut != "" {
		t.Fatalf("devices --watch --json: %v stderr=%q", err, errOut)
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	var resp struct {
		Devices []map[string]any `json:"devices"`
	}
	if err := json.Unmarshal([]byte(lines[0]), &resp); err != nil || len(resp.Devices) != 1 || resp.Devices[0]["deviceId"] == nil {
		t.Fatalf("first line must be the wrapped list: %v %s", err, lines[0])
	}
	for _, l := range lines[1:] {
		var ev map[string]any
		if err := json.Unmarshal([]byte(l), &ev); err != nil || ev["device"] == nil {
			t.Fatalf("later lines must be device Events: %v %s", err, l)
		}
	}
}

// cancelAfterLine passes writes through and calls cancel once a newline has been
// written: it ends a watch as soon as the watch has printed something.
type cancelAfterLine struct {
	w      io.Writer
	cancel context.CancelFunc
}

func (c *cancelAfterLine) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	if bytes.IndexByte(p, '\n') >= 0 {
		c.cancel()
	}
	return n, err
}

// gainsString reports an unreadable table as "unknown" only when both the
// table and the range are empty; a real 0..0 table or a stepped range keeps
// the numeric rendering.
func TestGainsStringUnknownTable(t *testing.T) {
	cases := []struct {
		el   *leylinev1.GainElement
		want string
	}{
		{&leylinev1.GainElement{Name: "TUNER", SupportsAuto: true}, "TUNER unknown"},
		{&leylinev1.GainElement{Name: "TUNER"}, "TUNER unknown"},
		{&leylinev1.GainElement{Name: "TUNER", ValidDb: []float64{0}}, "TUNER 0 dB"},
		{&leylinev1.GainElement{Name: "LNA", MaxDb: 40, StepDb: 8}, "LNA 0–40 dB"},
		{&leylinev1.GainElement{Name: "TUNER", MaxDb: 49.6, SupportsAuto: true, ValidDb: fakedaemon.R820TGains}, "TUNER 0–49.6 dB auto"},
		// A switch lists the two levels --gain takes for off and on.
		{&leylinev1.GainElement{Name: "AMP", MaxDb: 11, ValidDb: []float64{0, 11}}, "AMP 0 or 11 dB"},
	}
	for _, c := range cases {
		if got := gainsString([]*leylinev1.GainElement{c.el}); got != c.want {
			t.Errorf("gainsString(%v) = %q, want %q", c.el, got, c.want)
		}
	}
	if got := gainsString(nil); got != "-" {
		t.Errorf("gainsString(nil) = %q", got)
	}
	held := &leylinev1.DeviceDescriptor{State: leylinev1.DeviceState_IN_USE, Features: map[string]*leylinev1.FeatureValue{"held_externally": {Value: &leylinev1.FeatureValue_Flag{Flag: true}}}}
	if got := deviceStateString(held, 0); got != "IN_USE (other program)" {
		t.Errorf("deviceStateString(held) = %q", got)
	}
	if got := deviceStateString(&leylinev1.DeviceDescriptor{State: leylinev1.DeviceState_IN_USE}, 0); got != "IN_USE" {
		t.Errorf("deviceStateString(in use by us) = %q", got)
	}
}

// TestHeldWordsNameTheHolder: a held radio whose holder the daemon names says
// who in both screens; the daemon's own pid is its stale handle, and a radio
// with no holder named keeps "other program".
func TestHeldWordsNameTheHolder(t *testing.T) {
	const daemonPID = 100
	for _, tc := range []struct {
		name          string
		d             *leylinev1.DeviceDescriptor
		devices, tree string
	}{
		{"another program", fakedaemon.HeldRTLSDRBy("SDR++", 412), "IN_USE (SDR++)", "in use (SDR++, pid 412)"},
		{"second daemon", fakedaemon.HeldRTLSDRBy("leylined", 2289), "IN_USE (another leylined)", "in use (another leylined, pid 2289)"},
		{"stale handle", fakedaemon.HeldRTLSDRBy("leylined", daemonPID), "IN_USE (stale handle; restart the daemon)", "in use (stale handle; restart the daemon)"},
		{"unknown", fakedaemon.HeldRTLSDR(), "IN_USE (other program)", "in use (other program)"},
	} {
		if got := deviceStateString(tc.d, daemonPID); got != tc.devices {
			t.Errorf("%s: ley devices says %q, want %q", tc.name, got, tc.devices)
		}
		if got := deviceStateWords(tc.d, daemonPID); got != tc.tree {
			t.Errorf("%s: ley state says %q, want %q", tc.name, got, tc.tree)
		}
	}
	// Without the daemon's pid a holder is just named, never called stale.
	if got := deviceStateString(fakedaemon.HeldRTLSDRBy("leylined", daemonPID), 0); got != "IN_USE (another leylined)" {
		t.Errorf("unknown daemon pid: %q", got)
	}
}

// TestDevicesNameTheHolder: ley devices and ley state, against a daemon whose
// held radios name their holders, print who has each one, and the one held by
// the daemon's own pid as a stale handle.
func TestDevicesNameTheHolder(t *testing.T) {
	sdr := fakedaemon.HeldRTLSDRBy("SDR++", 412)
	stale := fakedaemon.HeldRTLSDRBy("leylined", int64(os.Getpid()))
	stale.Model = "HackRF Pro"
	sock, _ := harness(t, fakedaemon.Options{ExtraDevices: []*leylinev1.DeviceDescriptor{sdr, stale}})
	out := mustRun(t, sock, "devices")
	if !strings.Contains(out, "IN_USE (SDR++)") || !strings.Contains(out, "IN_USE (stale handle; restart the daemon)") {
		t.Fatalf("ley devices must name each holder:\n%s", out)
	}
	out = mustRun(t, sock, "state")
	if !strings.Contains(out, "in use (SDR++, pid 412)") || !strings.Contains(out, "in use (stale handle; restart the daemon)") {
		t.Fatalf("ley state must name each holder:\n%s", out)
	}
}

func TestState(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	out := mustRun(t, sock, "state", "--wide")
	// The fake reports leylined's default cap and holds no recordings.
	for _, want := range []string{"daemon fake-0.1", "recordings 0 B of 20 GB", "Devices", "Captures", "Channels", "Sinks"} {
		if !strings.Contains(out, want) {
			t.Fatalf("state missing %q:\n%s", want, out)
		}
	}
	out = mustRun(t, sock, "--json", "state")
	var st map[string]any
	if err := json.Unmarshal([]byte(out), &st); err != nil || st["daemon"] == nil {
		t.Fatalf("json state: %v %s", err, out)
	}
	if out := mustRun(t, sock, "version"); !strings.HasPrefix(out, "ley ") {
		t.Fatalf("version: %s", out)
	}
}

// runApp executes ley in-process with a caller-built App (captured writers
// are installed) and returns stdout, stderr and the error.
func runApp(t *testing.T, app *App, args ...string) (string, string, error) {
	t.Helper()
	var out, errb bytes.Buffer
	app.Stdout, app.Stderr = &out, &errb
	if app.LookupEnv == nil {
		app.LookupEnv = func(string) (string, bool) { return "", false }
	}
	withoutLaunchd(t, app)
	if app.Socket != "" {
		args = append([]string{"--socket", app.Socket}, args...)
	}
	err := Execute(t.Context(), app, args)
	return out.String(), errb.String(), err
}

// ttyApp is an App that believes stdout is an 80-column terminal.
func ttyApp(sock string) *App {
	return &App{Socket: sock, IsTTY: func() bool { return true }, TermWidth: func() int { return 80 }}
}

// exitCode extracts the ExitError code; plain errors are 1, nil is 0.
func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var ee *ExitError
	if errors.As(err, &ee) {
		return ee.Code
	}
	return 1
}

// listening puts the fake daemon in the "one persistent channel" state.
func listening(t *testing.T, c *leyline.Client) {
	t.Helper()
	ctx := t.Context()
	st, err := c.State(ctx)
	if err != nil || len(st.Devices) == 0 {
		t.Fatalf("state: %v", err)
	}
	capture, err := c.Control.CreateCapture(ctx, &leylinev1.CreateCaptureRequest{DeviceId: st.Devices[0].DeviceId, CenterHz: 146_520_000})
	if err != nil {
		t.Fatalf("create capture: %v", err)
	}
	if _, err := c.Control.CreateChannel(ctx, &leylinev1.CreateChannelRequest{CaptureId: capture.CaptureId, Mode: leylinev1.DemodMode_NFM, BandwidthHz: 12_500, Persistent: true}); err != nil {
		t.Fatalf("create channel: %v", err)
	}
}

func TestExitCodesUsage(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	dir := t.TempDir()
	iq := filepath.Join(dir, "tone.cf32")
	if err := os.WriteFile(iq, make([]byte, 8*1024), 0o644); err != nil {
		t.Fatal(err)
	}
	missing := filepath.Join(dir, "x.cf32")
	cases := []struct {
		args []string
		want string
	}{
		{[]string{"nosuchverb"}, `no command or topic named "nosuchverb"`},
		{[]string{"spectrun"}, "Did you mean this?\n  spectrum"},
		{[]string{"state", "extra"}, "unknown command \"extra\""},
		{[]string{"devices", "--bogus"}, "unknown flag: --bogus"},
		{[]string{"fft", "--format", "xml"}, "--format must be json or bin"},
		{[]string{"spectrum", "146,52"}, "is not a frequency"},
		// record is a real verb now (C.12): its positional and flags are parsed here.
		{[]string{"record"}, "record needs a frequency or preset"},
		{[]string{"record", "146.52", "--gate", "sideways"}, "is not a gate; squelch and none are the two there are"},
		{[]string{"record", "146.52", "--gate", "none", "--hang", "5s"}, "--hang needs --gate squelch"},
		{[]string{"record", "88.5", "--hang", "5s"}, "--hang needs --gate squelch"},
		{[]string{"record", "146.52", "--squelch", "off", "--stop-after-quiet", "5m"}, "--stop-after-quiet needs --gate squelch"},
		{[]string{"record", "146.52", "--iq", "--gate", "squelch"}, "--iq and --gate squelch do not go together"},
		{[]string{"record", "146.52", "--iq", "--mode", "nfm"}, "--mode has nothing to decode"},
		{[]string{"recordings", "--kind", "video"}, "is not a kind of recording"},
		{[]string{"scan", "146.52"}, "is not a range; two frequencies with .. between them"},
		{[]string{"scan"}, "scan needs a range"},
		{[]string{"scan", "144M..148M", "--band", "2m"}, "not both"},
		{[]string{"scan", "144M..148M", "--sort", "sideways"}, "--sort must be freq or snr"},
		// watch is a real verb now: its argument count is a usage error, not a stub message.
		{[]string{"watch"}, "accepts 1 arg(s), received 0"},
		// tune's positional and flags are parsed before anything reaches the daemon.
		{[]string{"tune"}, "tune needs a frequency or preset"},
		{[]string{"tune", "146,52"}, "frequency"},
		{[]string{"tune", "nooa"}, "or give a frequency such as 146.52 (MHz)"},
		{[]string{"tune", "146.52", "--mode", "morse"}, "--mode "},
		{[]string{"play", iq, "--freq", "1,1"}, "--freq "},
		// A recording that is not there is a usage error said in plain words.
		{[]string{"play", missing}, "there is no file at " + missing},
	}
	for _, tc := range cases {
		_, _, err := run(t, t.Context(), sock, tc.args...)
		if exitCode(err) != ExitUsage {
			t.Errorf("ley %v: exit %d (%v), want %d", tc.args, exitCode(err), err, ExitUsage)
		}
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("ley %v: message %q lacks %q", tc.args, err, tc.want)
		}
	}
	// Runtime errors from the daemon stay exit 1.
	_, _, err := run(t, t.Context(), sock, "devices", "detach", "dev_nope")
	if exitCode(err) != 1 {
		t.Errorf("runtime error: exit %d (%v), want 1", exitCode(err), err)
	}
	// A real radio is not a playback file: detach says how to free it instead.
	_, _, err = run(t, t.Context(), sock, "devices", "detach", "1")
	if exitCode(err) != 1 || err == nil || !strings.Contains(err.Error(), "is a real radio") || !strings.Contains(err.Error(), "free it with: ley stop --all") || strings.Contains(err.Error(), "DEVICE_NOT_FOUND") {
		t.Errorf("detach a real radio: exit %d (%v)", exitCode(err), err)
	}
	// A missing log file is said in plain words with the next step.
	missing = filepath.Join(t.TempDir(), "none.log")
	_, _, err = run(t, t.Context(), sock, "daemon", "logs", "--log", missing)
	if exitCode(err) != 1 || err == nil || !strings.Contains(err.Error(), "there is no file at "+missing) || !strings.Contains(err.Error(), "ley daemon start") || strings.Contains(err.Error(), "no such file or directory") {
		t.Errorf("daemon logs without a file: exit %d (%v)", exitCode(err), err)
	}
}

// Daemon errors reach the user as "<message> [CODE]", the code last so
// scripts can grep for it; exit 2/3 errors and plain errors pass through.
func TestWithCode(t *testing.T) {
	le := &leyline.Error{Code: leyline.CodeDeviceBusy, Message: "another client holds it", Target: "dev_1"}
	got := withCode(le)
	if got.Error() != "another client holds it (dev_1) [DEVICE_BUSY]" || exitCode(got) != 1 || leyline.Code(got) != leyline.CodeDeviceBusy {
		t.Errorf("withCode(daemon error) = %q (exit %d, code %s)", got, exitCode(got), leyline.Code(got))
	}
	wrapped := withCode(&friendlyError{msg: "the radio is busy; ley state shows who", cause: le})
	if wrapped.Error() != "the radio is busy; ley state shows who [DEVICE_BUSY]" {
		t.Errorf("withCode(friendly) = %q", wrapped)
	}
	if e := usageErrorf("bad flag"); withCode(e) != e { //nolint:errorlint // the same value must come back
		t.Errorf("withCode changed a usage error")
	}
	if e := errors.New("plain"); withCode(e) != e || withCode(nil) != nil { //nolint:errorlint // the same value must come back
		t.Errorf("withCode changed a plain error")
	}
}

// A relative --socket is resolved against the working directory before ley dials it: gRPC reads
// "unix://" and a relative path as an authority and a path, so a live daemon's socket named
// relatively was reported stale.
func TestRelativeSocketReachesTheDaemon(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	rel, err := filepath.Rel(wd, sock)
	if err != nil || filepath.IsAbs(rel) {
		t.Fatalf("no relative path from %s to %s: %v", wd, sock, err)
	}
	if out := mustRun(t, rel, "devices"); !strings.Contains(out, "AVAILABLE") {
		t.Errorf("ley --socket %s devices:\n%s", rel, out)
	}
}

func TestExitCodeNotRunning(t *testing.T) {
	dead := testutil.SocketPath(t, "nobody.sock")
	for _, args := range [][]string{{"state"}, {"devices"}, {"spectrum", "101.1"}, {"fft", "--freq", "101.1M"}, {"daemon", "status"}} {
		_, _, err := run(t, t.Context(), dead, args...)
		if exitCode(err) != ExitNotRunning {
			t.Errorf("ley %v: exit %d (%v), want %d", args, exitCode(err), err, ExitNotRunning)
		}
		if args[0] != "daemon" {
			want := "the Leyline daemon is not running (socket " + dead + "). Start it with: ley daemon start"
			if err == nil || err.Error() != want {
				t.Errorf("ley %v: message %q, want %q", args, err, want)
			}
		}
	}
	// A socket file nobody answers on is the stale variant.
	stale := testutil.SocketPath(t, "stale.sock")
	if err := os.WriteFile(stale, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	_, _, err := run(t, t.Context(), stale, "state")
	if exitCode(err) != ExitNotRunning || !strings.Contains(err.Error(), "stale socket "+stale) || !strings.Contains(err.Error(), "ley daemon stop && ley daemon start") {
		t.Errorf("stale socket: exit %d, message %q", exitCode(err), err)
	}
	out, _, err := run(t, t.Context(), stale, "daemon", "status")
	if exitCode(err) != ExitNotRunning || err.Error() != "" || !strings.Contains(out, "stale socket") {
		t.Errorf("daemon status stale: %d %q out %q", exitCode(err), err, out)
	}
	out, _, err = run(t, t.Context(), stale, "daemon", "stop")
	if err != nil || !strings.Contains(out, "removed the stale socket") {
		t.Errorf("daemon stop stale: %v out %q", err, out)
	}
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Errorf("stale socket not removed")
	}
}

func TestDevicesEmptyChecklist(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{NoDevice: true})
	out, _, err := runApp(t, ttyApp(sock), "devices")
	if err != nil || !strings.Contains(out, "rtl_test") || !strings.Contains(out, "ley daemon logs") {
		t.Fatalf("tty checklist: %v\n%s", err, out)
	}
	out, _, err = run(t, t.Context(), sock, "devices")
	if err != nil || strings.Contains(out, "rtl_test") {
		t.Fatalf("piped output must not carry the checklist: %v\n%s", err, out)
	}
	out, _, err = runApp(t, &App{Socket: sock, IsTTY: func() bool { return true }}, "--json", "devices")
	if err != nil || strings.Contains(out, "rtl_test") || !strings.HasPrefix(out, "{") {
		t.Fatalf("--json must stay JSON: %v\n%s", err, out)
	}
}

func TestOrientationPerState(t *testing.T) {
	t.Parallel()
	dead := testutil.SocketPath(t, "nobody.sock")
	out, _, err := runApp(t, ttyApp(dead))
	if err != nil || !strings.Contains(out, "Daemon    not running") || !strings.Contains(out, "ley daemon start") {
		t.Fatalf("no daemon: %v\n%s", err, out)
	}

	sock, _ := harness(t, fakedaemon.Options{NoDevice: true})
	out, _, err = runApp(t, ttyApp(sock))
	if err != nil || !strings.Contains(out, "Devices   none found") || !strings.Contains(out, "rtl_test") || !strings.Contains(out, "ley devices") {
		t.Fatalf("no device: %v\n%s", err, out)
	}

	sock, c := harness(t, fakedaemon.Options{})
	out, _, err = runApp(t, ttyApp(sock))
	if err != nil || !strings.Contains(out, "Playing   nothing") || !strings.Contains(out, "ley tune 146.52") || !strings.Contains(out, "ley spectrum") {
		t.Fatalf("idle: %v\n%s", err, out)
	}
	if !strings.Contains(out, "Daemon    daemon fake-0.1") || !strings.Contains(out, "Devices   ") {
		t.Fatalf("idle header: %s", out)
	}

	listening(t, c)
	out, _, err = runApp(t, ttyApp(sock))
	if err != nil || !strings.Contains(out, "Playing   146.520 MHz NFM") || !strings.Contains(out, "ley set squelch") || !strings.Contains(out, "ley spectrum") {
		t.Fatalf("listening: %v\n%s", err, out)
	}

	// Piped: the same orientation block, unstyled, so `ley | tee log` answers
	// the question the Long text promises it answers. --json: the same
	// snapshot `ley state --json` prints, because it is the same question.
	out, _, err = run(t, t.Context(), sock)
	if err != nil || !strings.Contains(out, "Playing   146.520 MHz NFM") || !strings.Contains(out, "Next:") {
		t.Fatalf("piped: %v\n%s", err, out)
	}
	if strings.Contains(out, "Available Commands") || strings.Contains(out, "\x1b[") {
		t.Fatalf("piped orientation must be the block, unstyled:\n%s", out)
	}
	out, errOut, err := run(t, t.Context(), sock, "--json")
	if err != nil || errOut != "" {
		t.Fatalf("--json: %v err %q", err, errOut)
	}
	stateOut, _, err := run(t, t.Context(), sock, "state", "--json")
	if err != nil {
		t.Fatalf("state --json: %v", err)
	}
	var bare, asked map[string]any
	if err := json.Unmarshal([]byte(out), &bare); err != nil {
		t.Fatalf("--json is not JSON (%v): %s", err, out)
	}
	if err := json.Unmarshal([]byte(stateOut), &asked); err != nil {
		t.Fatalf("state --json is not JSON (%v): %s", err, stateOut)
	}
	if !reflect.DeepEqual(bare, asked) {
		t.Errorf("bare --json and state --json disagree:\n%s\n%s", out, stateOut)
	}
	// With no daemon it fails the way `ley state --json` does, rather than
	// handing a script an empty answer.
	if _, _, err := runApp(t, ttyApp(dead), "--json"); exitCode(err) != ExitNotRunning {
		t.Fatalf("--json no daemon: exit %d (%v)", exitCode(err), err)
	}
}

func TestRenderOrientationStates(t *testing.T) {
	if s := renderOrientation(ui.Style{}, nil, &ExitError{Code: ExitNotRunning, Message: "the Leyline daemon is not running (socket x). Start it with: ley daemon start"}); !strings.Contains(s, "ley daemon start") || !strings.Contains(s, "ley daemon logs") {
		t.Errorf("not running:\n%s", s)
	}
	if s := renderOrientation(ui.Style{}, nil, errors.New("boom")); !strings.Contains(s, "Daemon    error: boom") {
		t.Errorf("other error:\n%s", s)
	}
	st := &leylinev1.GetStateResponse{Daemon: &leylinev1.DaemonInfo{Version: "v", Pid: 1}}
	if s := renderOrientation(ui.Style{}, st, nil); !strings.Contains(s, "none found") {
		t.Errorf("no device:\n%s", s)
	}
}

// Every stub is hidden from --help and exits 2 with its milestone. The table is empty now that
// record has landed (C.12), so this asserts the shape rather than any particular verb: a stub
// added later must still be hidden, and a verb that has shipped must not still be a stub.
func TestStubsHiddenAndListed(t *testing.T) {
	root := NewRootCommand(&App{})
	for _, st := range stubs {
		cmd, _, err := root.Find([]string{st.use})
		if err != nil || cmd.Name() != st.use || !cmd.Hidden {
			t.Errorf("stub %s: %v hidden=%v", st.use, err, cmd != nil && cmd.Hidden)
		}
	}
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetArgs([]string{"--help"})
	if err := root.Execute(); err != nil {
		t.Fatalf("--help: %v", err)
	}
	for _, st := range stubs {
		if regexp.MustCompile(`(?m)^\s+(` + st.use + `)\s`).MatchString(out.String()) {
			t.Errorf("stub %s must be hidden from --help:\n%s", st.use, out.String())
		}
	}
}

// pickDevice skips a dongle another program holds (held_externally) so the
// default lands on a radio a capture can actually open, and still falls back
// to the held one when nothing else is connected.
func TestPickDeviceSkipsExternallyHeld(t *testing.T) {
	held := &leylinev1.DeviceDescriptor{
		DeviceId: "dev_held", Driver: "rtlsdr", Model: "NESDR", State: leylinev1.DeviceState_IN_USE,
		Features: map[string]*leylinev1.FeatureValue{"held_externally": {Value: &leylinev1.FeatureValue_Flag{Flag: true}}},
	}
	remote := &leylinev1.DeviceDescriptor{DeviceId: "dev_remote", Driver: "rtltcp", Model: "rtl_tcp", State: leylinev1.DeviceState_AVAILABLE}
	file := &leylinev1.DeviceDescriptor{DeviceId: "dev_file", Driver: "file", State: leylinev1.DeviceState_AVAILABLE}

	got, err := pickDevice(&leylinev1.GetStateResponse{Devices: []*leylinev1.DeviceDescriptor{file, held, remote}}, "")
	if err != nil || got.DeviceId != "dev_remote" {
		t.Fatalf("expected the rtl_tcp radio, got %v (err %v)", got.GetDeviceId(), err)
	}
	got, err = pickDevice(&leylinev1.GetStateResponse{Devices: []*leylinev1.DeviceDescriptor{file, held}}, "")
	if err != nil || got.DeviceId != "dev_held" {
		t.Fatalf("expected the held radio as the only fallback, got %v (err %v)", got.GetDeviceId(), err)
	}
	got, err = pickDevice(&leylinev1.GetStateResponse{Devices: []*leylinev1.DeviceDescriptor{held, remote}}, "1")
	if err != nil || got.DeviceId != "dev_held" {
		t.Fatalf("an explicit --device must still win, got %v (err %v)", got.GetDeviceId(), err)
	}
}

// A radio on another machine is daemon state a client drives: attach adds it, detach removes it
// and the daemon forgets it, so detach must not refuse a driver it did not attach itself.
func TestDetachRemoteRadio(t *testing.T) {
	t.Parallel()
	sock, c := harness(t, fakedaemon.Options{NoDevice: true})
	ctx := t.Context()
	dev, err := c.AttachDevice(ctx, leyline.RtlTCPSource("pi.local", 1234))
	if err != nil {
		t.Fatal(err)
	}
	out := mustRun(t, sock, "devices", "detach", dev.DeviceId)
	if !strings.Contains(out, "detached "+dev.DeviceId) {
		t.Fatalf("detach a remote radio said %q", out)
	}
	st, err := c.State(ctx)
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range st.Devices {
		if d.DeviceId == dev.DeviceId {
			t.Fatalf("the remote radio is still in the device list")
		}
	}
}
