// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// The automation tools (automation.proto; docs/plans/automation.md, AU-5): the assistant makes a
// rule the daemon carries out on its own, lists them and cancels them. They are on the
// assistant's server alone: a wake starts a turn in the worker's own conversation, which is never
// a parameter, and every automation the assistant makes belongs to that conversation, which is
// how list_automations and the gate know it as the assistant's own. An agent on `ley mcp` has no
// conversation.
//
// `when` is a schedule (at, in_minutes, every_minutes, daily_at) or a radio event (carrier,
// record, job: mcp_tools_automation_radio.go); `then` is a list of {action, ...}, each action's
// fields beside it.

// AutomationLongHours is how long an automation may last before making one asks the user
// (assistant.RowLongAutomation reads the same argument).
const AutomationLongHours = 24

// automationMaxHours is the daemon's limit: an automation lasts at most 7 days.
const automationMaxHours = 7 * 24

func (srv *mcpServer) registerAutomationTools() {
	mcp.AddTool(srv.server, &mcp.Tool{
		Name: "create_automation",
		Description: "Make an automation: a rule the daemon keeps and carries out itself, in real time, with nobody connected, until it expires (Automations.CreateAutomation; ley automations). " +
			"when is exactly one of: a schedule, at (once, at a local HH:MM or an RFC 3339 time), in_minutes (once, that many minutes from now), every_minutes (repeatedly, at least 1; the first firing is one interval from now) or daily_at (each day at a local HH:MM); " +
			"or a radio event: carrier (a carrier coming up or going down in a band, range or channel; the daemon watches it for as long as the automation lives, yields the radio to a person who tunes it elsewhere, and comes back), record (a decoded record passing watch's filters) or job (a job reaching a state). " +
			"then is what it does each time, in order, each action once: wake (start a turn in this conversation with your note; the default), listen (put the listening channel on the carrier: the user's when they have one on that radio, else one of its own), record (record the carrier until it drops), note (add one line to a note from a template), notify (macos, or webhook:URL, which sends each event off this machine and asks the user first). listen and record need a carrier that fires on its up edge. " +
			"Something to catch as it happens is the daemon's to do: a carrier with listen, record and note needs no wake; add one only when judgment is needed, and expect several events folded into one wake. " +
			"It lasts lasts_hours (default 24, at most 168; longer than 24 asks the user) and fires at most max_firings times (default 100). At most 8 active automations per conversation, and they end if this conversation is ended or deleted. " +
			"The text says whether a carrier automation is watching now or waiting for the radio, and why. Returns the Automation.",
		Annotations: toolMutates,
	}, srv.createAutomation)
	mcp.AddTool(srv.server, &mcp.Tool{
		Name:        "list_automations",
		Description: "The automations this conversation made, newest first, each in words: what it waits for and does, whether a carrier automation is watching or waiting for the radio and why, the carriers up now, how often it has fired and what the last firing did, the recordings it made (ley://recordings ids that get_recording takes), its note, and how it ended (Automations.ListAutomations; ley automations). all: true lists every automation the daemon keeps, whoever made it. Returns a ListAutomationsResponse.",
		Annotations: toolReadOnly,
	}, srv.listAutomations)
	mcp.AddTool(srv.server, &mcp.Tool{
		Name:        "cancel_automation",
		Description: "Stop an automation: it fires no more, a carrier automation lets go of the radio and stops what it is recording, and a wake waiting for this conversation is dropped (Automations.CancelAutomation; ley automations cancel). What it recorded and noted stays. One already ended is left as it is. Returns the Automation as the daemon left it.",
		Annotations: toolDestructive,
	}, srv.cancelAutomation)
}

type automationWhenArgs struct {
	At           string                 `json:"at,omitempty" jsonschema:"once, at this time: HH:MM local (the next such time, today or tomorrow) or an RFC 3339 time such as 2026-11-30T08:00:00-08:00"`
	InMinutes    float64                `json:"in_minutes,omitempty" jsonschema:"once, this many minutes from now"`
	EveryMinutes float64                `json:"every_minutes,omitempty" jsonschema:"repeatedly, every this many minutes (at least 1; 60 is hourly); the first firing is one interval from now"`
	DailyAt      string                 `json:"daily_at,omitempty" jsonschema:"every day at this local time, HH:MM"`
	Carrier      *automationCarrierArgs `json:"carrier,omitempty" jsonschema:"a carrier on the radio: fires as one comes up (or goes down) in range, as it happens, while the daemon watches the range for as long as the automation lives"`
	Record       *automationRecordArgs  `json:"record,omitempty" jsonschema:"a decoded record: fires on each record a running decoder produces that passes the filters"`
	Job          *automationJobArgs     `json:"job,omitempty" jsonschema:"a job: fires once for each job and state named, when it gets there"`
}

type automationActionArgs struct {
	Action   string  `json:"action" jsonschema:"wake (start a turn in this conversation with the note), listen, record, note or notify"`
	Policy   string  `json:"policy,omitempty" jsonschema:"listen: first (the first carrier up holds the channel until it drops, then the strongest still up; the default) or strongest (a stronger carrier takes the channel)"`
	HangS    float64 `json:"hang_s,omitempty" jsonschema:"record: go on recording this many seconds after the carrier drops (default 0.5)"`
	Name     string  `json:"name,omitempty" jsonschema:"note: the note to add a line to, as write_note names it, such as gmrs-log.md"`
	Template string  `json:"template,omitempty" jsonschema:"note: the one line written each time, with fields in braces: {time} (HH:MM:SS), {date} (YYYY-MM-DD), {automation} (its name), {event} (the daemon's sentence for what happened), {frequency} (462.625 MHz), {mhz} (462.6250), {band}, {channel} (the plan's name, ch18), {snr} (peak, 32 dB), {held} (how long the carrier was up, 4.2 s, so read it at the down edge), {on_air} (the share of that time it was on the air, 80%), {edge} (up or down), {record} (a decoded record's id), {job} (a job's id), {state} (a job's state); a field the event lacks writes -. Default {time} {event}"`
	To       string  `json:"to,omitempty" jsonschema:"notify: macos (a notification on this Mac) or webhook:URL (POSTs each event as JSON to an http(s) URL, off this machine; asks the user first)"`
}

type createAutomationArgs struct {
	Name       string                 `json:"name" jsonschema:"what the automation is called in the list the user sees, such as GMRS follow"`
	When       automationWhenArgs     `json:"when" jsonschema:"exactly one of at, in_minutes, every_minutes, daily_at, carrier, record or job"`
	Note       string                 `json:"note,omitempty" jsonschema:"with a wake, what you will read when it wakes you, at most 4000 characters: what to do, which tools to call, which note file to write to. Not used without a wake"`
	Then       []automationActionArgs `json:"then,omitempty" jsonschema:"what it does each time it fires, in order, each action once (default: [{action: wake}])"`
	LastsHours float64                `json:"lasts_hours,omitempty" jsonschema:"how long it lasts before it ends on its own, in hours (default 24, at most 168); longer than 24 asks the user"`
	MaxFirings uint32                 `json:"max_firings,omitempty" jsonschema:"it ends after firing this many times (default 100)"`
}

func (srv *mcpServer) createAutomation(ctx context.Context, _ *mcp.CallToolRequest, in createAutomationArgs) (*mcp.CallToolResult, any, error) {
	name := strings.TrimSpace(in.Name)
	if name == "" {
		return nil, nil, errors.New("name is required: what the user will see it called, such as GMRS follow")
	}
	lasts := time.Duration(AutomationLongHours) * time.Hour
	if in.LastsHours != 0 {
		if in.LastsHours < 0 || in.LastsHours > automationMaxHours {
			return nil, nil, fmt.Errorf("lasts_hours is at most %d (7 days), the longest the daemon keeps an automation", automationMaxHours)
		}
		lasts = time.Duration(in.LastsHours * float64(time.Hour))
	}
	now := time.Now()
	when, radio, err := srv.automationTrigger(ctx, in.When, lasts, now)
	if err != nil {
		return nil, nil, err
	}
	then, _, err := automationActions(in.Then, in.Note, when)
	if err != nil {
		return nil, nil, err
	}
	// The conversation goes with every automation, a wake or not: the automation is the
	// conversation's, so the list and the gate know it as the assistant's own, and listen moves
	// the channel of whoever started the conversation (the user at the app), not the tool
	// server's.
	req := &leylinev1.CreateAutomationRequest{
		Name: name, ConversationId: srv.conversation, When: when, Then: then,
		LastsMs: lasts.Milliseconds(), MaxFirings: in.MaxFirings,
	}
	fillCarrierPlan(req)
	made, err := srv.client.Automations.CreateAutomation(ctx, req)
	if err != nil {
		if c := when.GetCarrier(); c != nil && radio != nil {
			if wide := tooWide(err, radio.label, radio.parts, c.GetRange().GetMinHz(), c.GetRange().GetMaxHz()); wide != nil {
				return nil, nil, wide
			}
		}
		return nil, nil, toolError(srv.app.notRunning(err))
	}
	made = srv.settleRadio(ctx, made)
	text := automationMadeText(made, now)
	if made.GetWhen().GetCarrier() != nil {
		st, _ := srv.radioContext(ctx)
		text += srv.radioWords(st, made, now) + "\n"
	}
	if r := made.GetWhen().GetRecord(); r != nil && r.GetJobId() == "" {
		text += srv.decoderRunning(ctx, r.GetProtocol())
	}
	return protoResult(made, text)
}

// automationTrigger is the `when` the model wrote: exactly one schedule kind or radio event.
func (srv *mcpServer) automationTrigger(ctx context.Context, w automationWhenArgs, lasts time.Duration, now time.Time) (*leylinev1.AutomationTrigger, *automationRadio, error) {
	radio, radioKinds, err := srv.radioTrigger(ctx, w)
	if err != nil {
		return nil, nil, err
	}
	sched, schedKinds, schedErr := automationSchedule(w, now)
	kinds := slices.Concat(schedKinds, radioKinds)
	switch {
	case len(kinds) == 0:
		return nil, nil, errors.New("when needs one of at, in_minutes, every_minutes or daily_at (a schedule), or carrier, record or job (the radio)")
	case len(kinds) > 1:
		return nil, nil, fmt.Errorf("when has %s; give exactly one", strings.Join(kinds, " and "))
	case radio != nil:
		return radio.trigger, radio, nil
	case schedErr != nil:
		return nil, nil, schedErr
	}
	if at, once := sched.GetKind().(*leylinev1.Schedule_OnceAtNs); once && time.Unix(0, at.OnceAtNs).After(now.Add(lasts)) {
		return nil, nil, fmt.Errorf("it would fire %s, after it expires (%s from now); set lasts_hours to cover it (at most %d)",
			clockOrDate(time.Unix(0, at.OnceAtNs), now), automationLastsPhrase(lasts), automationMaxHours)
	}
	if every, ok := sched.GetKind().(*leylinev1.Schedule_EveryMs); ok && time.Duration(every.EveryMs)*time.Millisecond >= lasts {
		return nil, nil, fmt.Errorf("every %s would not fire before it expires (%s from now); a shorter interval or a longer lasts_hours",
			automationEveryPhrase(every.EveryMs), automationLastsPhrase(lasts))
	}
	return &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{Schedule: sched}}, nil, nil
}

// decoderRunning says when no decoder of the protocol runs now, since a record automation starts
// none.
func (srv *mcpServer) decoderRunning(ctx context.Context, protocol string) string {
	st, err := srv.client.Control.GetState(ctx, &leylinev1.GetStateRequest{})
	if err != nil {
		return ""
	}
	for _, j := range st.GetJobs() {
		if isLiveJob(j) && j.GetDecode() != nil && strings.EqualFold(j.GetDecode().GetDecoder(), protocol) {
			return ""
		}
	}
	return fmt.Sprintf("No %s decoder is running now, so nothing matches until one is: start_decode_job starts one.\n", protocol)
}

// automationSchedule reads the schedule kinds of when: the kinds given, and the Schedule when it
// is exactly one. An error is the first kind's that did not parse.
func automationSchedule(w automationWhenArgs, now time.Time) (*leylinev1.Schedule, []string, error) {
	var kinds []string
	var s *leylinev1.Schedule
	var first error
	keep := func(err error) {
		if first == nil {
			first = err
		}
	}
	if t := strings.TrimSpace(w.At); t != "" {
		kinds = append(kinds, "at")
		if at, err := automationTime(t, now); err != nil {
			keep(err)
		} else {
			s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_OnceAtNs{OnceAtNs: at.UnixNano()}}
		}
	}
	if w.InMinutes != 0 {
		kinds = append(kinds, "in_minutes")
		if w.InMinutes < 0 {
			keep(errors.New("in_minutes is how many minutes from now, more than 0"))
		} else {
			at := now.Add(time.Duration(w.InMinutes * float64(time.Minute)))
			s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_OnceAtNs{OnceAtNs: at.UnixNano()}}
		}
	}
	if w.EveryMinutes != 0 {
		kinds = append(kinds, "every_minutes")
		if w.EveryMinutes < 1 {
			keep(errors.New("every_minutes is at least 1: the daemon fires a schedule at most once a minute"))
		} else {
			s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_EveryMs{EveryMs: int64(math.Round(w.EveryMinutes * 60_000))}}
		}
	}
	if d := strings.TrimSpace(w.DailyAt); d != "" {
		kinds = append(kinds, "daily_at")
		if h, m, err := clockOf(d); err != nil {
			keep(fmt.Errorf("daily_at %w", err))
		} else {
			s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_DailyAtMinute{DailyAtMinute: uint32(h*60 + m)}}
		}
	}
	return s, kinds, first
}

// automationTime reads at: HH:MM local, the next such minute, or an RFC 3339 time in the future.
func automationTime(s string, now time.Time) (time.Time, error) {
	if h, m, err := clockOf(s); err == nil {
		t := time.Date(now.Year(), now.Month(), now.Day(), h, m, 0, 0, now.Location())
		if !t.After(now) {
			t = t.AddDate(0, 0, 1)
		}
		return t, nil
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return time.Time{}, fmt.Errorf("at %q is neither HH:MM nor an RFC 3339 time such as 2026-11-30T08:00:00-08:00", s)
	}
	if !t.After(now) {
		return time.Time{}, fmt.Errorf("at %s is in the past", t.Format(time.RFC3339))
	}
	return t, nil
}

// clockOf reads HH:MM, 24-hour.
func clockOf(s string) (h, m int, err error) {
	hs, ms, ok := strings.Cut(strings.TrimSpace(s), ":")
	h, herr := strconv.Atoi(hs)
	m, merr := strconv.Atoi(ms)
	if !ok || herr != nil || merr != nil || h < 0 || h > 23 || m < 0 || m > 59 || len(ms) != 2 {
		return 0, 0, fmt.Errorf("%q is not a time of day; write HH:MM, 24-hour, such as 08:30", s)
	}
	return h, m, nil
}

// automationMadeText is what the made automation will do: for a schedule, what it does and when
// in the words `ley automations` uses; for a radio event, when and what.
func automationMadeText(a *leylinev1.Automation, now time.Time) string {
	var b strings.Builder
	if a.GetWhen().GetSchedule() != nil {
		fmt.Fprintf(&b, "made %q (%s): %s, %s", a.GetName(), a.GetAutomationId(), automationThenProse(a), automationWhen(a.GetWhen()))
	} else {
		fmt.Fprintf(&b, "made %q (%s): %s, %s", a.GetName(), a.GetAutomationId(), automationWhenProse(a.GetWhen()), automationThenProse(a))
	}
	if next := a.GetNextFireAtNs(); next != 0 {
		fmt.Fprintf(&b, ", next at %s", clockOrDate(time.Unix(0, next), now))
	}
	fmt.Fprintf(&b, ". It expires %s and stops after %d firings at most; it is the daemon's, so it runs with nobody connected.\n",
		clockOrDate(time.Unix(0, a.GetExpiresAtNs()), now), a.GetMaxFirings())
	return b.String()
}

func automationEveryPhrase(ms int64) string {
	return strings.TrimPrefix(automationWhen(&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{
		Schedule: &leylinev1.Schedule{Kind: &leylinev1.Schedule_EveryMs{EveryMs: ms}},
	}}), "every ")
}

func automationLastsPhrase(d time.Duration) string {
	if d%time.Hour == 0 {
		return fmt.Sprintf("%d h", d/time.Hour)
	}
	return d.Round(time.Minute).String()
}

type listAutomationsArgs struct {
	All bool `json:"all,omitempty" jsonschema:"every automation the daemon keeps, whoever made it (default: false, this conversation's)"`
}

func (srv *mcpServer) listAutomations(ctx context.Context, _ *mcp.CallToolRequest, in listAutomationsArgs) (*mcp.CallToolResult, any, error) {
	resp, err := srv.client.Automations.ListAutomations(ctx, &leylinev1.ListAutomationsRequest{})
	if err != nil {
		return nil, nil, toolError(srv.app.notRunning(err))
	}
	shown := resp.GetAutomations()
	if !in.All {
		shown = nil
		for _, a := range resp.GetAutomations() {
			if a.GetConversationId() == srv.conversation {
				shown = append(shown, a)
			}
		}
	}
	if len(shown) == 0 {
		head := "this conversation has no automations"
		if in.All {
			head = "the daemon keeps no automations"
		}
		return protoResult(&leylinev1.ListAutomationsResponse{}, head+"; create_automation makes one.\n")
	}
	st, recs := srv.radioContext(ctx)
	now := time.Now()
	var b strings.Builder
	for _, a := range shown {
		b.WriteString(srv.automationProse(st, recs, a, now))
	}
	return protoResult(&leylinev1.ListAutomationsResponse{Automations: shown}, b.String())
}

type cancelAutomationArgs struct {
	Automation string `json:"automation" jsonschema:"the automation's id (auto_...) or an unambiguous id prefix, from list_automations"`
}

func (srv *mcpServer) cancelAutomation(ctx context.Context, _ *mcp.CallToolRequest, in cancelAutomationArgs) (*mcp.CallToolResult, any, error) {
	a, err := srv.resolveAutomation(ctx, in.Automation)
	if err != nil {
		return nil, nil, err
	}
	was := a.GetState()
	final, err := srv.client.Automations.CancelAutomation(ctx, &leylinev1.AutomationRef{AutomationId: a.GetAutomationId()})
	if err != nil {
		return nil, nil, toolError(srv.app.notRunning(err))
	}
	text := fmt.Sprintf("cancelled %q (%s): it fires no more", final.GetName(), final.GetAutomationId())
	if a.GetWhen().GetCarrier() != nil {
		text += ", and it has let go of the radio"
	}
	text += ".\n"
	if was != leylinev1.AutomationState_AUTOMATION_ACTIVE {
		text = fmt.Sprintf("%q (%s) had already ended (%s); nothing changed.\n", final.GetName(), final.GetAutomationId(), automationStateWord(final))
	}
	// What it did before it ended, in the list's words: the firings, the recordings, the note.
	st, recs := srv.radioContext(ctx)
	text += srv.automationProse(st, recs, final, time.Now())
	return protoResult(final, text)
}

// resolveAutomation finds one automation by id or id prefix among every one the daemon keeps.
func (srv *mcpServer) resolveAutomation(ctx context.Context, sel string) (*leylinev1.Automation, error) {
	sel = strings.TrimSpace(sel)
	if sel == "" {
		return nil, errors.New("automation is required: its id from list_automations")
	}
	resp, err := srv.client.Automations.ListAutomations(ctx, &leylinev1.ListAutomationsRequest{})
	if err != nil {
		return nil, toolError(srv.app.notRunning(err))
	}
	if len(resp.GetAutomations()) == 0 {
		return nil, errors.New("the daemon keeps no automations")
	}
	if _, err := strconv.Atoi(sel); err == nil {
		// A row number means a different automation in each list; the id never does.
		return nil, fmt.Errorf("name the automation by its id (auto_...), not a row number; list_automations lists them")
	}
	a, err := leyline.ResolveAutomation(resp.GetAutomations(), sel)
	if err != nil {
		return nil, fmt.Errorf("%w; list_automations lists them", err)
	}
	return a, nil
}
