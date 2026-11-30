// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/words"
	"github.com/reflexive-labs/leysdr/go/pkg/bandplan"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// The monitor tool: `ley monitor` seen from an agent. It runs the same daemon job (MonitorConfig)
// and the same fold (watchBand), with the verb's three filters and their defaults, and returns
// the log `ley monitor --json` prints. It shares the radio as scan does (goesAhead): the user's
// own channel and plain listening are paused and handed back when the watch ends; a recording, a
// decoder or another job refuses, and take_over insists. A watch is bounded, at most five
// minutes, because a tool call holds the turn; what should happen for an hour is an automation.

// monitorToolMax bounds one watch: a turn waits for the call, and a longer watch is an
// automation's work.
const monitorToolMax = 300

func (srv *mcpServer) registerMonitorTool() {
	mcp.AddTool(srv.server, &mcp.Tool{
		Name: "monitor",
		Description: "Watch one band or range without sweeping for duration_s seconds and return the carriers that came and went: when each was first heard, how long it was held, how long it was actually on air, when during the watch, and its peak SNR (Jobs.StartJob(MonitorConfig) with the detections folded; ley monitor). " +
			"Unlike scan it parks one capture on the range, so it cannot miss a transmission that starts while it looks elsewhere; a range wider than one capture is refused. " +
			"The filters are ley monitor's: min_snr, min_hold_s and skirt_db, each off with 0; the text says what they hid. A carrier is a carrier, not a station or a protocol. " +
			"Owns the radio for the watch; refuses a radio somebody is recording or decoding on unless take_over is true. At most 300 s: for longer, or to come back later, make an automation. " +
			"Returns {job: Job, carriers: [...], hidden: {weak, brief, skirt}, watched_s}; carriers are the lines ley monitor --json prints.",
		Annotations: toolMutates,
	}, srv.monitor)
}

type monitorArgs struct {
	Range     string   `json:"range" jsonschema:"what to watch: a range such as 462.5M..462.75M, or a band name such as gmrs-462, 2m or noaa; a band wider than one capture (gmrs as a whole) is refused with its halves"`
	DurationS int      `json:"duration_s,omitempty" jsonschema:"how long to watch, 1 to 300 seconds (default 60)"`
	MinSNR    *float64 `json:"min_snr,omitempty" jsonschema:"leave out carriers whose peak was weaker than this many dB over the noise floor (default 8; 0 keeps every carrier heard)"`
	MinHoldS  float64  `json:"min_hold_s,omitempty" jsonschema:"leave out carriers held for less than this many seconds (default 0: keep even a brief key-up)"`
	SkirtDb   *float64 `json:"skirt_db,omitempty" jsonschema:"fold a carrier this many dB below a stronger one in the next channel into it, as its skirt (default 25; 0 lists them)"`
	Device    string   `json:"device,omitempty" jsonschema:"which radio: an id, id prefix or row number from list_devices (default: the daemon picks)"`
	TakeOver  bool     `json:"take_over,omitempty" jsonschema:"watch even when a recording, a decoder or another client's channel is on the radio; it is theirs again afterwards (default: false). Send it only after a refusal named who is using it"`
}

func (srv *mcpServer) monitor(ctx context.Context, _ *mcp.CallToolRequest, in monitorArgs) (*mcp.CallToolResult, any, error) {
	o := monitorOptions{minSNR: 8, skirtDb: 25, takeOver: in.TakeOver, device: in.Device}
	if lo, hi, rerr := parseRange(in.Range); rerr == nil {
		o.minHz, o.maxHz, o.rangeInput = lo, hi, in.Range
	} else if b, berr := bandplan.ResolveBand(in.Range); berr == nil {
		o.minHz, o.maxHz, o.rangeInput, o.parts = b.MinHz, b.MaxHz, b.Name, b.Parts
	} else {
		return nil, nil, fmt.Errorf("%w, and no band called %q; list_bands has the band names", rerr, in.Range)
	}
	switch {
	case in.DurationS == 0:
		o.forDur = 60 * time.Second
	case in.DurationS < 1 || in.DurationS > monitorToolMax:
		return nil, nil, fmt.Errorf("duration_s is 1 to %d; for longer, make an automation that monitors again when it wakes you", monitorToolMax)
	default:
		o.forDur = time.Duration(in.DurationS) * time.Second
	}
	if in.MinSNR != nil {
		o.minSNR = *in.MinSNR
	}
	if in.SkirtDb != nil {
		o.skirtDb = *in.SkirtDb
	}
	if in.MinHoldS < 0 || o.minSNR < 0 || o.skirtDb < 0 {
		return nil, nil, errors.New("min_snr, min_hold_s and skirt_db are 0 or more; 0 turns a filter off")
	}
	o.minHold = time.Duration(in.MinHoldS * float64(time.Second))

	app, _, _ := srv.toolApp()
	s, err := openSession(ctx, app)
	if err != nil {
		return nil, nil, toolError(err)
	}
	defer s.Close()
	s.proseToStderr = true
	if o.device != "" {
		d, derr := pickDevice(s.State, o.device)
		if derr != nil {
			return nil, nil, toolError(derr)
		}
		o.deviceID = d.DeviceId
	}
	var note string
	plan := func() *leylinev1.PlanRequest {
		return &leylinev1.PlanRequest{Request: &leylinev1.PlanRequest_Monitor{Monitor: &leylinev1.MonitorConfig{
			Range: &leylinev1.FrequencyRange{MinHz: o.minHz, MaxHz: o.maxHz}, DurationMs: o.forDur.Milliseconds(),
			DeviceId: o.deviceID, TakeOver: o.takeOver,
		}}}
	}
	if !o.takeOver {
		if ok, n := srv.goesAhead(ctx, plan()); ok {
			o.takeOver, note = true, n
		}
	}
	var started func(*leylinev1.Job) error
	if note != "" {
		started = func(job *leylinev1.Job) error { return srv.keepOnlyOurs(ctx, job.GetJobId()) }
	}
	w, err := watchBand(ctx, s, o, nil, started)
	if err != nil {
		return nil, nil, toolError(err)
	}
	if w.job.GetState() == leylinev1.JobState_FAILED {
		return nil, nil, errors.New(monitorToolFailure(w.job, o.parts))
	}
	text := monitorToolText(app, o, w) + note
	_, hidden := filterMonitorCarriers(w.order, w.carriers, o)
	raw, err := composite(map[string]any{
		"job":       w.job,
		"carriers":  monitorCarriersJSON(o, w.order, w.carriers, w.watched),
		"hidden":    map[string]int{"weak": hidden.weak, "brief": hidden.brief, "skirt": hidden.skirt},
		"watched_s": int(w.watched.Round(time.Second).Seconds()),
	})
	if err != nil {
		return nil, nil, err
	}
	return jsonResult(text, raw), nil, nil
}

// monitorToolText is the log as a result reads: the outcome first, in ley monitor's words, then
// the table, then what the filters hid, with the tool's own arguments as the remedy.
func monitorToolText(app *App, o monitorOptions, w *monitorWatch) string {
	rows, hidden := filterMonitorCarriers(w.order, w.carriers, o)
	var b strings.Builder
	over := units.FormatFrequency(o.minHz) + " to " + units.FormatFrequency(o.maxHz)
	if w.interrupted {
		b.WriteString("the watch was stopped early; this is what it heard until then.\n")
	}
	if len(rows) == 0 {
		if hidden.any() {
			fmt.Fprintf(&b, "%s heard on %s in %s, all filtered out (%s); min_snr: 0 and skirt_db: 0 show them.\n",
				words.Count(hiddenTotal(hidden), "carrier"), over, forPhrase(w.watched), hiddenReasons(hidden, o))
			return b.String()
		}
		fmt.Fprintf(&b, "nothing heard on %s in %s.\n", over, forPhrase(w.watched))
		return b.String()
	}
	best := strongestCarrier(rows)
	fmt.Fprintf(&b, "%s on %s over %s; strongest %s at %.0f dB.\n",
		words.Count(len(rows), "carrier"), over, forPhrase(w.watched), carrierLabel(best), best.peakSNR)
	ts := tableStyle(app)
	var table strings.Builder
	_, _ = printColumns(&table, ts, monitorColumns(ts, o, rows, w.carriers, w.watched), nil)
	b.WriteString(table.String())
	if hidden.any() {
		fmt.Fprintf(&b, "%s not shown (%s); min_snr: 0 and skirt_db: 0 show them.\n",
			words.Count(hiddenTotal(hidden), "carrier"), hiddenReasons(hidden, o))
	}
	return b.String()
}

// monitorToolFailure is monitorFailure with the tool's remedies in place of the verb's flags.
func monitorToolFailure(job *leylinev1.Job, parts []string) string {
	detail := job.GetStatusDetail()
	code := job.GetError().GetCode()
	if detail == "" {
		detail = job.GetError().GetMessage()
	}
	if code == "" {
		return detail
	}
	switch code {
	case leyline.CodeDeviceBusy:
		return detail + ". take_over: true watches anyway, and hands the radio back afterwards"
	case leyline.CodeInvalidArgument:
		detail = strings.ReplaceAll(detail, "ley scan", "the scan tool")
		if len(parts) > 0 {
			return detail + ". Watch one half at a time: " + strings.Join(parts, " or ")
		}
		if strings.Contains(detail, "scan tool") {
			return detail
		}
		return detail + ". The scan tool sweeps a span too wide for one capture"
	case leyline.CodeNoDevice, leyline.CodeFreqOutOfRange:
		return detail + ". list_devices lists what is here and what it can tune"
	}
	return detail + " [" + code + "]"
}
