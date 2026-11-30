// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"strings"
	"testing"

	"google.golang.org/protobuf/encoding/protojson"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/fakedaemon"
	"github.com/reflexive-labs/leysdr/go/internal/ui"
)

func TestAutomationsListAndCancel(t *testing.T) {
	t.Parallel()
	sock, c := harness(t, fakedaemon.Options{})
	if out := mustRun(t, sock, "automations"); !strings.Contains(out, "(no automations; the assistant makes them)") {
		t.Errorf("an empty list says so:\n%s", out)
	}
	conv := prepConversation(t, sock, c)[0]
	req := `{"name":"hourly summary","conversationId":"` + conv + `","when":{"schedule":{"everyMs":"3600000"}},"then":[{"wake":{"note":"look"}}]}`
	created, _, err := runWithStdin(t, sock, req, "automations", "create", "-")
	id := strings.TrimSpace(created)
	if err != nil || !strings.HasPrefix(id, "auto_") {
		t.Fatalf("create prints the id, got %q (%v)", created, err)
	}

	out := mustRun(t, sock, "automations")
	for _, want := range []string{"NAME", "WAITS FOR", "STATE", "FIRED", "hourly summary", "every 1 h", "active", "0 of 100"} {
		if !strings.Contains(out, want) {
			t.Errorf("the table lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, id) {
		t.Errorf("the id is behind --wide:\n%s", out)
	}
	if wide := mustRun(t, sock, "automations", "--wide"); !strings.Contains(wide, id) || !strings.Contains(wide, "wake "+conv) {
		t.Errorf("--wide shows the id and what it does:\n%s", wide)
	}

	var listed leylinev1.ListAutomationsResponse
	if err := protojson.Unmarshal([]byte(mustRun(t, sock, "--json", "automations")), &listed); err != nil {
		t.Fatal(err)
	}
	if len(listed.GetAutomations()) != 1 || listed.GetAutomations()[0].GetAutomationId() != id {
		t.Errorf("--json is the ListAutomationsResponse: %v", &listed)
	}

	if out := mustRun(t, sock, "automations", "cancel", "1"); out != id+" cancelled\n" {
		t.Errorf("cancel names the automation and its state, got %q", out)
	}
	if out := mustRun(t, sock, "automations"); !strings.Contains(out, "cancelled") {
		t.Errorf("a cancelled automation stays listed:\n%s", out)
	}
	if _, _, err := run(t, t.Context(), sock, "automations", "cancel", "auto_nothing"); err == nil || !strings.Contains(err.Error(), "ley automations") {
		t.Errorf("an unknown automation says where the list is: %v", err)
	}
}

func TestAutomationsCreateRefusesWhatTheDaemonRefuses(t *testing.T) {
	t.Parallel()
	sock, c := harness(t, fakedaemon.Options{})
	conv := prepConversation(t, sock, c)[0]
	req := `{"name":"too often","conversationId":"` + conv + `","when":{"schedule":{"everyMs":"1000"}},"then":[{"wake":{}}]}`
	_, _, err := runWithStdin(t, sock, req, "automations", "create", "-")
	if err == nil || !strings.Contains(err.Error(), "every_ms is at least 60000") {
		t.Errorf("a schedule under a minute is refused: %v", err)
	}
	if _, _, err := runWithStdin(t, sock, "{not json", "automations", "create", "-"); err == nil || !strings.Contains(err.Error(), "CreateAutomationRequest") {
		t.Errorf("a request that is not JSON is a usage error: %v", err)
	}
}

func TestAutomationWords(t *testing.T) {
	t.Parallel()
	every := func(ms int64) *leylinev1.AutomationTrigger {
		return &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{Schedule: &leylinev1.Schedule{
			Kind: &leylinev1.Schedule_EveryMs{EveryMs: ms},
		}}}
	}
	daily := &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{Schedule: &leylinev1.Schedule{
		Kind: &leylinev1.Schedule_DailyAtMinute{DailyAtMinute: 8*60 + 5},
	}}}
	for _, tc := range []struct {
		when *leylinev1.AutomationTrigger
		want string
	}{
		{every(3_600_000), "every 1 h"},
		{every(5 * 60_000), "every 5 min"},
		{every(90_000), "every 1m30s"},
		{daily, "daily at 08:05"},
		{&leylinev1.AutomationTrigger{}, "-"},
	} {
		if got := automationWhen(tc.when); got != tc.want {
			t.Errorf("automationWhen = %q, want %q", got, tc.want)
		}
	}
	plain := ui.Style{}
	for _, tc := range []struct {
		a    *leylinev1.Automation
		want string
	}{
		{&leylinev1.Automation{State: leylinev1.AutomationState_AUTOMATION_ACTIVE}, "active"},
		{&leylinev1.Automation{State: leylinev1.AutomationState_AUTOMATION_ACTIVE, PendingWake: &leylinev1.PendingWake{}}, "wake waiting"},
		{&leylinev1.Automation{
			State: leylinev1.AutomationState_AUTOMATION_COMPLETED,
			Ended: &leylinev1.AutomationEnd{Reason: leylinev1.AutomationEnd_MAX_FIRINGS},
		}, "completed (max firings)"},
		{&leylinev1.Automation{
			State: leylinev1.AutomationState_AUTOMATION_CANCELLED,
			Ended: &leylinev1.AutomationEnd{Reason: leylinev1.AutomationEnd_CANCELLED},
		}, "cancelled"},
		{&leylinev1.Automation{
			State: leylinev1.AutomationState_AUTOMATION_CANCELLED,
			Ended: &leylinev1.AutomationEnd{Reason: leylinev1.AutomationEnd_CONVERSATION_GONE},
		}, "cancelled (conversation gone)"},
	} {
		if got := automationStateCell(plain, tc.a); got != tc.want {
			t.Errorf("automationStateCell = %q, want %q", got, tc.want)
		}
	}
}
