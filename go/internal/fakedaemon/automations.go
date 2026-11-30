// SPDX-License-Identifier: Apache-2.0

package fakedaemon

import (
	"context"
	"fmt"
	"math"
	"slices"
	"sort"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// Automations as the daemon keeps them (automation.proto), without the clock:
// the fake checks a request, fills in the defaults and cancels, and never fires
// one. A carrier automation says where its watch would go (radio), shared,
// placed or waiting, as the daemon's allocator decides it, and nothing moves.
// The daemon's own tests cover the schedules, the wake and the radio.

const (
	automationDefaultLastsMs = 24 * 3_600_000
	automationMaxLastsMs     = 7 * 24 * 3_600_000
	automationMinEveryMs     = 60_000
	automationPerConv        = 8
)

type automationsSvc struct {
	leylinev1.UnimplementedAutomationsServer
	d *Daemon
}

// CreateAutomation implements Automations.
func (s automationsSvc) CreateAutomation(ctx context.Context, req *leylinev1.CreateAutomationRequest) (*leylinev1.Automation, error) {
	d := s.d
	ci := clientFrom(ctx)
	d.touchUnary(ci)
	if lerr := checkAutomation(req); lerr != nil {
		return nil, fail(ctx, lerr)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if req.GetConversationId() != "" {
		conv := d.talk.convs[req.GetConversationId()]
		if conv == nil {
			return nil, fail(ctx, errorf(leyline.CodeInvalidArgument, req.GetConversationId(),
				"there is no conversation called "+req.GetConversationId()))
		}
		if st := conv.conv.GetState(); st == leylinev1.ConversationState_CONVERSATION_ENDED || st == leylinev1.ConversationState_CONVERSATION_FAILED {
			return nil, fail(ctx, errorf(leyline.CodeFailedPrecondition, req.GetConversationId(),
				req.GetConversationId()+" has ended; an automation needs a conversation that is going on"))
		}
		held := 0
		for _, a := range d.automations {
			if a.GetConversationId() == req.GetConversationId() && a.GetState() == leylinev1.AutomationState_AUTOMATION_ACTIVE {
				held++
			}
		}
		if held >= automationPerConv {
			return nil, fail(ctx, errorf(leyline.CodeFailedPrecondition, req.GetConversationId(),
				req.GetConversationId()+" already has 8 active automations, the most a conversation holds; cancel one first"))
		}
	}
	now := time.Now().UnixNano()
	lasts := req.GetLastsMs()
	if lasts == 0 {
		lasts = automationDefaultLastsMs
	}
	maxFirings := req.GetMaxFirings()
	if maxFirings == 0 {
		maxFirings = 100
	}
	a := &leylinev1.Automation{
		AutomationId: newID("auto_"), Name: req.GetName(), CreatedBy: ci, CreatedAtNs: now,
		ConversationId: req.GetConversationId(), When: req.GetWhen(), Then: req.GetThen(),
		ExpiresAtNs: now + lasts*1_000_000, MaxFirings: maxFirings,
		State: leylinev1.AutomationState_AUTOMATION_ACTIVE,
	}
	switch k := req.GetWhen().GetSchedule().GetKind().(type) {
	case *leylinev1.Schedule_OnceAtNs:
		a.NextFireAtNs = k.OnceAtNs
	case *leylinev1.Schedule_EveryMs:
		a.NextFireAtNs = now + k.EveryMs*1_000_000
	}
	if c := req.GetWhen().GetCarrier(); c != nil {
		if lerr := d.carrierFitsLocked(c); lerr != nil {
			return nil, fail(ctx, lerr)
		}
		a.Radio = d.carrierRadioLocked(c, now)
	}
	d.automations[a.GetAutomationId()] = a
	return proto.Clone(a).(*leylinev1.Automation), nil
}

// carrierFitsLocked is the daemon's refusal of a carrier range wider than any radio here can
// watch in one capture: a monitor puts the band 10% of the span above the centre and analyses to
// 45%, so 0.35 of the fastest rate. With no radio here nothing is refused.
func (d *Daemon) carrierFitsLocked(c *leylinev1.CarrierTrigger) *leyline.Error {
	var widest uint64
	for _, dev := range d.devices {
		if c.GetDeviceId() != "" && dev.GetDeviceId() != c.GetDeviceId() {
			continue
		}
		for _, r := range dev.GetSampleRates() {
			widest = max(widest, r)
		}
	}
	if widest == 0 {
		return nil
	}
	width := c.GetRange().GetMaxHz() - c.GetRange().GetMinHz()
	if float64(width) <= 0.35*float64(widest) {
		return nil
	}
	return errorf(leyline.CodeInvalidArgument, "when", fmt.Sprintf(
		"band %.3f MHz wide is too wide to watch in one capture of %.1f MSPS; use ley scan, which sweeps",
		float64(width)/1e6, float64(widest)/1e6))
}

// carrierRadioLocked is where a carrier automation's monitor goes, as the daemon's
// allocateWatch decides it, without moving anything: a capture whose analysable window already
// holds the range is shared; else a radio nobody is using is taken; else it waits, saying who is
// using the radio. The fake never watches or fires.
func (d *Daemon) carrierRadioLocked(c *leylinev1.CarrierTrigger, now int64) *leylinev1.AutomationRadio {
	lo, hi := c.GetRange().GetMinHz(), c.GetRange().GetMaxHz()
	band := units.FormatFrequency(lo) + " to " + units.FormatFrequency(hi)
	r := &leylinev1.AutomationRadio{SinceNs: now, MonitorJobId: newID("job_")}
	model := func(deviceID string) string {
		if dev := d.devices[deviceID]; dev.GetModel() != "" {
			return dev.GetModel()
		}
		return "the radio"
	}
	caps := make([]*capture, 0, len(d.captures))
	for _, cp := range d.captures {
		caps = append(caps, cp)
	}
	sort.Slice(caps, func(i, j int) bool { return caps[i].CaptureId < caps[j].CaptureId })
	for _, cp := range caps {
		if (c.GetDeviceId() != "" && cp.DeviceId != c.GetDeviceId()) || d.sweeping == cp.DeviceId || cp.SampleRate == 0 {
			continue
		}
		if watchable(lo, hi, cp.CenterHz, cp.SampleRate) {
			r.State, r.Detail, r.CaptureId = leylinev1.AutomationRadio_HOLDING, "watching "+band+" on "+model(cp.DeviceId), cp.CaptureId
			return r
		}
	}
	shareReason := ""
	for _, cp := range caps {
		if (c.GetDeviceId() != "" && cp.DeviceId != c.GetDeviceId()) || d.sweeping == cp.DeviceId || cp.SampleRate == 0 {
			continue
		}
		words, why := d.shareLocked(cp, lo, hi)
		if words != "" {
			r.State, r.Detail, r.CaptureId = leylinev1.AutomationRadio_HOLDING, "watching "+band+" on "+model(cp.DeviceId)+", "+words, cp.CaptureId
			return r
		}
		if shareReason == "" {
			shareReason = why
		}
	}
	if shareReason != "" {
		r.State, r.Detail = leylinev1.AutomationRadio_WAITING, "waiting for a radio: "+shareReason+"; tries again every 5 s"
		return r
	}
	ids := make([]string, 0, len(d.devices))
	for id := range d.devices {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	reason := "no radio here can tune " + band
	for _, id := range ids {
		if c.GetDeviceId() != "" && id != c.GetDeviceId() {
			continue
		}
		who := d.listenerLocked(id)
		if who == "" {
			r.State, r.Detail = leylinev1.AutomationRadio_HOLDING, "watching "+band+" on "+model(id)
			return r
		}
		reason = who
	}
	r.State, r.Detail = leylinev1.AutomationRadio_WAITING, "waiting for a radio: "+reason+"; tries again every 5 s"
	return r
}

// listenerLocked is who is listening on the radio, in the daemon's words ("the app is listening
// on 462.625 MHz"), or empty when nobody is.
func (d *Daemon) listenerLocked(deviceID string) string {
	for _, cp := range d.captures {
		if cp.DeviceId != deviceID {
			continue
		}
		for _, ch := range d.channels {
			if ch.CaptureId != cp.CaptureId || ch.GetOwner().GetKind() == "job" {
				continue
			}
			who := map[string]string{"app": "the app", "cli": "a terminal", "mcp": "an agent"}[ch.GetOwner().GetKind()]
			if who == "" {
				who = "another client"
			}
			return fmt.Sprintf("%s is listening on %s", who, units.FormatFrequency(uint64(int64(cp.CenterHz)+ch.OffsetHz)))
		}
	}
	return ""
}

// shareLocked is the daemon's CapturePlanner.shareWatch at the capture's own rate (the fake never
// raises it, and keeps no recordings or IQ readers to stop a move): when somebody's channel is on
// the capture, the nearest centre on a 1 kHz grid that puts the range off the DC hole and keeps
// every channel within 45% of the rate of it. It moves the capture there, the channels keeping
// their frequencies as the daemon's do, and returns the detail's sharing words; or, when it
// cannot, why. Both are empty with nobody's channel on the capture.
func (d *Daemon) shareLocked(cp *capture, lo, hi uint64) (words, why string) {
	type need struct {
		hz       uint64
		bw       uint32
		whose    string
		listener string
	}
	var needs []need
	for _, ch := range d.channels {
		if ch.CaptureId != cp.CaptureId {
			continue
		}
		who := map[string]string{"app": "the app", "cli": "a terminal", "mcp": "an agent", "job": "another job"}[ch.GetOwner().GetKind()]
		if who == "" {
			who = "another client"
		}
		hz := uint64(int64(cp.CenterHz) + ch.OffsetHz)
		needs = append(needs, need{hz: hz, bw: ch.BandwidthHz, whose: who + "'s channel on " + units.FormatFrequency(hz), listener: who + " is listening on " + units.FormatFrequency(hz)})
	}
	if len(needs) == 0 {
		return "", ""
	}
	sort.Slice(needs, func(i, j int) bool { return needs[i].hz < needs[j].hz })
	dev := d.devices[cp.DeviceId]
	band := units.FormatFrequency(lo) + " to " + units.FormatFrequency(hi)
	if dev.GetDriver() == "file" {
		return "", fmt.Sprintf("%s plays a recording made at %s and cannot move, and a watch there cannot see %s", dev.GetModel(), units.FormatFrequency(cp.CenterHz), band)
	}
	fs := float64(cp.SampleRate)
	near, far := 0.05*fs, 0.45*fs
	windows := [][2]float64{{float64(hi) - far, float64(lo) - near}, {float64(hi) + near, float64(lo) + far}}
	best, bestD := uint64(0), math.Inf(1)
	for _, w := range windows {
		for _, n := range needs {
			reach := far - float64(n.bw)/2
			w[0], w[1] = math.Max(w[0], float64(n.hz)-reach), math.Min(w[1], float64(n.hz)+reach)
		}
		low, high := math.Ceil(w[0]/1000-1e-6)*1000, math.Floor(w[1]/1000+1e-6)*1000
		if low > high || low <= 0 || !inRange(dev, uint64(low)) {
			continue
		}
		at := math.Min(math.Max(float64(cp.CenterHz), low), high)
		if dist := math.Abs(at - float64(cp.CenterHz)); dist < bestD {
			best, bestD = uint64(at), dist
		}
	}
	if best == 0 {
		return "", fmt.Sprintf("%s, and %s and %s do not fit in one capture of %s at up to %.1f MSPS", needs[0].listener, band,
			units.FormatFrequency(needs[0].hz), dev.GetModel(), fs/1e6)
	}
	delta := int64(best) - int64(cp.CenterHz)
	cp.CenterHz = best
	cp.TuningGeneration++
	d.emit(byDaemon(), cp.Capture)
	whose := make([]string, 0, len(needs))
	for _, ch := range d.channels {
		if ch.CaptureId == cp.CaptureId {
			ch.OffsetHz -= delta
			d.emit(byDaemon(), ch)
		}
	}
	for _, n := range needs {
		if !slices.Contains(whose, n.whose) {
			whose = append(whose, n.whose)
		}
	}
	return "sharing the radio with " + strings.Join(whose, " and ") + "; moved the radio's centre to " + units.FormatFrequency(best) + " to fit both", ""
}

// watchable is the daemon's SessionCaptureAllocator.watchable: the whole range on one side of
// the centre, off the DC hole (5% of the rate) and inside the analysed edge (45%).
func watchable(lo, hi, centre, rate uint64) bool {
	fs := float64(rate)
	l, h := float64(lo)-float64(centre), float64(hi)-float64(centre)
	near, far := 0.05*fs, 0.45*fs
	return (l >= near && h <= far) || (h <= -near && l >= -far)
}

// KeepConversation registers an idle conversation under id, as the daemon keeps the one an
// assistant worker runs. A test hook: a worker test plays the daemon's half of the worker
// protocol itself, so its conversation was never started through StartConversation, and an
// automation needs one to wake.
func (d *Daemon) KeepConversation(id string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.talk.convs == nil {
		d.talk.convs = map[string]*fakeConversation{}
	}
	if d.talk.convs[id] != nil {
		return
	}
	now := time.Now().UnixNano()
	d.talk.convs[id] = &fakeConversation{
		conv:     &leylinev1.Conversation{ConversationId: id, State: leylinev1.ConversationState_CONVERSATION_IDLE, StartedAtNs: now, LastTurnAtNs: now},
		watchers: map[*convWatcher]struct{}{},
		grants:   map[string]string{},
	}
}

// checkAutomation is the daemon's refusals that need no state.
func checkAutomation(req *leylinev1.CreateAutomationRequest) *leyline.Error {
	invalid := func(target, msg string) *leyline.Error { return errorf(leyline.CodeInvalidArgument, target, msg) }
	if req.GetName() == "" {
		return invalid("name", "an automation needs a name")
	}
	if req.GetLastsMs() < 0 || req.GetLastsMs() > automationMaxLastsMs {
		return invalid("lasts_ms", "an automation lasts at most 7 days")
	}
	carrier := false
	switch w := req.GetWhen().GetKind().(type) {
	case *leylinev1.AutomationTrigger_Carrier:
		r := w.Carrier.GetRange()
		if r == nil || r.GetMaxHz() <= r.GetMinHz() {
			return invalid("when", "a carrier when needs a frequency range with max above min")
		}
		carrier = w.Carrier.GetEdge() != leylinev1.CarrierEdge_CARRIER_EDGE_DOWN
	case *leylinev1.AutomationTrigger_Record, *leylinev1.AutomationTrigger_Job:
	case *leylinev1.AutomationTrigger_Schedule:
		if lerr := checkSchedule(w.Schedule); lerr != nil {
			return lerr
		}
	default:
		return invalid("when", "an automation needs a when: a schedule, a carrier, a record or a job")
	}
	if len(req.GetThen()) == 0 {
		return invalid("then", "an automation needs something to do (then)")
	}
	wakes := false
	for _, act := range req.GetThen() {
		switch act.GetKind().(type) {
		case *leylinev1.AutomationAction_Wake:
			wakes = true
		case *leylinev1.AutomationAction_Listen, *leylinev1.AutomationAction_Record:
			if !carrier {
				return invalid("then", "listen and record act on a carrier coming up, so they need a carrier when")
			}
		case *leylinev1.AutomationAction_Note, *leylinev1.AutomationAction_Notify:
		default:
			return invalid("then", "the daemon cannot carry out this action; it knows wake, listen, record, note and notify")
		}
	}
	if wakes && req.GetConversationId() == "" {
		return invalid("conversation_id", "a wake needs the conversation it starts a turn in (conversation_id)")
	}
	return nil
}

func checkSchedule(sched *leylinev1.Schedule) *leyline.Error {
	invalid := func(target, msg string) *leyline.Error { return errorf(leyline.CodeInvalidArgument, target, msg) }
	switch k := sched.GetKind().(type) {
	case *leylinev1.Schedule_OnceAtNs:
		if k.OnceAtNs <= time.Now().UnixNano() {
			return invalid("when", "once_at_ns is in the past")
		}
	case *leylinev1.Schedule_EveryMs:
		if k.EveryMs < automationMinEveryMs {
			return invalid("when", "every_ms is at least 60000 (a minute)")
		}
	case *leylinev1.Schedule_DailyAtMinute:
		if k.DailyAtMinute >= 1440 {
			return invalid("when", "daily_at_minute is minutes after midnight, 0 to 1439")
		}
	case nil:
		return invalid("when", "the schedule says neither once_at_ns, every_ms nor daily_at_minute")
	}
	return nil
}

// ListAutomations implements Automations.
func (s automationsSvc) ListAutomations(ctx context.Context, _ *leylinev1.ListAutomationsRequest) (*leylinev1.ListAutomationsResponse, error) {
	d := s.d
	d.touchUnary(clientFrom(ctx))
	d.mu.Lock()
	defer d.mu.Unlock()
	out := make([]*leylinev1.Automation, 0, len(d.automations))
	for _, a := range d.automations {
		out = append(out, proto.Clone(a).(*leylinev1.Automation))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].GetCreatedAtNs() != out[j].GetCreatedAtNs() {
			return out[i].GetCreatedAtNs() > out[j].GetCreatedAtNs()
		}
		return out[i].GetAutomationId() > out[j].GetAutomationId()
	})
	return &leylinev1.ListAutomationsResponse{Automations: out}, nil
}

// GetAutomation implements Automations.
func (s automationsSvc) GetAutomation(ctx context.Context, req *leylinev1.AutomationRef) (*leylinev1.Automation, error) {
	d := s.d
	d.touchUnary(clientFrom(ctx))
	d.mu.Lock()
	defer d.mu.Unlock()
	a := d.automations[req.GetAutomationId()]
	if a == nil {
		return nil, fail(ctx, automationMissing(req.GetAutomationId()))
	}
	return proto.Clone(a).(*leylinev1.Automation), nil
}

// CancelAutomation implements Automations.
func (s automationsSvc) CancelAutomation(ctx context.Context, req *leylinev1.AutomationRef) (*leylinev1.Automation, error) {
	d := s.d
	ci := clientFrom(ctx)
	d.touchUnary(ci)
	d.mu.Lock()
	defer d.mu.Unlock()
	a := d.automations[req.GetAutomationId()]
	if a == nil {
		return nil, fail(ctx, automationMissing(req.GetAutomationId()))
	}
	if a.GetState() == leylinev1.AutomationState_AUTOMATION_ACTIVE {
		a.State = leylinev1.AutomationState_AUTOMATION_CANCELLED
		a.NextFireAtNs = 0
		a.PendingWake = nil
		a.Radio = nil
		a.Ended = &leylinev1.AutomationEnd{
			Reason: leylinev1.AutomationEnd_CANCELLED, Message: "cancelled by " + ci.GetKind() + " " + ci.GetLabel(),
			AtNs: time.Now().UnixNano(), By: ci,
		}
	}
	return proto.Clone(a).(*leylinev1.Automation), nil
}

func automationMissing(id string) *leyline.Error {
	return errorf(leyline.CodeInvalidArgument, id, "there is no automation called "+id+"; ListAutomations lists them")
}
