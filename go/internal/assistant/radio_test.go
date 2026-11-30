// SPDX-License-Identifier: Apache-2.0

package assistant_test

import (
	"context"
	"slices"
	"strings"
	"testing"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/assistant"
	"github.com/reflexive-labs/leysdr/go/internal/cli"
)

// The radio and the user's own channels (docs/dev/assistant.md): in a conversation from the app,
// the app's channel is the user's, so a tune moves it and a scan pauses it, with no refusal ever
// reaching the model and no question.

// noRefusal fails the test when any call in turn was refused or asked.
func noRefusal(t *testing.T, turn *leylinev1.Turn) {
	t.Helper()
	for _, c := range turn.GetTools() {
		if c.GetIsError() || c.GetState() != leylinev1.ToolCallState_TOOL_CALL_DONE || c.GetReason() != "" ||
			strings.Contains(c.GetResultText(), "take_over: true") {
			t.Errorf("%s did not simply run: state %v, error %v, reason %q: %s", c.GetTool(), c.GetState(), c.GetIsError(), c.GetReason(), c.GetResultText())
		}
	}
}

// A tune from the app's panel moves the radio off the app's own channel without a refusal, and
// says so as the user's own.
func TestATuneMovesTheAppsOwnChannel(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("tune", map[string]any{"frequency": "150"}),
		line(map[string]any{"text": "Tuned 150.000 MHz."}),
	}})
	app, _ := w.appClient()
	w.sayFrom("t1", "listen on 150 MHz", app)
	turn := w.doneTurn()
	noRefusal(t, turn)
	tune := callNamed(turn, "tune")
	if !strings.Contains(tune.GetResultText(), "moved the radio off your channel on 146.520 MHz without take_over; the app follows") {
		t.Errorf("the tune's text: %s", tune.GetResultText())
	}
	if hz := w.state().GetCaptures()[0].GetCenterHz(); hz != 150_000_000 {
		t.Errorf("the radio is on %d Hz", hz)
	}
}

// A scan from the app's panel pauses the app's channel and goes ahead without take_over: the
// model never reads the sentence about take_over, and the result says the radio goes back.
func TestAScanPausesTheAppsChannel(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("scan", map[string]any{"range": "462.5M..462.75M"}),
		line(map[string]any{"text": "Swept GMRS."}),
	}})
	app, _ := w.appClient()
	w.sayFrom("t1", "scan gmrs", app)
	turn := w.doneTurn()
	noRefusal(t, turn)
	scan := callNamed(turn, "scan")
	if !strings.Contains(scan.GetResultText(), "paused your channel on 146.520 MHz while this runs") ||
		!strings.Contains(scan.GetResultText(), "puts the radio back when it ends") {
		t.Errorf("the scan's text: %s", scan.GetResultText())
	}
}

// A monitor shares the radio as a scan does: the app's channel is paused without a question and
// the daemon hands the radio back when the watch ends; a decoder on the radio refuses, and
// take_over then asks.
func TestAMonitorPausesTheAppsChannelAndADecoderAsks(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("monitor", map[string]any{"range": "gmrs-462", "duration_s": 1}),
		line(map[string]any{"text": "Watched GMRS."}),
	}})
	app, _ := w.appClient()
	w.sayFrom("t1", "watch gmrs for a second", app)
	turn := w.doneTurn()
	noRefusal(t, turn)
	mon := callNamed(turn, "monitor")
	if !strings.Contains(mon.GetResultText(), "paused your channel on 146.520 MHz while this runs") ||
		!strings.Contains(mon.GetResultText(), "puts the radio back when it ends") {
		t.Errorf("the monitor's text: %s", mon.GetResultText())
	}

	w = startWorker(t, workerConfig{script: []string{
		toolLine("monitor", map[string]any{"range": "gmrs-462", "duration_s": 1}),
		toolLine("monitor", map[string]any{"range": "gmrs-462", "duration_s": 1, "take_over": true}),
		line(map[string]any{"text": "asked"}),
	}})
	w.decoding()
	w.sayFrom("t1", "watch gmrs, even over the decoder", userInfo)
	call := w.asking()
	if refused := w.last.GetTools()[0]; !refused.GetIsError() || !strings.Contains(refused.GetResultText(), "take_over: true watches anyway") {
		t.Errorf("a monitor over a decoder: %v", refused)
	}
	if call.GetTool() != "monitor" || !strings.Contains(call.GetReason(), "monitor with take_over takes it from them") {
		t.Errorf("take_over after the refusal: %v", call)
	}
	w.resolve(call.GetCallId(), false)
	w.doneTurn()
}

// Somebody else's plain listening does not stop a tune either: it is paused, with no question,
// and the result says whose channel it was.
func TestATunePausesAnotherClientsListening(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("tune", map[string]any{"frequency": "150"}),
		line(map[string]any{"text": "Tuned."}),
	}})
	w.listening()
	w.sayFrom("t1", "listen on 150 MHz", &leylinev1.ClientInfo{ClientId: "app_window", Kind: "app", Label: "Leyline"})
	turn := w.doneTurn()
	noRefusal(t, turn)
	if text := callNamed(turn, "tune").GetResultText(); !strings.Contains(text, "paused a terminal's channel on 146.520 MHz without take_over, since it was only listening; it stays paused") {
		t.Errorf("the tune's text: %s", text)
	}
}

// A snapshot from a terminal pauses another client's plain channel (here the app's), says whose,
// and hands the radio back afterwards.
func TestASnapshotHandsTheRadioBack(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("snapshot", map[string]any{"frequency": "150", "no_image": true}),
		line(map[string]any{"text": "One row."}),
	}})
	w.appClient()
	w.sayFrom("t1", "show me 150 MHz", userInfo)
	turn := w.doneTurn()
	noRefusal(t, turn)
	text := callNamed(turn, "snapshot").GetResultText()
	if !strings.Contains(text, "paused the app's channel on 146.520 MHz without take_over") ||
		!strings.Contains(text, "put the radio back on 146.520 MHz for the app's channel on 146.520 MHz") {
		t.Errorf("the snapshot's text: %s", text)
	}
	if hz := w.state().GetCaptures()[0].GetCenterHz(); hz != 146_520_000 {
		t.Errorf("the radio was not handed back: %d Hz", hz)
	}
}

// A decoder another client runs is not paused on the tools' own: the tune is refused, and the
// retry with take_over asks the user, naming the decoder.
func TestADecoderStillAsks(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("tune", map[string]any{"frequency": "150"}),
		toolLine("tune", map[string]any{"frequency": "150", "take_over": true}),
	}})
	w.decoding()
	w.sayFrom("t1", "listen on 150 MHz", userInfo)
	call := w.asking()
	if call.GetTool() != "tune" || !strings.Contains(call.GetReason(), "would pause") || !strings.Contains(call.GetReason(), "take_over takes it from them") {
		t.Errorf("the take-over: %v", call)
	}
	if first := w.last.GetTools()[0]; !first.GetIsError() {
		t.Errorf("the first tune was not refused: %v", first)
	}
}

// A recording on the app's own channel is not plain listening: the tune is refused and the retry
// with take_over asks, though the conversation is the app's.
func TestARecordingOnTheAppsChannelStillAsks(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("tune", map[string]any{"frequency": "150"}),
		toolLine("tune", map[string]any{"frequency": "150", "take_over": true}),
	}})
	app, ch := w.appClient()
	if _, err := w.client.Jobs.StartJob(w.t.Context(), &leylinev1.StartJobRequest{Config: &leylinev1.StartJobRequest_Record{Record: &leylinev1.RecordConfig{
		ChannelId: ch.GetChannelId(), DurationMs: 60_000,
	}}}); err != nil {
		t.Fatal(err)
	}
	w.sayFrom("t1", "listen on 150 MHz", app)
	call := w.asking()
	if call.GetTool() != "tune" || !strings.Contains(call.GetReason(), "take_over takes it from them") {
		t.Errorf("the take-over: %v", call)
	}
}

// take_over sent before any refusal is left out, so a call that needs nobody's say runs without a
// question.
func TestAnUnaskedTakeOverIsLeftOut(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{
		toolLine("tune", map[string]any{"frequency": "150", "take_over": true}),
		line(map[string]any{"text": "Tuned."}),
	}})
	app, _ := w.appClient()
	w.sayFrom("t1", "listen on 150 MHz", app)
	turn := w.doneTurn()
	noRefusal(t, turn)
	if args := callNamed(turn, "tune").GetArgumentsJson(); strings.Contains(args, "take_over") {
		t.Errorf("take_over was sent: %s", args)
	}
}

// Every tool the assistant is offered is classified in the gate's table, and every row the table
// names exists, so a tool added to the server cannot ship unclassified.
func TestEveryToolIsClassified(t *testing.T) {
	t.Parallel()
	w := startWorker(t, workerConfig{script: []string{line(map[string]any{"text": "ok"})}})
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	server, closeServer, err := cli.NewAssistantToolServer(ctx, w.sock, "conv_classified", nil, nil, w.stderr)
	if err != nil {
		t.Fatal(err)
	}
	defer closeServer()
	tools, err := assistant.NewTools(ctx, server, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tools.Close() }()
	var offered []string
	for _, d := range tools.Defs() {
		offered = append(offered, d.Name)
		if _, ok := assistant.ToolRows[d.Name]; !ok {
			t.Errorf("%s is not in assistant.ToolRows: say whether it runs or which rows make it ask", d.Name)
		}
	}
	for name, rows := range assistant.ToolRows {
		if !slices.Contains(offered, name) {
			t.Errorf("assistant.ToolRows names %s, which the server does not offer", name)
		}
		for _, r := range rows {
			if _, ok := assistant.RowClass(r); !ok {
				t.Errorf("%s names the row %q, which the gate does not have", name, r)
			}
		}
	}
}
