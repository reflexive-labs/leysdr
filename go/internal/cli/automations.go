// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"io"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/spf13/cobra"
	"google.golang.org/protobuf/encoding/protojson"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/ui"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

func newAutomationsCommand(app *App) *cobra.Command {
	var wide bool
	cmd := &cobra.Command{
		Use:   "automations",
		Short: "List the rules the daemon carries out on its own",
		Long: `automations lists the rules the daemon keeps and carries out itself, with
nobody connected, newest first: what each waits for, what it does, how often
it has fired and when it fires next. The assistant makes them; a wake starts
a turn in its conversation with the note it wrote for itself.

An automation is the daemon's, so it outlives the terminal or app that made
it and a restart. Each one expires (after a day unless it was made to last
longer, at most a week) and stops after a number of firings (100 unless it
says otherwise); one that reached a limit is listed for a week as completed.
'ley automations cancel' stops one. An automation can be named by its id, an
unambiguous id prefix, or its row number here.

--json prints a ListAutomationsResponse; 'ley automations cancel --json'
prints the Automation as the daemon left it.`,
		Example: `  ley automations                  # every rule, newest first
  ley automations --wide           # the same, with the ids
  ley automations cancel 1         # stop the first one listed`,
		GroupID: GroupLooking,
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			resp, err := c.Automations.ListAutomations(ctx, &leylinev1.ListAutomationsRequest{})
			if err != nil {
				return app.notRunning(err)
			}
			if app.JSON {
				return app.printJSON(resp)
			}
			printAutomationTable(app, resp.GetAutomations(), wide, time.Now())
			return nil
		},
	}
	cmd.Flags().BoolVar(&wide, "wide", false, "add the automation id column")
	cmd.AddCommand(newAutomationsCancelCommand(app), newAutomationsCreateCommand(app))
	return cmd
}

func newAutomationsCancelCommand(app *App) *cobra.Command {
	return &cobra.Command{
		Use:   "cancel <automation>",
		Short: "Stop an automation",
		Long: `cancel stops an automation: it fires no more, and a wake that was waiting
for its conversation is dropped. The automation is named by its id, an
unambiguous id prefix, or its row number in 'ley automations'. One that has
already ended is left as it is.`,
		Example: `  ley automations cancel 1
  ley automations cancel auto_01J...`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			resp, err := c.Automations.ListAutomations(ctx, &leylinev1.ListAutomationsRequest{})
			if err != nil {
				return app.notRunning(err)
			}
			a, err := leyline.ResolveAutomation(resp.GetAutomations(), args[0])
			if err != nil {
				if len(resp.GetAutomations()) == 0 {
					return fmt.Errorf("the daemon has no automations; the assistant makes them")
				}
				return fmt.Errorf("%w. Run: ley automations", err)
			}
			final, err := c.Automations.CancelAutomation(ctx, &leylinev1.AutomationRef{AutomationId: a.GetAutomationId()})
			if err != nil {
				return err
			}
			if app.JSON {
				return app.printJSON(final)
			}
			fmt.Fprintf(app.Stdout, "%s %s\n", final.GetAutomationId(), automationStateWord(final))
			return nil
		},
	}
}

// newAutomationsCreateCommand is hidden: a person asks the assistant for an automation, and this
// is for tests and scripts that need one without a model. It takes the request as proto3 JSON.
func newAutomationsCreateCommand(app *App) *cobra.Command {
	return &cobra.Command{
		Use:   "create <request.json | ->",
		Short: "Make an automation from a CreateAutomationRequest in proto3 JSON",
		Long: `create sends a CreateAutomationRequest, written as proto3 JSON in a file or
on stdin (-), and prints the automation's id; --json prints the Automation.`,
		Example: `  echo '{"name":"tick","conversationId":"conv_01J...","when":{"schedule":{"everyMs":"3600000"}},"then":[{"wake":{"note":"look"}}]}' | ley automations create -`,
		Hidden:  true,
		Args:    cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			var raw []byte
			var err error
			if args[0] == "-" {
				raw, err = io.ReadAll(app.Stdin)
			} else {
				raw, err = os.ReadFile(args[0])
			}
			if err != nil {
				return err
			}
			var req leylinev1.CreateAutomationRequest
			if uerr := protojson.Unmarshal(raw, &req); uerr != nil {
				return usageErrorf("the request is not a CreateAutomationRequest in proto3 JSON: %v", uerr)
			}
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			made, err := c.Automations.CreateAutomation(ctx, &req)
			if err != nil {
				return err
			}
			if app.JSON {
				return app.printJSON(made)
			}
			fmt.Fprintln(app.Stdout, made.GetAutomationId())
			return nil
		},
	}
}

// printAutomationTable renders the automations: what each is and whether it still runs first,
// the counts and times after, the id behind --wide as `ley jobs` has it.
func printAutomationTable(app *App, all []*leylinev1.Automation, wide bool, now time.Time) {
	s := tableStyle(app)
	cols := []column{
		{head: "NAME", min: 8},
		{head: "WAITS FOR", min: 10},
		{head: "DOES", drop: 2},
		{head: "STATE"},
		{head: "FIRED"},
		{head: "LAST", drop: 1},
		{head: "NEXT", drop: 1},
	}
	if wide {
		cols = append(cols, column{head: "ID"})
	}
	for _, a := range all {
		cells := []string{
			a.GetName(),
			automationWhen(a.GetWhen()),
			automationThen(a),
			automationStateCell(s, a),
			fmt.Sprintf("%d of %d", a.GetFirings(), a.GetMaxFirings()),
			automationClock(s, a.GetLastFiredAtNs(), now),
			automationClock(s, a.GetNextFireAtNs(), now),
		}
		if wide {
			cells = append(cells, s.Muted(a.GetAutomationId()))
		}
		for i := range cells {
			cols[i].cells = append(cols[i].cells, cells[i])
		}
	}
	if wide {
		s.Width = 0
	}
	dropped, err := printColumns(app.Stdout, s, cols, nil)
	if err != nil {
		return
	}
	if len(all) == 0 {
		fmt.Fprintln(app.Stdout, s.Muted("(no automations; the assistant makes them)"))
		return
	}
	if !wide && app.IsTTY() {
		hidden := slices.Concat(dropped, []string{"ID"})
		fmt.Fprintf(app.Stdout, "%s  %s\n", s.Cmd("ley automations --wide"), s.Muted("adds "+strings.Join(hidden, ", ")))
	}
}

// automationWhen is the `when` as a person says it: "every 1 h", "daily at 08:30", "once at 15:04".
func automationWhen(w *leylinev1.AutomationTrigger) string {
	switch k := w.GetSchedule().GetKind().(type) {
	case *leylinev1.Schedule_OnceAtNs:
		return "once at " + clockOrDate(time.Unix(0, k.OnceAtNs), time.Now())
	case *leylinev1.Schedule_EveryMs:
		d := time.Duration(k.EveryMs) * time.Millisecond
		switch {
		case d%time.Hour == 0:
			return fmt.Sprintf("every %d h", d/time.Hour)
		case d%time.Minute == 0:
			return fmt.Sprintf("every %d min", d/time.Minute)
		}
		return "every " + d.String()
	case *leylinev1.Schedule_DailyAtMinute:
		return fmt.Sprintf("daily at %02d:%02d", k.DailyAtMinute/60, k.DailyAtMinute%60)
	}
	return "-"
}

// automationThen is what it does, in the order the daemon does it.
func automationThen(a *leylinev1.Automation) string {
	var parts []string
	for _, act := range a.GetThen() {
		if act.GetWake() != nil {
			parts = append(parts, "wake "+a.GetConversationId())
		}
	}
	if len(parts) == 0 {
		return "-"
	}
	return strings.Join(parts, ", ")
}

func automationStateWord(a *leylinev1.Automation) string {
	return strings.TrimPrefix(stateWord(a.GetState().String()), "automation ")
}

// automationStateCell is the state, with why it ended or that a wake waits for its conversation.
func automationStateCell(s ui.Style, a *leylinev1.Automation) string {
	word := automationStateWord(a)
	switch a.GetState() {
	case leylinev1.AutomationState_AUTOMATION_ACTIVE:
		if a.GetPendingWake() != nil {
			return s.Warn("wake waiting")
		}
		return s.Ok(word)
	case leylinev1.AutomationState_AUTOMATION_COMPLETED, leylinev1.AutomationState_AUTOMATION_CANCELLED:
		reason := strings.ReplaceAll(strings.ToLower(a.GetEnded().GetReason().String()), "_", " ")
		if reason == "" || reason == "reason unspecified" || reason == word {
			return word
		}
		return word + " (" + reason + ")"
	}
	return word
}

// automationClock is a time in the table: the clock today, the date otherwise, the absent glyph
// for none.
func automationClock(s ui.Style, ns int64, now time.Time) string {
	if ns == 0 {
		return absentIfEmpty(s, "")
	}
	return clockOrDate(time.Unix(0, ns), now)
}

func clockOrDate(t, now time.Time) string {
	if y, m, d := t.Date(); y == now.Year() && m == now.Month() && d == now.Day() {
		return t.Format("15:04")
	}
	return t.Format("Jan 02 15:04")
}
