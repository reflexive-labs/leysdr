// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"slices"
	"strings"
	"testing"
	"time"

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

// A radio `when` and its actions read in the table as a person says them, and the hidden create
// fills a carrier's mode, band and channels from the band plan.
func TestAutomationsListRadioKinds(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	req := `{"name":"follow gmrs","when":{"carrier":{"range":{"minHz":"462537500","maxHz":"462737500"},"minSnrDb":10}},` +
		`"then":[{"listen":{}},{"record":{}},{"note":{"name":"gmrs-log.md","template":"{time} {channel}"}}]}`
	out, _, err := runWithStdin(t, sock, req, "--json", "automations", "create", "-")
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	var made leylinev1.Automation
	if err := protojson.Unmarshal([]byte(out), &made); err != nil {
		t.Fatal(err)
	}
	c := made.GetWhen().GetCarrier()
	if c.GetMode() != leylinev1.DemodMode_NFM || c.GetBand() != "GMRS 462 MHz" {
		t.Errorf("the band plan fills the mode and band: %v %q", c.GetMode(), c.GetBand())
	}
	var names []string
	for _, ch := range c.GetChannels() {
		names = append(names, ch.GetName())
	}
	if !slices.Contains(names, "ch18") || !slices.Contains(names, "ch1") {
		t.Errorf("the band plan fills the channels in range: %v", names)
	}
	if made.GetConversationId() != "" {
		t.Errorf("an automation that does not wake has no conversation: %q", made.GetConversationId())
	}

	table := mustRun(t, sock, "automations", "--wide")
	for _, want := range []string{"follow gmrs", "carrier up in 462.5375–462.7375 MHz ≥10 dB", "listen, record, note gmrs-log.md"} {
		if !strings.Contains(table, want) {
			t.Errorf("the table lacks %q:\n%s", want, table)
		}
	}
}

func TestAutomationRadioWords(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		when *leylinev1.AutomationTrigger
		want string
	}{
		{&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Carrier{Carrier: &leylinev1.CarrierTrigger{
			Range: &leylinev1.FrequencyRange{MinHz: 462_500_000, MaxHz: 467_800_000},
			Edge:  leylinev1.CarrierEdge_CARRIER_EDGE_BOTH, Exclude: []*leylinev1.FrequencyRange{{MinHz: 1, MaxHz: 2}},
		}}}, "carrier up or down in 462.5–467.8 MHz ≥8 dB, 1 left out"},
		{&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Record{Record: &leylinev1.RecordTrigger{
			Protocol: "aprs", Predicate: &leylinev1.Predicate{All: []*leylinev1.Clause{{}}},
		}}}, "record from aprs matching"},
		{&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Record{Record: &leylinev1.RecordTrigger{}}}, "record from any decoder"},
		{&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Job{Job: &leylinev1.JobTrigger{Kind: "monitor"}}}, "monitor job ended"},
		{&leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Job{Job: &leylinev1.JobTrigger{
			JobId: "job_01", States: []leylinev1.JobState{leylinev1.JobState_FAILED, leylinev1.JobState_CANCELLED},
		}}}, "job_01 failed or cancelled"},
	} {
		if got := automationWhen(tc.when); got != tc.want {
			t.Errorf("automationWhen = %q, want %q", got, tc.want)
		}
	}
	a := &leylinev1.Automation{ConversationId: "conv_1", Then: []*leylinev1.AutomationAction{
		{Kind: &leylinev1.AutomationAction_Listen{Listen: &leylinev1.ListenAction{Policy: leylinev1.ListenPolicy_LISTEN_STRONGEST}}},
		{Kind: &leylinev1.AutomationAction_Notify{Notify: &leylinev1.NotifyAction{Target: &leylinev1.NotifyAction_Webhook{Webhook: "https://example.test/hook"}}}},
		{Kind: &leylinev1.AutomationAction_Wake{Wake: &leylinev1.WakeAction{}}},
	}}
	if got := automationThen(a); got != "listen (strongest), notify webhook, wake conv_1" {
		t.Errorf("automationThen = %q", got)
	}
	waiting := &leylinev1.Automation{
		State: leylinev1.AutomationState_AUTOMATION_ACTIVE,
		Radio: &leylinev1.AutomationRadio{State: leylinev1.AutomationRadio_WAITING},
	}
	if got := automationStateCell(ui.Style{}, waiting); got != "waiting for radio" {
		t.Errorf("a carrier automation waiting for the radio says so: %q", got)
	}
}

// RECORDINGS counts what the daemon lists on each automation, and is left out of a table where
// no automation kept one.
func TestAutomationsTableCountsTheRecordingsKept(t *testing.T) {
	t.Parallel()
	every := &leylinev1.AutomationTrigger{Kind: &leylinev1.AutomationTrigger_Schedule{Schedule: &leylinev1.Schedule{
		Kind: &leylinev1.Schedule_EveryMs{EveryMs: 3_600_000},
	}}}
	table := func(all ...*leylinev1.Automation) string {
		var out strings.Builder
		app := &App{Stdout: &out, IsTTY: func() bool { return false }, TermWidth: func() int { return 200 }}
		printAutomationTable(app, all, false, time.Now())
		return out.String()
	}
	kept := &leylinev1.Automation{Name: "GMRS log", When: every, MaxFirings: 100, RecordingIds: []string{"ley://recordings/job_a", "ley://recordings/job_b"}}
	quiet := &leylinev1.Automation{Name: "quiet", When: every, MaxFirings: 100}
	if out := table(kept, quiet); !strings.Contains(out, "RECORDINGS") || !strings.Contains(out, "2") {
		t.Errorf("the count is a column:\n%s", out)
	}
	if out := table(quiet); strings.Contains(out, "RECORDINGS") {
		t.Errorf("a table with none kept leaves the column out:\n%s", out)
	}
}
