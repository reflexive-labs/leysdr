// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// The automation tools (automation.proto; docs/plans/automation.md, AU-5): the assistant makes a
// rule the daemon carries out on its own, lists them and cancels them. They are on the
// assistant's server alone, because the only action today is a wake, and a wake starts a turn in
// the worker's own conversation, which is never a parameter: an agent on `ley mcp` has no
// conversation to be woken in. When AU-3 brings actions that need none (listen, record, note),
// they can be offered to it too.
//
// `then` is a list of {action, ...} so AU-3's actions are new values of action, with their own
// fields beside it, and nothing here is renamed.

// AutomationLongHours is how long an automation may last before making one asks the user
// (assistant.RowLongAutomation reads the same argument).
const AutomationLongHours = 24

// automationMaxHours is the daemon's limit: an automation lasts at most 7 days.
const automationMaxHours = 7 * 24

func (srv *mcpServer) registerAutomationTools() {
	mcp.AddTool(srv.server, &mcp.Tool{
		Name: "create_automation",
		Description: "Make an automation: a rule the daemon keeps and carries out on its own, with nobody connected, until it expires (Automations.CreateAutomation; ley automations). " +
			"when is a schedule, exactly one of at (once, at a local time HH:MM or an RFC 3339 time), in_minutes (once, that many minutes from now), every_minutes (repeatedly, at least 1; the first firing is one interval from now) or daily_at (each day at a local HH:MM). " +
			"then is what it does when it fires; today the one action is wake, which starts a turn in this conversation with your note, the default. Write the note for yourself as you will read it later, with nobody to ask: what to do, which tools to call, which note file to write. " +
			"It lasts lasts_hours (default 24, at most 168) and fires at most max_firings times (default 100). At most 8 active automations per conversation. Returns the Automation.",
		Annotations: toolMutates,
	}, srv.createAutomation)
	mcp.AddTool(srv.server, &mcp.Tool{
		Name:        "list_automations",
		Description: "The automations this conversation made, newest first: what each waits for, what it does, how often it has fired, when it fires next, and how it ended (Automations.ListAutomations; ley automations). all: true lists every automation the daemon keeps, whoever made it. Returns a ListAutomationsResponse.",
		Annotations: toolReadOnly,
	}, srv.listAutomations)
	mcp.AddTool(srv.server, &mcp.Tool{
		Name:        "cancel_automation",
		Description: "Stop an automation: it fires no more, and a wake waiting for this conversation is dropped (Automations.CancelAutomation; ley automations cancel). One already ended is left as it is. Returns the Automation as the daemon left it.",
		Annotations: toolDestructive,
	}, srv.cancelAutomation)
}

type automationWhenArgs struct {
	At           string  `json:"at,omitempty" jsonschema:"once, at this time: HH:MM local (the next such time, today or tomorrow) or an RFC 3339 time such as 2026-11-30T08:00:00-08:00"`
	InMinutes    float64 `json:"in_minutes,omitempty" jsonschema:"once, this many minutes from now"`
	EveryMinutes float64 `json:"every_minutes,omitempty" jsonschema:"repeatedly, every this many minutes (at least 1; 60 is hourly); the first firing is one interval from now"`
	DailyAt      string  `json:"daily_at,omitempty" jsonschema:"every day at this local time, HH:MM"`
}

type automationActionArgs struct {
	Action string `json:"action" jsonschema:"what to do when it fires: wake, which starts a turn in this conversation with the note; the only action today"`
}

type createAutomationArgs struct {
	Name       string                 `json:"name" jsonschema:"what the automation is called in the list the user sees, such as hourly GMRS log"`
	When       automationWhenArgs     `json:"when" jsonschema:"the schedule: exactly one of at, in_minutes, every_minutes or daily_at"`
	Note       string                 `json:"note" jsonschema:"what you will read when it wakes you, at most 4000 characters: what to do, which tools to call, which note file to write to"`
	Then       []automationActionArgs `json:"then,omitempty" jsonschema:"what it does when it fires, in order (default: [{action: wake}])"`
	LastsHours float64                `json:"lasts_hours,omitempty" jsonschema:"how long it lasts before it ends on its own, in hours (default 24, at most 168); longer than 24 asks the user"`
	MaxFirings uint32                 `json:"max_firings,omitempty" jsonschema:"it ends after firing this many times (default 100)"`
}

func (srv *mcpServer) createAutomation(ctx context.Context, _ *mcp.CallToolRequest, in createAutomationArgs) (*mcp.CallToolResult, any, error) {
	name := strings.TrimSpace(in.Name)
	if name == "" {
		return nil, nil, errors.New("name is required: what the user will see it called, such as hourly GMRS log")
	}
	if strings.TrimSpace(in.Note) == "" {
		return nil, nil, errors.New("note is required: what you will read when it wakes you, written to be followed with nobody to ask")
	}
	lasts := time.Duration(AutomationLongHours) * time.Hour
	if in.LastsHours != 0 {
		if in.LastsHours < 0 || in.LastsHours > automationMaxHours {
			return nil, nil, fmt.Errorf("lasts_hours is at most %d (7 days), the longest the daemon keeps an automation", automationMaxHours)
		}
		lasts = time.Duration(in.LastsHours * float64(time.Hour))
	}
	now := time.Now()
	sched, err := automationSchedule(in.When, now)
	if err != nil {
		return nil, nil, err
	}
	if at, once := sched.GetKind().(*leylinev1.Schedule_OnceAtNs); once && time.Unix(0, at.OnceAtNs).After(now.Add(lasts)) {
		return nil, nil, fmt.Errorf("it would fire %s, after it expires (%s from now); set lasts_hours to cover it (at most %d)",
			clockOrDate(time.Unix(0, at.OnceAtNs), now), automationLastsPhrase(lasts), automationMaxHours)
	}
	if every, ok := sched.GetKind().(*leylinev1.Schedule_EveryMs); ok && time.Duration(every.EveryMs)*time.Millisecond >= lasts {
		return nil, nil, fmt.Errorf("every %s would not fire before it expires (%s from now); a shorter interval or a longer lasts_hours",
			automationEveryPhrase(every.EveryMs), automationLastsPhrase(lasts))
	}
	then, err := automationActions(in.Then, in.Note)
	if err != nil {
		return nil, nil, err
	}
	made, err := srv.client.Automations.CreateAutomation(ctx, &leylinev1.CreateAutomationRequest{
		Name: name, ConversationId: srv.conversation,
		When:    &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{Schedule: sched}},
		Then:    then,
		LastsMs: lasts.Milliseconds(), MaxFirings: in.MaxFirings,
	})
	if err != nil {
		return nil, nil, toolError(srv.app.notRunning(err))
	}
	return protoResult(made, automationMadeText(made, now))
}

// automationSchedule turns the when the model wrote into a Schedule: exactly one kind.
func automationSchedule(w automationWhenArgs, now time.Time) (*leylinev1.Schedule, error) {
	var kinds []string
	var s *leylinev1.Schedule
	if t := strings.TrimSpace(w.At); t != "" {
		kinds = append(kinds, "at")
		at, err := automationTime(t, now)
		if err != nil {
			return nil, err
		}
		s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_OnceAtNs{OnceAtNs: at.UnixNano()}}
	}
	if w.InMinutes != 0 {
		kinds = append(kinds, "in_minutes")
		if w.InMinutes < 0 {
			return nil, errors.New("in_minutes is how many minutes from now, more than 0")
		}
		at := now.Add(time.Duration(w.InMinutes * float64(time.Minute)))
		s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_OnceAtNs{OnceAtNs: at.UnixNano()}}
	}
	if w.EveryMinutes != 0 {
		kinds = append(kinds, "every_minutes")
		if w.EveryMinutes < 1 {
			return nil, errors.New("every_minutes is at least 1: the daemon fires a schedule at most once a minute")
		}
		s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_EveryMs{EveryMs: int64(math.Round(w.EveryMinutes * 60_000))}}
	}
	if d := strings.TrimSpace(w.DailyAt); d != "" {
		kinds = append(kinds, "daily_at")
		h, m, err := clockOf(d)
		if err != nil {
			return nil, fmt.Errorf("daily_at %w", err)
		}
		s = &leylinev1.Schedule{Kind: &leylinev1.Schedule_DailyAtMinute{DailyAtMinute: uint32(h*60 + m)}}
	}
	switch len(kinds) {
	case 0:
		return nil, errors.New("when needs a schedule: one of at, in_minutes, every_minutes or daily_at")
	case 1:
		return s, nil
	}
	return nil, fmt.Errorf("when has %s; give exactly one", strings.Join(kinds, " and "))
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

// automationActions builds then: wake carries the note. An action AU-3 has not brought is refused
// by name rather than by the schema, so the model is told what exists.
func automationActions(then []automationActionArgs, note string) ([]*leylinev1.AutomationAction, error) {
	if len(then) == 0 {
		then = []automationActionArgs{{Action: "wake"}}
	}
	var out []*leylinev1.AutomationAction
	wakes := 0
	for _, a := range then {
		switch act := strings.ToLower(strings.TrimSpace(a.Action)); act {
		case "wake":
			wakes++
			out = append(out, &leylinev1.AutomationAction{Kind: &leylinev1.AutomationAction_Wake{Wake: &leylinev1.WakeAction{Note: note}}})
		case "listen", "record", "note", "notify":
			return nil, fmt.Errorf("the %s action is not available yet: today an automation can only wake you, and you do the rest in the woken turn", act)
		default:
			return nil, fmt.Errorf("%q is not an action; wake is the one an automation has today", a.Action)
		}
	}
	if wakes > 1 {
		return nil, errors.New("then has more than one wake; one wake carries the note")
	}
	return out, nil
}

// automationMadeText is what the made automation will do, in the words `ley automations` uses.
func automationMadeText(a *leylinev1.Automation, now time.Time) string {
	var b strings.Builder
	fmt.Fprintf(&b, "made %q (%s): %s, %s", a.GetName(), a.GetAutomationId(), automationThenWords(a), automationWhen(a.GetWhen()))
	if next := a.GetNextFireAtNs(); next != 0 {
		fmt.Fprintf(&b, ", next at %s", clockOrDate(time.Unix(0, next), now))
	}
	fmt.Fprintf(&b, ". It expires %s and stops after %d firings at most; it is the daemon's, so it runs with nobody connected.\n",
		clockOrDate(time.Unix(0, a.GetExpiresAtNs()), now), a.GetMaxFirings())
	return b.String()
}

// automationThenWords is what it does, for a sentence.
func automationThenWords(a *leylinev1.Automation) string {
	var parts []string
	for _, act := range a.GetThen() {
		if act.GetWake() != nil {
			parts = append(parts, "it wakes this conversation")
		}
	}
	if len(parts) == 0 {
		return "it does nothing"
	}
	return strings.Join(parts, ", then ")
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
	app, out, _ := srv.toolApp()
	if len(shown) == 0 {
		head := "this conversation has no automations"
		if in.All {
			head = "the daemon keeps no automations"
		}
		return protoResult(&leylinev1.ListAutomationsResponse{}, head+"; create_automation makes one.\n")
	}
	printAutomationTable(app, shown, true, time.Now())
	return protoResult(&leylinev1.ListAutomationsResponse{Automations: shown}, out.String())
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
	text := fmt.Sprintf("cancelled %q (%s): it fires no more.\n", final.GetName(), final.GetAutomationId())
	if was != leylinev1.AutomationState_AUTOMATION_ACTIVE {
		text = fmt.Sprintf("%q (%s) had already ended (%s); nothing changed.\n", final.GetName(), final.GetAutomationId(), automationStateWord(final))
	}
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
