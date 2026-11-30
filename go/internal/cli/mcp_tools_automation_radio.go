// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"math"
	"net/url"
	"slices"
	"strings"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/words"
	"github.com/reflexive-labs/leysdr/go/pkg/bandplan"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// The radio side of create_automation (docs/plans/automation.md, AU-3 and AU-5): a `when` that is
// a carrier, a decoded record or a job, and the actions that act on what fired it (listen,
// record, note, notify). The daemon does the work in real time; this file turns the model's plain
// arguments into the trigger and the actions, and the daemon's automation back into words: what
// it waits for, whether it holds the radio or waits for it and why, what it has caught.

// channelHalfWidthHz is how far either side of one channel or frequency a carrier `when` given
// as that channel watches: half the 12.5 kHz step, so a neighbour 12.5 kHz away is not in it.
const channelHalfWidthHz = 6_250

// radioSettle bounds how long create_automation waits for a carrier automation's monitor to say
// whether it holds the radio or waits for it; the daemon places it within a few hundred ms.
const radioSettle = 3 * time.Second

type automationCarrierArgs struct {
	Range    string   `json:"range" jsonschema:"where to watch: a band name the plan knows (gmrs-462, gmrs-467, gmrs, 2m, murs-151, noaa; list_bands has them), a range such as 462.55M..462.725M, or one channel or frequency (ch18, calling, 462.625) for that channel alone. It must fit one capture of the radio; a band too wide for it is refused with the parts that fit"`
	MinSNRdB float64  `json:"min_snr_db,omitempty" jsonschema:"a carrier counts once its peak is this many dB over the noise floor (default 8)"`
	MinHoldS float64  `json:"min_hold_s,omitempty" jsonschema:"and once it has been heard for this many seconds (default 0: at the first sighting); 1 skips a key-up blip"`
	HangS    float64  `json:"hang_s,omitempty" jsonschema:"a carrier is down after this many seconds with no sighting (default 2)"`
	Exclude  []string `json:"exclude,omitempty" jsonschema:"ranges, channels or frequencies inside range to leave out, such as a birdie or a busy repeater: 462.6M..462.61M, ch20"`
	Edge     string   `json:"edge,omitempty" jsonschema:"when it fires: up when a carrier comes up (the default), down when it goes down (the over is over, and {held} says how long it lasted), or both (fires at up; the note and a wake also hear the down edge, which is not another firing). listen and record need up or both"`
	Device   string   `json:"device,omitempty" jsonschema:"which radio: an id, id prefix or row number from list_devices (default: the daemon picks)"`
}

type automationRecordArgs struct {
	DecoderJob string   `json:"decoder_job,omitempty" jsonschema:"one decode job's records: its id (job_...) from start_decode_job, watch or list_jobs"`
	Protocol   string   `json:"protocol,omitempty" jsonschema:"or the records of every decode job of this protocol, a decoder name from list_decoders (aprs, ais, adsb, same). It matches only while such a decoder runs; the automation starts none"`
	Where      []string `json:"where,omitempty" jsonschema:"field tests as watch takes them, each field=value, field!=value, field~value, field>value, field>=value, field<value or field<=value; all must pass (default: every record matches)"`
	County     []string `json:"county,omitempty" jsonschema:"county codes a SAME alert must name, as watch takes them"`
	Near       string   `json:"near,omitempty" jsonschema:"records from around a point: LAT,LON (needs radius)"`
	Radius     string   `json:"radius,omitempty" jsonschema:"how far around near: 10km, 500m, 5nm, 3mi"`
}

type automationJobArgs struct {
	Job    string   `json:"job,omitempty" jsonschema:"one job, by its id (job_...)"`
	Kind   string   `json:"kind,omitempty" jsonschema:"or every job of this kind: scan, decode, record or monitor"`
	States []string `json:"states,omitempty" jsonschema:"the states that fire it: completed, cancelled, failed, running, degraded (default: completed, cancelled and failed, that is, when it ends)"`
}

// automationRadio is what a radio `when` came to: the trigger, and for a carrier the name the
// model gave and the parts of a band too wide for one capture.
type automationRadio struct {
	trigger *leylinev1.AutomationTrigger
	label   string
	parts   []string
}

// radioTrigger builds the radio `when` the model gave, or nil with none.
func (srv *mcpServer) radioTrigger(ctx context.Context, w automationWhenArgs) (*automationRadio, []string, error) {
	var kinds []string
	var out *automationRadio
	if w.Carrier != nil {
		kinds = append(kinds, "carrier")
		c, label, parts, err := srv.carrierTrigger(ctx, w.Carrier)
		if err != nil {
			return nil, nil, err
		}
		out = &automationRadio{trigger: &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Carrier{Carrier: c}}, label: label, parts: parts}
	}
	if w.Record != nil {
		kinds = append(kinds, "record")
		r, err := srv.recordTrigger(ctx, w.Record)
		if err != nil {
			return nil, nil, err
		}
		out = &automationRadio{trigger: &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Record{Record: r}}}
	}
	if w.Job != nil {
		kinds = append(kinds, "job")
		j, err := jobTrigger(w.Job)
		if err != nil {
			return nil, nil, err
		}
		out = &automationRadio{trigger: &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Job{Job: j}}}
	}
	return out, kinds, nil
}

func (srv *mcpServer) carrierTrigger(ctx context.Context, in *automationCarrierArgs) (*leylinev1.CarrierTrigger, string, []string, error) {
	if strings.TrimSpace(in.Range) == "" {
		return nil, "", nil, errors.New("carrier needs range: a band name such as gmrs-462, a range such as 462.55M..462.725M, or a channel such as ch18")
	}
	lo, hi, label, parts, err := watchRange(in.Range)
	if err != nil {
		return nil, "", nil, err
	}
	if in.MinSNRdB < 0 || in.MinHoldS < 0 || in.HangS < 0 {
		return nil, "", nil, errors.New("min_snr_db, min_hold_s and hang_s are 0 or more")
	}
	c := &leylinev1.CarrierTrigger{
		Range:     &leylinev1.FrequencyRange{MinHz: lo, MaxHz: hi},
		MinSnrDb:  in.MinSNRdB,
		MinHoldMs: uint32(math.Round(in.MinHoldS * 1000)),
		HangMs:    uint32(math.Round(in.HangS * 1000)),
	}
	switch strings.ToLower(strings.TrimSpace(in.Edge)) {
	case "", "up":
	case "down":
		c.Edge = leylinev1.CarrierEdge_CARRIER_EDGE_DOWN
	case "both":
		c.Edge = leylinev1.CarrierEdge_CARRIER_EDGE_BOTH
	default:
		return nil, "", nil, fmt.Errorf("edge %q is up, down or both", in.Edge)
	}
	for _, ex := range in.Exclude {
		elo, ehi, _, _, err := watchRange(ex)
		if err != nil {
			return nil, "", nil, fmt.Errorf("exclude: %w", err)
		}
		if ehi < lo || elo > hi {
			return nil, "", nil, fmt.Errorf("exclude %s is outside range %s, so it leaves nothing out", ex, in.Range)
		}
		c.Exclude = append(c.Exclude, &leylinev1.FrequencyRange{MinHz: elo, MaxHz: ehi})
	}
	if in.Device != "" {
		st, err := srv.client.Control.GetState(ctx, &leylinev1.GetStateRequest{})
		if err != nil {
			return nil, "", nil, toolError(srv.app.notRunning(err))
		}
		d, err := pickDevice(st, in.Device)
		if err != nil {
			return nil, "", nil, toolError(err)
		}
		c.DeviceId = d.DeviceId
	}
	return c, label, parts, nil
}

// watchRange reads where a carrier `when` watches, as monitor's range does, and one channel or
// frequency besides: a range, a band (with the parts of a group), a preset or a frequency.
func watchRange(s string) (lo, hi uint64, label string, parts []string, err error) {
	s = strings.TrimSpace(s)
	if lo, hi, rerr := parseRange(s); rerr == nil {
		return lo, hi, s, nil, nil
	}
	if b, berr := bandplan.ResolveBand(s); berr == nil {
		return b.MinHz, b.MaxHz, b.Name, b.Parts, nil
	}
	if p, perr := bandplan.ResolvePreset(s); perr == nil {
		return p.Hz - channelHalfWidthHz, p.Hz + channelHalfWidthHz, p.Name, nil, nil
	}
	if hz, ferr := units.ParseFrequency(s); ferr == nil && hz > channelHalfWidthHz {
		return hz - channelHalfWidthHz, hz + channelHalfWidthHz, units.FormatFrequency(hz), nil, nil
	}
	return 0, 0, "", nil, fmt.Errorf("%q is neither a band (list_bands), a range such as 462.55M..462.725M, a channel (list_presets) nor a frequency", s)
}

func (srv *mcpServer) recordTrigger(ctx context.Context, in *automationRecordArgs) (*leylinev1.RecordTrigger, error) {
	job, protocol := strings.TrimSpace(in.DecoderJob), strings.TrimSpace(in.Protocol)
	switch {
	case job != "" && protocol != "":
		return nil, errors.New("record takes decoder_job or protocol, not both")
	case job == "" && protocol == "":
		return nil, errors.New("record needs decoder_job (one decode job's id) or protocol (every decoder of that protocol, such as aprs)")
	}
	if protocol != "" {
		if name, _, rerr := srv.client.ResolveDecoder(ctx, protocol); rerr == nil {
			protocol = name
		}
	}
	pred, _, err := buildPredicate(in.Where, in.County, in.Near, in.Radius, nil)
	if err != nil {
		return nil, toolError(err)
	}
	return &leylinev1.RecordTrigger{JobId: job, Protocol: protocol, Predicate: pred}, nil
}

func jobTrigger(in *automationJobArgs) (*leylinev1.JobTrigger, error) {
	job, kind := strings.TrimSpace(in.Job), strings.ToLower(strings.TrimSpace(in.Kind))
	switch {
	case job != "" && kind != "":
		return nil, errors.New("job takes job or kind, not both")
	case job == "" && kind == "":
		return nil, errors.New("job needs job (one job's id) or kind (scan, decode, record or monitor)")
	case kind != "" && !slices.Contains([]string{"scan", "decode", "record", "monitor"}, kind):
		return nil, fmt.Errorf("kind %q is scan, decode, record or monitor", in.Kind)
	}
	t := &leylinev1.JobTrigger{JobId: job, Kind: kind}
	for _, s := range in.States {
		st, ok := map[string]leylinev1.JobState{
			"completed": leylinev1.JobState_COMPLETED, "cancelled": leylinev1.JobState_CANCELLED, "failed": leylinev1.JobState_FAILED,
			"running": leylinev1.JobState_RUNNING, "degraded": leylinev1.JobState_DEGRADED,
		}[strings.ToLower(strings.TrimSpace(s))]
		if !ok {
			return nil, fmt.Errorf("state %q is completed, cancelled, failed, running or degraded", s)
		}
		t.States = append(t.States, st)
	}
	return t, nil
}

// automationActions builds then. A wake carries the note; listen and record act on a carrier
// coming up, so they need a carrier `when` that fires on the up edge.
func automationActions(then []automationActionArgs, note string, when *leylinev1.AutomationTrigger) ([]*leylinev1.AutomationAction, bool, error) {
	if len(then) == 0 {
		then = []automationActionArgs{{Action: "wake"}}
	}
	carrier := when.GetCarrier()
	upEdge := carrier != nil && carrier.GetEdge() != leylinev1.CarrierEdge_CARRIER_EDGE_DOWN
	var out []*leylinev1.AutomationAction
	seen := map[string]bool{}
	wakes := false
	for _, a := range then {
		act := strings.ToLower(strings.TrimSpace(a.Action))
		if seen[act] {
			return nil, false, fmt.Errorf("then has %s twice; each action is listed once", act)
		}
		seen[act] = true
		switch act {
		case "wake":
			wakes = true
			out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Wake{Wake: &leylinev1.WakeAction{Note: note}}})
		case "listen", "record":
			switch {
			case carrier == nil:
				return nil, false, fmt.Errorf("%s acts on a carrier coming up, so it needs when: {carrier: ...}", act)
			case !upEdge:
				return nil, false, fmt.Errorf("%s acts on a carrier coming up, so it needs edge up or both, not down", act)
			}
			if act == "listen" {
				l := &leylinev1.ListenAction{}
				switch strings.ToLower(strings.TrimSpace(a.Policy)) {
				case "", "first":
				case "strongest":
					l.Policy = leylinev1.ListenPolicy_LISTEN_STRONGEST
				default:
					return nil, false, fmt.Errorf("listen's policy %q is first or strongest", a.Policy)
				}
				out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Listen{Listen: l}})
				continue
			}
			if a.HangS < 0 {
				return nil, false, errors.New("record's hang_s is 0 or more")
			}
			out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Record{Record: &leylinev1.RecordAction{
				HangMs: uint32(math.Round(a.HangS * 1000)),
			}}})
		case "note":
			name := strings.TrimPrefix(strings.TrimSpace(a.Name), "ley://notes/")
			if name == "" {
				return nil, false, errors.New("note needs name: the note to add a line to, such as gmrs-log.md")
			}
			if strings.ContainsAny(a.Template, "\r\n") {
				return nil, false, errors.New("a note's template is one line; each firing adds one")
			}
			out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Note{Note: &leylinev1.NoteAction{Name: name, Template: a.Template}}})
		case "notify":
			n, err := notifyAction(a.To)
			if err != nil {
				return nil, false, err
			}
			out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Notify{Notify: n}})
		default:
			return nil, false, fmt.Errorf("%q is not an action; then takes wake, listen, record, note and notify", a.Action)
		}
	}
	if wakes && strings.TrimSpace(note) == "" {
		return nil, false, errors.New("note is required with a wake: what you will read when it wakes you, written to be followed with nobody to ask")
	}
	return out, wakes, nil
}

// notifyAction reads notify's to: macos, or webhook:URL with an http(s) URL. A shell hook is not
// an action an automation has.
func notifyAction(to string) (*leylinev1.NotifyAction, error) {
	to = strings.TrimSpace(to)
	scheme, rest, _ := strings.Cut(to, ":")
	switch strings.ToLower(strings.TrimSpace(scheme)) {
	case "macos", "macos_notification", "notification":
		return &leylinev1.NotifyAction{Target: &leylinev1.NotifyAction_MacosNotification{MacosNotification: true}}, nil
	case "webhook":
		u, err := url.Parse(strings.TrimSpace(rest))
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return nil, fmt.Errorf("notify's webhook needs an http or https URL, as webhook:https://example.org/hook")
		}
		return &leylinev1.NotifyAction{Target: &leylinev1.NotifyAction_Webhook{Webhook: u.String()}}, nil
	case "shell":
		return nil, errors.New("an automation has no shell notifier: it would run a command with what came over the air. notify takes macos or webhook:URL")
	}
	return nil, errors.New("notify needs to: macos (a notification on this Mac) or webhook:URL")
}

// tooWide rewrites the daemon's refusal of a carrier range wider than one capture: what fits, in
// the tool's words, with the parts of a band that has them.
func tooWide(err error, label string, parts []string, lo, hi uint64) error {
	le := leyline.FromStatus(err)
	if le.Code != leyline.CodeInvalidArgument || !strings.Contains(le.Message, "too wide") {
		return nil
	}
	msg := le.Message
	if i := strings.Index(msg, "; use ley scan"); i > 0 {
		msg = msg[:i]
	}
	what := label
	if what == "" {
		what = units.FormatFrequency(lo) + " to " + units.FormatFrequency(hi)
	}
	var b strings.Builder
	fmt.Fprintf(&b, "%s (%s to %s) is too wide for one watch: the daemon says the %s. ",
		what, units.FormatFrequency(lo), units.FormatFrequency(hi), msg)
	if len(parts) > 0 {
		fmt.Fprintf(&b, "Its parts each fit: %s. Make one automation per part you want watched; with one radio they cannot all hold it at once, so pick the part the user means", strings.Join(parts, " and "))
		if slices.Contains(parts, "gmrs-462") {
			b.WriteString(" (gmrs-462 carries the simplex channels and the repeater outputs, which is where traffic is heard)")
		}
		b.WriteString(".")
	} else {
		b.WriteString("Give a narrower range or one band inside it; the scan tool sweeps a wide span, but only while a turn waits for it.")
	}
	return errors.New(b.String())
}

// settleRadio waits a moment for a carrier automation's monitor to hold the radio or to say why
// it waits, and returns the automation as it then is.
func (srv *mcpServer) settleRadio(ctx context.Context, a *leylinev1.Automation) *leylinev1.Automation {
	if a.GetWhen().GetCarrier() == nil {
		return a
	}
	deadline := time.Now().Add(radioSettle)
	for time.Now().Before(deadline) {
		if r := a.GetRadio(); r != nil && r.GetDetail() != "" && r.GetDetail() != "starting" {
			return a
		}
		select {
		case <-ctx.Done():
			return a
		case <-time.After(100 * time.Millisecond):
		}
		got, err := srv.client.Automations.GetAutomation(ctx, &leylinev1.AutomationRef{AutomationId: a.GetAutomationId()})
		if err != nil {
			return a
		}
		a = got
	}
	return a
}

// radioWords is a carrier automation's hold on the radio in a sentence: watching now, sharing
// with whom and what the daemon moved to fit both (its detail says so: "…, sharing the radio with
// the app's channel on 462.625 MHz; moved the radio's centre to 462.417 MHz to fit both"), or
// waiting and why, and that nothing of the user's was paused for it. Empty for any other `when`
// and for one that has ended.
func (srv *mcpServer) radioWords(st *leylinev1.GetStateResponse, a *leylinev1.Automation, now time.Time) string {
	r := a.GetRadio()
	if a.GetWhen().GetCarrier() == nil || a.GetState() != leylinev1.AutomationState_AUTOMATION_ACTIVE {
		return ""
	}
	// "now" for a state just reached (the create's result), the time it began for an older one.
	since := " now"
	if at := time.Unix(0, r.GetSinceNs()); r.GetSinceNs() != 0 && now.Sub(at) > time.Minute {
		since = " since " + clockOrDate(at, now)
	}
	switch {
	case r == nil || r.GetDetail() == "" || r.GetDetail() == "starting":
		return "it is starting its watch of the radio; list_automations says when it holds it."
	case r.GetState() == leylinev1.AutomationRadio_HOLDING:
		// The daemon names who it shares with when it moved the radio for them; the names are
		// said here from the state as it is now, so the user's own channel reads as theirs.
		head, shared, moved := strings.Cut(r.GetDetail(), ", sharing the radio with ")
		s := head + since
		others := srv.sharers(st, r.GetCaptureId(), a.GetAutomationId())
		switch {
		case moved:
			names, what, _ := strings.Cut(shared, "; ")
			if len(others) > 0 {
				names = joinAnd(others)
			}
			s += ", sharing the radio with " + names
			if what != "" {
				s += "; " + what
			}
		case len(others) > 0:
			s += ", sharing the radio with " + joinAnd(others) + "; nothing was moved for it"
		}
		return s + "."
	}
	why := r.GetDetail()
	why = strings.TrimPrefix(why, "waiting for a radio: ")
	if i := strings.Index(why, "; tries again every"); i > 0 {
		why = why[:i]
	}
	s := "waiting for the radio" + strings.TrimSuffix(since, " now") + ": " + srv.yoursIn(st, why)
	return s + "; it starts watching on its own when the radio is free, and nothing of yours was paused for it."
}

// sharers are the people's channels on the capture a holding automation shares, by whose.
func (srv *mcpServer) sharers(st *leylinev1.GetStateResponse, captureID, self string) []string {
	var out []string
	for _, c := range st.GetCaptures() {
		if c.GetCaptureId() != captureID {
			continue
		}
		for _, cl := range c.GetClaims() {
			if cl.GetKind() != leylinev1.ClaimKind_CLAIM_CHANNEL || cl.GetHolder().GetKind() == "job" || cl.GetHolder().GetClientId() == self {
				continue
			}
			out = appendOnce(out, srv.whose(st, cl))
		}
	}
	return out
}

// whose names a claim as claimName does, the user's own as "your".
func (srv *mcpServer) whose(st *leylinev1.GetStateResponse, cl *leylinev1.Claim) string {
	name := claimName(st, cl)
	if srv.user != nil {
		if u := srv.user(); u.GetClientId() != "" && cl.GetHolder().GetClientId() == u.GetClientId() {
			if _, rest, ok := strings.Cut(name, "'s "); ok {
				return "your " + rest
			}
		}
	}
	return name
}

// yoursIn turns the daemon's "the app is listening on …" into "you are listening in the app on
// …" when the app is where the user is.
func (srv *mcpServer) yoursIn(_ *leylinev1.GetStateResponse, why string) string {
	if srv.user == nil {
		return why
	}
	u := srv.user()
	switch u.GetKind() {
	case "app":
		return strings.Replace(why, "the app is listening", "you are listening in the app", 1)
	case "cli":
		return strings.Replace(why, "a terminal is listening", "your terminal is listening", 1)
	}
	return why
}

// automationWhenProse is a `when` as a sentence's clause: "when a carrier comes up in …".
func automationWhenProse(w *leylinev1.AutomationTrigger) string {
	switch k := w.GetKind().(type) {
	case *leylinev1.AutomationTrigger_Carrier:
		c := k.Carrier
		edge := "comes up"
		switch c.GetEdge() {
		case leylinev1.CarrierEdge_CARRIER_EDGE_DOWN:
			edge = "goes down"
		case leylinev1.CarrierEdge_CARRIER_EDGE_BOTH:
			edge = "comes up (and again when it goes down)"
		}
		snr := c.GetMinSnrDb()
		if snr == 0 {
			snr = 8
		}
		where := units.FormatFrequency(c.GetRange().GetMinHz()) + " to " + units.FormatFrequency(c.GetRange().GetMaxHz())
		if c.GetBand() != "" {
			where += " (" + c.GetBand() + ")"
		}
		s := fmt.Sprintf("when a carrier %s in %s at %s dB or more", edge, where, trimZeros(snr))
		if h := c.GetMinHoldMs(); h > 0 {
			s += fmt.Sprintf(", held %s s", trimZeros(float64(h)/1000))
		}
		if n := len(c.GetExclude()); n > 0 {
			var ex []string
			for _, r := range c.GetExclude() {
				ex = append(ex, units.FormatFrequency(r.GetMinHz())+" to "+units.FormatFrequency(r.GetMaxHz()))
			}
			s += ", leaving out " + strings.Join(ex, " and ")
		}
		return s
	case *leylinev1.AutomationTrigger_Record:
		r := k.Record
		from := "any decoder"
		switch {
		case r.GetJobId() != "":
			from = "the decode job " + r.GetJobId()
		case r.GetProtocol() != "":
			from = "a " + r.GetProtocol() + " decoder"
			if strings.ContainsRune("aeiou", rune(strings.ToLower(r.GetProtocol())[0])) {
				from = "an " + r.GetProtocol() + " decoder"
			}
		}
		if n := len(r.GetPredicate().GetAll()); n > 0 {
			return fmt.Sprintf("when a record from %s passes its %s", from, words.Count(n, "test"))
		}
		return "when a record comes from " + from
	case *leylinev1.AutomationTrigger_Job:
		return "when " + automationWhen(w)
	}
	return automationWhen(w)
}

// automationThenProse is what it does, in order, for a sentence.
func automationThenProse(a *leylinev1.Automation) string {
	var parts []string
	for _, act := range a.GetThen() {
		switch k := act.GetKind().(type) {
		case *leylinev1.AutomationAction_Wake:
			parts = append(parts, "it wakes this conversation")
		case *leylinev1.AutomationAction_Listen:
			p := "the first carrier up holds it until it drops"
			if k.Listen.GetPolicy() == leylinev1.ListenPolicy_LISTEN_STRONGEST {
				p = "a stronger carrier takes it over"
			}
			parts = append(parts, "it listens to the carrier on your channel when you have one on that radio, else on a channel of its own ("+p+")")
		case *leylinev1.AutomationAction_Record:
			hang := k.Record.GetHangMs()
			if hang == 0 {
				hang = 500
			}
			parts = append(parts, fmt.Sprintf("it records the carrier until %s s after it drops", trimZeros(float64(hang)/1000)))
		case *leylinev1.AutomationAction_Note:
			parts = append(parts, fmt.Sprintf("it adds a line to the note %s (ley://notes/%s)", k.Note.GetName(), k.Note.GetName()))
		case *leylinev1.AutomationAction_Notify:
			if u := k.Notify.GetWebhook(); u != "" {
				parts = append(parts, "it sends the event to "+u)
			} else {
				parts = append(parts, "it posts a notification on this Mac")
			}
		}
	}
	if len(parts) == 0 {
		return "it does nothing"
	}
	return strings.Join(parts, ", ")
}

// automationRecordings are the recordings the automation's record action made that are still on
// disk, as ley://recordings ids oldest first, and the ones running now. The daemon lists the ones
// it kept on the automation (recording_ids), which outlive their jobs; an automation kept before
// that field has none listed, so its recordings are also looked for among the record jobs the
// daemon still lists as the automation's (a job is the automation's when the automation made it:
// created_by is its id). With no recordings list to check against (recs nil) the listed ids are
// given as they are.
func automationRecordings(st *leylinev1.GetStateResponse, recs []*leylinev1.Resource, a *leylinev1.Automation) (made, running []string) {
	running = slices.Clone(a.GetRadio().GetRecordJobIds())
	onDisk := map[string]bool{}
	for _, r := range recs {
		onDisk[r.GetUri()] = true
	}
	for _, uri := range a.GetRecordingIds() {
		if (recs == nil || onDisk[uri]) && !slices.Contains(made, uri) {
			made = append(made, uri)
		}
	}
	jobs := map[string]bool{}
	for _, j := range st.GetJobs() {
		if j.GetRecord() != nil && j.GetCreatedBy().GetClientId() == a.GetAutomationId() {
			jobs[j.GetJobId()] = true
		}
	}
	for _, id := range running {
		jobs[id] = true
	}
	for _, r := range recs {
		id := r.GetOriginatingJobId()
		if id == "" {
			id = strings.TrimPrefix(r.GetUri(), "ley://recordings/")
		}
		uri := "ley://recordings/" + id
		if jobs[id] && !slices.Contains(running, id) && !slices.Contains(made, uri) {
			made = append(made, uri)
		}
	}
	return made, running
}

// automationProse is one automation in words for list_automations and cancel_automation: what it
// waits for and does, its state and the radio, the firings, the recordings and the note.
func (srv *mcpServer) automationProse(st *leylinev1.GetStateResponse, recs []*leylinev1.Resource, a *leylinev1.Automation, now time.Time) string {
	var b strings.Builder
	when := automationWhenProse(a.GetWhen())
	if a.GetWhen().GetSchedule() != nil {
		when = automationWhen(a.GetWhen())
	}
	fmt.Fprintf(&b, "%q (%s), %s: %s, %s.\n", a.GetName(), a.GetAutomationId(), automationStateWord(a), when, automationThenProse(a))
	switch a.GetState() {
	case leylinev1.AutomationState_AUTOMATION_ACTIVE:
		if r := srv.radioWords(st, a, now); r != "" {
			b.WriteString("  radio: " + r + "\n")
		}
		if radio := a.GetRadio(); len(radio.GetCarriers()) > 0 {
			var up []string
			for _, c := range radio.GetCarriers() {
				s := units.FormatFrequency(c.GetCenterHz())
				if c.GetChannel() != "" {
					s += " (" + c.GetChannel() + ")"
				}
				up = append(up, fmt.Sprintf("%s at %.0f dB", s, c.GetPeakSnrDb()))
			}
			fmt.Fprintf(&b, "  up now: %s", strings.Join(up, ", "))
			if hz := radio.GetListenHz(); hz != 0 {
				fmt.Fprintf(&b, "; listening on %s", units.FormatFrequency(hz))
			}
			b.WriteString("\n")
		}
		if a.GetPendingWake() != nil {
			fmt.Fprintf(&b, "  a wake waits for this conversation with %s\n", words.Count(len(a.GetPendingWake().GetEvents()), "event"))
		}
	default:
		if e := a.GetEnded(); e.GetMessage() != "" {
			fmt.Fprintf(&b, "  ended %s: %s\n", clockOrDate(time.Unix(0, e.GetAtNs()), now), e.GetMessage())
		}
	}
	switch n := a.GetFirings(); n {
	case 0:
		fmt.Fprintf(&b, "  it has not fired yet (at most %d times)", a.GetMaxFirings())
	default:
		fmt.Fprintf(&b, "  fired %s (at most %d), last at %s", words.Count(int(n), "time"), a.GetMaxFirings(),
			clockOrDate(time.Unix(0, a.GetLastFiredAtNs()), now))
		if s := a.GetLastResult().GetSummary(); s != "" {
			fmt.Fprintf(&b, ": %s", s)
		}
	}
	if next := a.GetNextFireAtNs(); next != 0 {
		fmt.Fprintf(&b, "; next at %s", clockOrDate(time.Unix(0, next), now))
	}
	if a.GetState() == leylinev1.AutomationState_AUTOMATION_ACTIVE {
		fmt.Fprintf(&b, "; it expires %s", clockOrDate(time.Unix(0, a.GetExpiresAtNs()), now))
	}
	b.WriteString(".\n")
	made, running := automationRecordings(st, recs, a)
	if len(running) > 0 {
		fmt.Fprintf(&b, "  recording now: %s\n", strings.Join(running, ", "))
	}
	if len(made) > 0 {
		fmt.Fprintf(&b, "  recordings it made: %s (get_recording reads each)\n", strings.Join(made, ", "))
	}
	for _, act := range a.GetThen() {
		if n := act.GetNote(); n != nil {
			fmt.Fprintf(&b, "  note: ley://notes/%s (read_note reads it)\n", n.GetName())
		}
	}
	return b.String()
}

// radioContext is the daemon's state and its recordings, which the words above read; either may
// be empty when the daemon could not be asked, and the words say less. The recordings are nil
// only then, and an empty list when the daemon has none.
func (srv *mcpServer) radioContext(ctx context.Context) (*leylinev1.GetStateResponse, []*leylinev1.Resource) {
	st, err := srv.client.Control.GetState(ctx, &leylinev1.GetStateRequest{})
	if err != nil {
		st = &leylinev1.GetStateResponse{}
	}
	res, err := srv.client.Resources.ListResources(ctx, &leylinev1.ListResourcesRequest{Kind: leylinev1.ResourceKind_RECORDING})
	if err != nil {
		return st, nil
	}
	return st, append([]*leylinev1.Resource{}, res.GetResources()...)
}
