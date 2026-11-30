// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"
	"testing"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/fakedaemon"
)

// noCommands fails when a result the assistant reads spells a ley command for somebody to type
// (AI-21, rule 3): the new tools say their own arguments instead.
func noCommands(t *testing.T, tool, text string) {
	t.Helper()
	if strings.Contains(text, "ley ") {
		t.Errorf("%s's result spells a ley command:\n%s", tool, text)
	}
}

// The monitor tool is ley monitor's watch and fold: the same carriers, the filters with the
// verb's defaults, and the JSON the verb prints.
func TestMCPMonitorIsLeyMonitor(t *testing.T) {
	t.Parallel()
	h := newMCPHarnessWith(t, monitorOpts())
	res := h.must(t, "monitor", map[string]any{"range": "gmrs-462", "duration_s": 1})
	text := resultText(res)
	for _, want := range []string{"on 462.5375 MHz to 462.7375 MHz over 1 s; strongest ch18 (462.625) at 40 dB", "FREQUENCY", "HELD", "ON AIR", "ch17", "skirt"} {
		if !strings.Contains(text, want) {
			t.Errorf("the result lacks %q:\n%s", want, text)
		}
	}
	noCommands(t, "monitor", text)
	var out struct {
		Job      json.RawMessage      `json:"job"`
		Carriers []monitorCarrierJSON `json:"carriers"`
		Hidden   map[string]int       `json:"hidden"`
		Watched  int                  `json:"watched_s"`
	}
	if err := json.Unmarshal(resultJSON(res), &out); err != nil {
		t.Fatalf("%v\n%s", err, resultJSON(res))
	}
	var job leylinev1.Job
	structuredField(t, res, "job", &job)
	if job.GetMonitor() == nil || job.GetState() != leylinev1.JobState_COMPLETED {
		t.Errorf("the job is the finished monitor: %v", &job)
	}
	verb := mustRun(t, h.sock, "--json", "monitor", "gmrs-462", "--for", "1s")
	var lines []monitorCarrierJSON
	for _, l := range strings.Split(strings.TrimSpace(verb), "\n") {
		var c monitorCarrierJSON
		if err := json.Unmarshal([]byte(l), &c); err != nil {
			t.Fatalf("%v: %s", err, l)
		}
		lines = append(lines, c)
	}
	centres := func(cs []monitorCarrierJSON) []uint64 {
		var out []uint64
		for _, c := range cs {
			out = append(out, c.CenterHz)
		}
		sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
		return out
	}
	if !slices.Equal(centres(out.Carriers), centres(lines)) {
		t.Errorf("the tool and the verb kept different carriers: %v vs %v", centres(out.Carriers), centres(lines))
	}
	if out.Hidden["skirt"] != 1 || out.Watched != 1 {
		t.Errorf("hidden %v, watched %d s", out.Hidden, out.Watched)
	}

	// The filters off keep every carrier, the skirt included.
	all := h.must(t, "monitor", map[string]any{"range": "gmrs-462", "duration_s": 1, "min_snr": 0, "skirt_db": 0})
	if err := json.Unmarshal(resultJSON(all), &out); err != nil || len(out.Carriers) != len(lines)+1 {
		t.Errorf("with the filters off: %d carriers, want %d (%v)", len(out.Carriers), len(lines)+1, err)
	}
	for _, bad := range []map[string]any{
		{"range": "gmrs-462", "duration_s": 301},
		{"range": "nonsense"},
		{"range": "gmrs-462", "min_snr": -1},
	} {
		if r := h.call(t, "monitor", bad); !r.IsError {
			t.Errorf("%v must be refused", bad)
		} else {
			noCommands(t, "monitor", resultText(r))
		}
	}
}

// A band wider than one capture is refused with its halves, in the tool's words.
func TestMonitorToolFailureNamesTheTools(t *testing.T) {
	job := &leylinev1.Job{
		StatusDetail: "462.5 to 467.8 MHz is wider than one capture; use ley scan, which sweeps",
		Error:        &leylinev1.ErrorDetail{Code: "INVALID_ARGUMENT"},
	}
	if got := monitorToolFailure(job, []string{"gmrs-462", "gmrs-467"}); strings.Contains(got, "ley ") || !strings.Contains(got, "gmrs-462 or gmrs-467") {
		t.Errorf("got %q", got)
	}
	busy := &leylinev1.Job{StatusDetail: "a recording is on the radio", Error: &leylinev1.ErrorDetail{Code: "DEVICE_BUSY"}}
	if got := monitorToolFailure(busy, nil); !strings.Contains(got, "take_over: true watches anyway") {
		t.Errorf("got %q", got)
	}
}

// write_note appends and says where the note is; read_note reads it back, the tail of a long
// one, and a missing note is refused in the tools' words.
func TestMCPNoteTools(t *testing.T) {
	t.Parallel()
	h := newMCPHarness(t)
	res := h.must(t, "write_note", map[string]any{"name": "gmrs-log.md", "text": "14:02 a carrier on ch18"})
	var note leylinev1.Note
	structured(t, res, &note)
	if note.GetName() != "gmrs-log.md" || note.GetUri() != "ley://notes/gmrs-log.md" || note.GetSizeBytes() != 24 {
		t.Errorf("the note: %v", &note)
	}
	if text := resultText(res); !strings.Contains(text, "added 24 bytes to gmrs-log.md (ley://notes/gmrs-log.md)") {
		t.Errorf("text: %s", text)
	}
	h.must(t, "write_note", map[string]any{"name": "ley://notes/gmrs-log.md", "text": "14:05 quiet\n"})
	read := h.must(t, "read_note", map[string]any{"name": "gmrs-log.md"})
	if text := resultText(read); !strings.Contains(text, "14:02 a carrier on ch18\n14:05 quiet\n") {
		t.Errorf("read_note: %s", text)
	}
	if out := mustRun(t, h.sock, "notes", "show", "gmrs-log.md"); out != "14:02 a carrier on ch18\n14:05 quiet\n" {
		t.Errorf("ley notes show reads what the tool wrote: %q", out)
	}

	r := h.call(t, "read_note", map[string]any{"name": "nothing.md"})
	if !r.IsError || !strings.Contains(resultText(r), "write_note starts a note") {
		t.Errorf("a missing note: %s", resultText(r))
	}
	noCommands(t, "read_note", resultText(r))
	if r := h.call(t, "write_note", map[string]any{"name": "Bad Name", "text": "x"}); !r.IsError {
		t.Error("a bad name must be refused")
	}

	// A note longer than a result holds comes back as its tail, from a line, and says so.
	line := strings.Repeat("x", 99) + "\n"
	for i := 0; i < 4; i++ {
		h.must(t, "write_note", map[string]any{"name": "long.txt", "text": strings.Repeat(line, 100)})
	}
	long := h.must(t, "read_note", map[string]any{"name": "long.txt"})
	var parts struct {
		From      int  `json:"text_from_byte"`
		Truncated bool `json:"truncated"`
	}
	_ = json.Unmarshal(resultJSON(long), &parts)
	text := resultText(long)
	if !parts.Truncated || parts.From != 40000-noteReadTail/100*100 || !strings.Contains(text, "more than a result holds") {
		t.Errorf("tail from %d (truncated %v):\n%.200s", parts.From, parts.Truncated, text)
	}
}

func TestNoteTail(t *testing.T) {
	if got, from := noteTail("short", 10); got != "short" || from != 0 {
		t.Errorf("%q %d", got, from)
	}
	if got, from := noteTail("aaaa\nbbbb\ncccc\n", 8); got != "cccc\n" || from != 10 {
		t.Errorf("%q %d", got, from)
	}
}

// The automation tools are the assistant's: `ley mcp` has no conversation for a wake to start a
// turn in, so it does not offer them.
func TestMCPAutomationToolsAreTheAssistants(t *testing.T) {
	t.Parallel()
	plain := newMCPHarness(t)
	served := map[string]bool{}
	res, err := plain.cs.ListTools(t.Context(), nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, tool := range res.Tools {
		served[tool.Name] = true
	}
	for _, name := range assistantToolNames {
		if served[name] {
			t.Errorf("ley mcp offers %s", name)
		}
	}
	h := newMCPHarnessFor(t, fakedaemon.Options{}, "conv_x")
	res, err = h.cs.ListTools(t.Context(), nil)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, tool := range res.Tools {
		names = append(names, tool.Name)
		kind := "mutates"
		switch a := tool.Annotations; {
		case a.ReadOnlyHint:
			kind = "readOnly"
		case a.DestructiveHint != nil && *a.DestructiveHint:
			kind = "destructive"
		}
		if want := mcpToolAnnotations[tool.Name]; kind != want {
			t.Errorf("%s is annotated %s, want %s", tool.Name, kind, want)
		}
	}
	want := append(append([]string{}, mcpToolNames...), assistantToolNames...)
	sort.Strings(want)
	if strings.Join(names, " ") != strings.Join(want, " ") {
		t.Errorf("the assistant's tools:\n got %v\nwant %v", names, want)
	}
}

// create_automation makes a wake for the server's own conversation; list_automations shows this
// conversation's; cancel_automation stops one.
func TestMCPAutomationTools(t *testing.T) {
	t.Parallel()
	h := newMCPHarnessFor(t, fakedaemon.Options{}, "conv_placeholder")
	conv := prepConversation(t, h.sock, h.client)[0]
	h.srv.conversation = conv

	res := h.must(t, "create_automation", map[string]any{
		"name": "hourly GMRS log", "when": map[string]any{"every_minutes": 60},
		"note": "monitor gmrs-462 for 60 s and append what you heard to gmrs-log.md",
	})
	var a leylinev1.Automation
	structured(t, res, &a)
	if a.GetConversationId() != conv || a.GetWhen().GetSchedule().GetEveryMs() != 3_600_000 ||
		len(a.GetThen()) != 1 || !strings.Contains(a.GetThen()[0].GetWake().GetNote(), "gmrs-log.md") {
		t.Errorf("the automation: %v", &a)
	}
	if exp := time.Unix(0, a.GetExpiresAtNs()); time.Until(exp) < 23*time.Hour || time.Until(exp) > 25*time.Hour {
		t.Errorf("it lasts 24 h by default, expiring %v", exp)
	}
	text := resultText(res)
	if !strings.Contains(text, `made "hourly GMRS log" (`+a.GetAutomationId()+"): it wakes this conversation, every 1 h") {
		t.Errorf("text: %s", text)
	}
	noCommands(t, "create_automation", text)

	once := h.must(t, "create_automation", map[string]any{
		"name": "check again", "when": map[string]any{"in_minutes": 15}, "note": "scan gmrs", "then": []any{map[string]any{"action": "wake"}},
	})
	var o leylinev1.Automation
	structured(t, once, &o)
	if at := time.Unix(0, o.GetWhen().GetSchedule().GetOnceAtNs()); time.Until(at) < 14*time.Minute || time.Until(at) > 16*time.Minute {
		t.Errorf("in_minutes 15 fires at %v", at)
	}

	// Somebody else's automation is in the daemon's list, and not in this conversation's.
	other := prepConversation(t, h.sock, h.client)[0]
	req := fmt.Sprintf(`{"name":"theirs","conversationId":%q,"when":{"schedule":{"everyMs":"600000"}},"then":[{"wake":{"note":"x"}}]}`, other)
	if _, _, err := runWithStdin(t, h.sock, req, "automations", "create", "-"); err != nil {
		t.Fatal(err)
	}
	var mine, every leylinev1.ListAutomationsResponse
	listed := h.must(t, "list_automations", nil)
	structured(t, listed, &mine)
	structured(t, h.must(t, "list_automations", map[string]any{"all": true}), &every)
	if len(mine.GetAutomations()) != 2 || len(every.GetAutomations()) != 3 {
		t.Errorf("this conversation's %d, all %d", len(mine.GetAutomations()), len(every.GetAutomations()))
	}
	if text := resultText(listed); !strings.Contains(text, "hourly GMRS log") || !strings.Contains(text, a.GetAutomationId()) || strings.Contains(text, "theirs") {
		t.Errorf("list text:\n%s", text)
	}

	cancelled := h.must(t, "cancel_automation", map[string]any{"automation": a.GetAutomationId()})
	if text := resultText(cancelled); !strings.Contains(text, `cancelled "hourly GMRS log"`) {
		t.Errorf("cancel: %s", text)
	}
	if again := h.must(t, "cancel_automation", map[string]any{"automation": a.GetAutomationId()}); !strings.Contains(resultText(again), "had already ended") {
		t.Errorf("a second cancel: %s", resultText(again))
	}
	if r := h.call(t, "cancel_automation", map[string]any{"automation": "1"}); !r.IsError || !strings.Contains(resultText(r), "by its id") {
		t.Errorf("a row number: %s", resultText(r))
	}

	// What the daemon would refuse is refused first, in plain words; what only it knows comes back
	// as its error.
	for _, c := range []struct {
		args map[string]any
		want string
	}{
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{}}, "when needs a schedule"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"every_minutes": 5, "daily_at": "08:00"}}, "give exactly one"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"every_minutes": 0.5}}, "at least 1"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"daily_at": "8am"}}, "HH:MM"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"in_minutes": 3000}}, "after it expires"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"every_minutes": 5}, "lasts_hours": 200}, "at most 168"},
		{map[string]any{"name": "x", "note": "n", "when": map[string]any{"every_minutes": 5}, "then": []any{map[string]any{"action": "record"}}}, "not available yet"},
		{map[string]any{"name": "x", "note": " ", "when": map[string]any{"every_minutes": 5}}, "note is required"},
	} {
		r := h.call(t, "create_automation", c.args)
		if !r.IsError || !strings.Contains(resultText(r), c.want) {
			t.Errorf("%v: want an error with %q, got %s", c.args, c.want, resultText(r))
		}
		noCommands(t, "create_automation", resultText(r))
	}
	for i := 0; i < 7; i++ {
		h.must(t, "create_automation", map[string]any{"name": fmt.Sprintf("n%d", i), "note": "n", "when": map[string]any{"daily_at": "08:00"}})
	}
	if r := h.call(t, "create_automation", map[string]any{"name": "ninth", "note": "n", "when": map[string]any{"daily_at": "08:00"}}); !r.IsError || !strings.Contains(resultText(r), "8 active automations") {
		t.Errorf("the ninth: %s", resultText(r))
	}
}
