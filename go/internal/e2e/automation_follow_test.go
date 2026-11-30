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
	"github.com/reflexive-labs/leysdr/go/internal/assistant"
)

// Following the traffic, end to end (docs/plans/automation.md, AU-5 after AU-3): the scripted
// assistant, through `ley ask` and the real worker, makes a carrier automation with listen,
// record and a note on band_keyed, a carrier keyed on and off at 146.4 MHz. A terminal is
// listening on the file radio's centre, so the automation shares that capture and says so. It
// fires with nobody connected; a recording part is written, the note has a line, and
// list_automations reports the firing, the recording and the note in words. The daemon runs with
// --no-audio, because the automation listens on a channel of its own when the conversation's
// starter has none on the radio.
func TestTheAssistantFollowsACarrier(t *testing.T) {
	fixture := bandKeyed(t)
	r := newAskRig(t, true, "--no-audio")
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.mustLey("", "play", fixture, "--no-audio", "--loop", "--persistent", "--json")

	r.setScript(
		`{"tool":"create_automation","args":{"name":"e2e follow","when":{"carrier":{"range":"146.24M..146.9M"}},"then":[{"action":"listen"},{"action":"record"},{"action":"note","name":"e2e-follow.md","template":"{time} {frequency} {snr}"}]}}`,
		`{"text":"Following 146.24 to 146.9 MHz."}`,
		`{"tool":"list_automations","args":{}}`,
		`{"text":"Listed."}`,
	)
	out, errOut, code := r.ask("follow the traffic on 146.24 to 146.9 MHz and record it")
	if code != 0 {
		t.Fatalf("ley ask exited %d:\n%s\n%s", code, out, errOut)
	}
	made := r.newest().GetTurns()[1].GetTools()[0]
	if made.GetTool() != "create_automation" || made.GetIsError() || made.GetReason() != "" {
		t.Fatalf("the automation the assistant made: %v", made)
	}
	for _, want := range []string{
		"when a carrier comes up in 146.240 MHz to 146.900 MHz (2 m amateur)",
		"watching 146.240 MHz to 146.900 MHz on band_keyed.cf32 now, sharing the radio with a terminal's channel on 146.000 MHz; nothing was moved for it",
	} {
		if !strings.Contains(made.GetResultText(), want) {
			t.Errorf("create_automation's result lacks %q:\n%s", want, made.GetResultText())
		}
	}
	var a leylinev1.Automation
	if err := protojson.Unmarshal([]byte(made.GetResultJson()), &a); err != nil {
		t.Fatal(err)
	}

	fired := waitFired(t, r, a.GetAutomationId(), "noted")
	summary := fired.GetLastResult().GetSummary()
	// The carrier is at 146.4 MHz; the detector's centre lands a few kHz either side of it.
	for _, want := range []string{"listening on 146.", "recording job_", "noted in e2e-follow.md"} {
		if !strings.Contains(summary, want) {
			t.Errorf("the firing's summary lacks %q: %s", want, summary)
		}
	}
	recordID := ""
	for _, word := range strings.Fields(summary) {
		if strings.HasPrefix(word, "job_") {
			recordID = strings.Trim(word, ",.")
		}
	}
	var parts []string
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(200 * time.Millisecond) {
		parts, _ = filepath.Glob(filepath.Join(r.dir, "recordings", recordID, "*.wav"))
		if len(parts) > 0 && jobEnded(t, r.env, recordID) {
			break
		}
	}
	if len(parts) == 0 {
		t.Fatalf("the recording %s has no part", recordID)
	}
	if note, _ := r.mustLey("", "notes", "show", "e2e-follow.md"); !strings.Contains(note, " 146.") || !strings.Contains(note, " dB") {
		t.Errorf("the note's line: %q", note)
	}

	out, errOut, code = r.ask("--continue", "what has it caught?")
	if code != 0 {
		t.Fatalf("ley ask --continue exited %d:\n%s\n%s", code, out, errOut)
	}
	cs := calls(r.newest())
	listed := cs[len(cs)-1]
	if listed.GetTool() != "list_automations" || listed.GetIsError() {
		t.Fatalf("the list: %v", listed)
	}
	for _, want := range []string{
		`"e2e follow" (` + a.GetAutomationId() + "), active", "radio: watching 146.240 MHz to 146.900 MHz", "fired ",
		"ley://recordings/" + recordID, "note: ley://notes/e2e-follow.md",
	} {
		if !strings.Contains(listed.GetResultText(), want) {
			t.Errorf("list_automations lacks %q:\n%s", want, listed.GetResultText())
		}
	}
}

// A radio wake is received text: the scripted assistant makes a carrier automation that wakes it,
// the daemon starts a RADIO_WAKE turn when the carrier comes up, and from then on a call that
// loses data asks every time, AUTO or not.
func TestARadioWakeTaintsTheConversation(t *testing.T) {
	fixture := bandKeyed(t)
	r := newAskRig(t, true, "--no-audio")
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.mustLey("", "play", fixture, "--no-audio", "--loop", "--persistent", "--json")
	r.setScript(
		`{"tool":"create_automation","args":{"name":"e2e wake","when":{"carrier":{"range":"146.24M..146.9M"}},"max_firings":1,"note":"say what came up","then":[{"action":"wake"}]}}`,
		`{"text":"I will look when it comes up."}`,
		`{"text":"A carrier came up at 146.400 MHz."}`,
		`{"tool":"remove_bookmark","args":{"bookmark":"e2e-nothing"}}`,
		`{"text":"Done."}`,
	)
	out, errOut, code := r.ask("wake me when something comes up on 146.24 to 146.9 MHz")
	if code != 0 {
		t.Fatalf("ley ask exited %d:\n%s\n%s", code, out, errOut)
	}
	cv := r.newest()
	var woken *leylinev1.Conversation
	for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		woken = r.conversation(cv.GetConversationId())
		if len(woken.GetTurns()) == 4 && woken.GetState() == leylinev1.ConversationState_CONVERSATION_IDLE {
			break
		}
	}
	turns := woken.GetTurns()
	if len(turns) != 4 || turns[2].GetOrigin() != leylinev1.MessageOrigin_MESSAGE_ORIGIN_RADIO_WAKE {
		t.Fatalf("the radio never woke the conversation: %v", woken)
	}
	if !strings.Contains(turns[2].GetText(), "carrier up at 146.") {
		t.Errorf("the wake does not say what came up: %q", turns[2].GetText())
	}

	// In AUTO (--yes) a removal still asks, because the conversation read the radio's words.
	out, errOut, code = r.ask("--continue", "remove the e2e-nothing bookmark", "--yes")
	if code != 0 {
		t.Fatalf("ley ask --continue exited %d:\n%s\n%s", code, out, errOut)
	}
	asked := false
	for _, st := range askStates(t, out) {
		asked = asked || st.GetState() == leylinev1.ConversationState_CONVERSATION_WAITING
	}
	cs := calls(r.newest())
	rm := cs[len(cs)-1]
	if !asked || rm.GetTool() != "remove_bookmark" || !strings.Contains(rm.GetReason(), assistant.ReceivedReason) {
		t.Errorf("after a radio wake the removal ran without asking (asked %v): %v", asked, rm)
	}
	if mode := r.newest().GetMode(); mode != leylinev1.ApprovalMode_APPROVAL_MODE_AUTO {
		t.Errorf("--yes left the conversation in %v", mode)
	}
}

// Somebody listening inside the watched range shares the radio: on a radio that tunes (an rtl_tcp
// server the test plays), a terminal listens on 146.52 MHz at the capture's centre, and the
// automation the assistant makes on 146.4 to 146.6 MHz, which a watch cannot see across the
// centre, moves the radio's centre to 146.72 MHz under the terminal's channel, which stays on
// 146.52 MHz, and says so.
func TestACarrierAutomationSharesAListenersRadio(t *testing.T) {
	server := startRTLTCP(t)
	r := newAskRig(t, true, "--no-audio")
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.mustLey("", "devices", "attach", "rtltcp", server.endpoint())
	r.mustLey("", "tune", "146.52", "--no-audio", "--persistent")
	r.setScript(
		`{"tool":"create_automation","args":{"name":"e2e share","when":{"carrier":{"range":"146.4M..146.6M"}},"then":[{"action":"note","name":"e2e-share.md"}]}}`,
		`{"text":"Watching."}`,
	)
	out, errOut, code := r.ask("watch 146.4 to 146.6 MHz while I listen")
	if code != 0 {
		t.Fatalf("ley ask exited %d:\n%s\n%s", code, out, errOut)
	}
	made := r.newest().GetTurns()[1].GetTools()[0]
	text := made.GetResultText()
	for _, want := range []string{"watching 146.400 MHz to 146.600 MHz on ", " now, sharing the radio with ", "channel on 146.520 MHz; moved the radio's centre to 146.720 MHz to fit both."} {
		if !strings.Contains(text, want) {
			t.Errorf("create_automation's result lacks %q:\n%s", want, text)
		}
	}
	st := r.state()
	caps := list(st, "captures")
	if len(caps) != 1 || caps[0].(map[string]any)["centerHz"] != "146720000" {
		t.Errorf("the capture did not move to 146.72 MHz: %v", caps)
	}
	chans := list(st, "channels")
	if len(chans) != 1 || chans[0].(map[string]any)["offsetHz"] != "-200000" {
		t.Errorf("the terminal's channel is not still on 146.52 MHz: %v", chans)
	}
}

// Somebody listening too far away on the only radio keeps it: a terminal listens on 146.52 MHz,
// and the GMRS automation the assistant makes, 316 MHz away, waits, says who has the radio and
// why the two cannot share it, and leaves their channel where it was.
func TestACarrierAutomationWaitsForAListener(t *testing.T) {
	server := startRTLTCP(t)
	r := newAskRig(t, true, "--no-audio")
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.mustLey("", "devices", "attach", "rtltcp", server.endpoint())
	r.mustLey("", "tune", "146.52", "--no-audio", "--persistent")
	r.setScript(
		`{"tool":"create_automation","args":{"name":"e2e GMRS","when":{"carrier":{"range":"gmrs-462"}},"then":[{"action":"record"}]}}`,
		`{"text":"Waiting."}`,
	)
	out, errOut, code := r.ask("record the traffic on GMRS")
	if code != 0 {
		t.Fatalf("ley ask exited %d:\n%s\n%s", code, out, errOut)
	}
	made := r.newest().GetTurns()[1].GetTools()[0]
	text := made.GetResultText()
	for _, want := range []string{"waiting for the radio: ", "is listening on 146.520 MHz", "do not fit in one capture of ", "starts watching on its own when the radio is free", "nothing of yours was paused"} {
		if !strings.Contains(text, want) {
			t.Errorf("create_automation's result lacks %q:\n%s", want, text)
		}
	}
	st := r.state()
	chans := list(st, "channels")
	if len(chans) != 1 {
		t.Fatalf("channels: %v", chans)
	}
	caps := list(st, "captures")
	if len(caps) != 1 || caps[0].(map[string]any)["centerHz"] != "146520000" {
		t.Errorf("the listener's capture moved: %v", caps)
	}
}

// bandKeyed is the fixture's path, skipping the test without it.
func bandKeyed(t *testing.T) string {
	t.Helper()
	fixture, err := filepath.Abs("../../../fixtures/band_keyed.cf32")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(fixture); err != nil {
		t.Skipf("fixture missing (%v); run `go run ./cmd/leyfix generate --out ../../../fixtures`", err)
	}
	return fixture
}

// waitFired waits for the automation to fire with a summary that says want.
func waitFired(t *testing.T, r *askRig, id, want string) *leylinev1.Automation {
	t.Helper()
	for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); time.Sleep(200 * time.Millisecond) {
		out, _ := r.mustLey("", "--json", "automations")
		var list leylinev1.ListAutomationsResponse
		if err := protojson.Unmarshal([]byte(out), &list); err != nil {
			t.Fatal(err)
		}
		for _, a := range list.GetAutomations() {
			if a.GetAutomationId() == id && a.GetFirings() >= 1 && strings.Contains(a.GetLastResult().GetSummary(), want) {
				return a
			}
		}
	}
	out, _ := r.mustLey("", "--json", "automations")
	t.Fatalf("the automation never fired:\n%s", out)
	return nil
}
