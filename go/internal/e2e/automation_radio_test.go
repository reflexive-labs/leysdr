// SPDX-License-Identifier: Apache-2.0

package e2e

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"google.golang.org/protobuf/encoding/protojson"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
)

// A carrier automation end to end (docs/plans/automation.md, AU-3): the real daemon plays
// band_keyed, a carrier keyed on and off at 146.4 MHz, and an automation made with `ley
// automations create` listens to it, records it and notes it. The daemon runs with --no-audio,
// because the automation's own channel plays on the speakers.
func TestCarrierAutomationAgainstRealDaemon(t *testing.T) {
	fixture, err := filepath.Abs("../../../fixtures/band_keyed.cf32")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(fixture); err != nil {
		t.Skipf("fixture missing (%v); run `go run ./cmd/leyfix generate --out ../../../fixtures`", err)
	}
	recordings := filepath.Join(t.TempDir(), "recordings")
	e, _ := setup(t, "--no-audio", "--recordings", recordings)
	e.mustRun("play", fixture, "--no-audio", "--loop", "--persistent", "--json")
	e.mustRun("stop", "all")

	req := filepath.Join(t.TempDir(), "follow.json")
	body := `{"name":"e2e follow","when":{"carrier":{"range":{"minHz":"146240000","maxHz":"146900000"}}},` +
		`"then":[{"listen":{}},{"record":{}},{"note":{"name":"e2e-carriers.md","template":"{time} {frequency} {band} {snr}"}}]}`
	if err := os.WriteFile(req, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	id := strings.TrimSpace(e.mustRun("automations", "create", req))
	if !strings.HasPrefix(id, "auto_") {
		t.Fatalf("ley automations create printed %q", id)
	}

	// The first transmission fires it: listen, a recording, a line in the note.
	var fired *leylinev1.Automation
	for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); time.Sleep(200 * time.Millisecond) {
		var list leylinev1.ListAutomationsResponse
		if err := protojson.Unmarshal([]byte(e.mustRun("--json", "automations")), &list); err != nil {
			t.Fatal(err)
		}
		for _, a := range list.GetAutomations() {
			if a.GetAutomationId() == id && a.GetFirings() >= 1 && strings.Contains(a.GetLastResult().GetSummary(), "noted") {
				fired = a
			}
		}
		if fired != nil {
			break
		}
	}
	if fired == nil {
		t.Fatalf("the automation never fired:\n%s", e.mustRun("--json", "automations"))
	}
	summary := fired.GetLastResult().GetSummary()
	for _, want := range []string{"listening on 146.400 MHz", "recording job_", "noted in e2e-carriers.md"} {
		if !strings.Contains(summary, want) {
			t.Errorf("the firing's summary lacks %q: %s", want, summary)
		}
	}
	if fired.GetRadio().GetState() != leylinev1.AutomationRadio_HOLDING {
		t.Errorf("the automation holds its range: %v", fired.GetRadio())
	}

	// The recording ends after the carrier drops, with the transmission in a part.
	recordID := ""
	for _, word := range strings.Fields(summary) {
		if strings.HasPrefix(word, "job_") {
			recordID = strings.Trim(word, ",.")
		}
	}
	var parts []string
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(200 * time.Millisecond) {
		parts, _ = filepath.Glob(filepath.Join(recordings, recordID, "*.wav"))
		if len(parts) > 0 && jobEnded(t, e, recordID) {
			break
		}
	}
	if len(parts) == 0 {
		t.Errorf("the recording %s has no part under %s", recordID, recordings)
	}

	if note := e.mustRun("notes", "show", "e2e-carriers.md"); !strings.Contains(note, "146.400 MHz 2 m amateur") {
		t.Errorf("the note's line: %q", note)
	}
	list := e.mustRun("automations")
	for _, want := range []string{"e2e follow", "carrier up in 146.24–146.9 MHz ≥8 dB", "listen, record, note e2e-carriers.md", "active", " of 100"} {
		if !strings.Contains(list, want) {
			t.Errorf("ley automations lacks %q:\n%s", want, list)
		}
	}
	if out := e.mustRun("automations", "cancel", id); !strings.Contains(out, "cancelled") {
		t.Errorf("cancel printed %q", out)
	}
}

// jobEnded reports whether the daemon's state has the job in a terminal state.
func jobEnded(t *testing.T, e *env, id string) bool {
	t.Helper()
	var st leylinev1.GetStateResponse
	if err := protojson.Unmarshal([]byte(e.mustRun("state", "--json")), &st); err != nil {
		t.Fatal(err)
	}
	for _, j := range st.GetJobs() {
		if j.GetJobId() == id {
			return j.GetState() != leylinev1.JobState_RUNNING && j.GetState() != leylinev1.JobState_DEGRADED
		}
	}
	return false
}
