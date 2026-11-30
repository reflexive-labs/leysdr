// SPDX-License-Identifier: Apache-2.0

package e2e

import (
	"context"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// Notes and automations end to end (docs/plans/automation.md, AU-1 and AU-2): `ley notes` against
// the real daemon's notes folder, and a once schedule made with `ley automations create` waking
// the real `ley worker assistant`, scripted, in a conversation the test started.
func TestNotesAndAutomationsAgainstRealDaemon(t *testing.T) {
	r := newAskRig(t, true)
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.setScript(`{"text":"Woken, and nothing to report."}`)

	if out, _ := r.mustLey("", "notes", "append", "e2e-log.md", "first line"); out != "ley://notes/e2e-log.md\n" {
		t.Errorf("ley notes append printed %q", out)
	}
	r.mustLey("second line\n", "notes", "append", "e2e-log.md")
	if out, _ := r.mustLey("", "notes", "show", "e2e-log.md"); out != "first line\nsecond line\n" {
		t.Errorf("ley notes show printed %q", out)
	}
	path, _ := r.mustLey("", "notes", "path", "e2e-log.md")
	if want := filepath.Join(r.data, "notes", "e2e-log.md"); strings.TrimSpace(path) != want {
		t.Errorf("ley notes path printed %q, want %s", path, want)
	}
	if raw, err := os.ReadFile(strings.TrimSpace(path)); err != nil || string(raw) != "first line\nsecond line\n" {
		t.Errorf("the note's file holds %q (%v)", raw, err)
	}
	r.mustLey("", "notes", "delete", "e2e-log.md", "--yes")
	if out, _ := r.mustLey("", "notes"); !strings.Contains(out, "(no notes;") {
		t.Errorf("ley notes after the delete:\n%s", out)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c, err := leyline.Dial(ctx, r.socket, leyline.WithLabel("e2e"))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	cv, err := c.Assistant.StartConversation(ctx, &leylinev1.StartConversationRequest{})
	if err != nil {
		t.Fatal(err)
	}
	at := time.Now().Add(1500 * time.Millisecond).UnixNano()
	req := `{"name":"e2e wake","conversationId":"` + cv.GetConversationId() + `","when":{"schedule":{"onceAtNs":"` +
		strconv.FormatInt(at, 10) + `"}},"then":[{"wake":{"note":"say what you see"}}]}`
	out, _ := r.mustLey(req, "automations", "create", "-")
	id := strings.TrimSpace(out)
	if !strings.HasPrefix(id, "auto_") {
		t.Fatalf("ley automations create printed %q", out)
	}

	var woken *leylinev1.Conversation
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		woken = r.conversation(cv.GetConversationId())
		if len(woken.GetTurns()) == 2 && woken.GetState() == leylinev1.ConversationState_CONVERSATION_IDLE {
			break
		}
	}
	turns := woken.GetTurns()
	if len(turns) != 2 {
		t.Fatalf("the wake never finished a turn: %v", woken)
	}
	if turns[0].GetOrigin() != leylinev1.MessageOrigin_MESSAGE_ORIGIN_SCHEDULE_WAKE || turns[0].GetAutomationId() != id ||
		!strings.HasPrefix(turns[0].GetText(), `<wake automation="`+id+`"`) {
		t.Errorf("the woken turn is the daemon's: %v", turns[0])
	}
	if !strings.Contains(turns[1].GetText(), "Woken, and nothing to report.") {
		t.Errorf("the worker answered the wake with %q", turns[1].GetText())
	}

	list, _ := r.mustLey("", "automations")
	for _, want := range []string{"e2e wake", "completed (once)", "1 of 100"} {
		if !strings.Contains(list, want) {
			t.Errorf("ley automations lacks %q:\n%s", want, list)
		}
	}
	if _, err := os.Stat(filepath.Join(r.store, "automations.json")); err != nil {
		t.Errorf("the automations are kept in the store: %v", err)
	}
}

// The assistant's side (AU-5): asked through `ley ask`, the scripted assistant makes a once
// automation with create_automation, without a question; the daemon wakes the worker, which
// records the turn as a wake and writes a note in it.
func TestTheAssistantSchedulesItselfAndWritesANote(t *testing.T) {
	r := newAskRig(t, true)
	r.mustLey("", "ai", "use", "assistant", "anthropic", "claude-sonnet-5-5")
	r.setScript(
		`{"tool":"create_automation","args":{"name":"e2e note","when":{"in_minutes":0.05},"note":"append 'woken by the schedule' to e2e-wake.md"}}`,
		`{"text":"I will write e2e-wake.md in a few seconds."}`,
		`{"tool":"write_note","args":{"name":"e2e-wake.md","text":"woken by the schedule"}}`,
		`{"text":"Wrote e2e-wake.md."}`,
	)
	out, errOut, code := r.ask("in a few seconds, note that you were woken")
	if code != 0 {
		t.Fatalf("ley ask exited %d:\n%s\n%s", code, out, errOut)
	}
	cv := r.newest()
	made := cv.GetTurns()[1].GetTools()[0]
	if made.GetTool() != "create_automation" || made.GetIsError() || made.GetReason() != "" ||
		!strings.Contains(made.GetResultJson(), `"conversationId":"`+cv.GetConversationId()+`"`) {
		t.Fatalf("the automation the assistant made: %v", made)
	}

	var woken *leylinev1.Conversation
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		woken = r.conversation(cv.GetConversationId())
		if len(woken.GetTurns()) == 4 && woken.GetState() == leylinev1.ConversationState_CONVERSATION_IDLE {
			break
		}
	}
	turns := woken.GetTurns()
	if len(turns) != 4 {
		t.Fatalf("the wake never finished a turn: %v", woken)
	}
	if turns[2].GetOrigin() != leylinev1.MessageOrigin_MESSAGE_ORIGIN_SCHEDULE_WAKE {
		t.Errorf("the third turn is not the wake: %v", turns[2])
	}
	if note := turns[3].GetTools()[0]; note.GetTool() != "write_note" || note.GetIsError() || turns[3].GetText() != "Wrote e2e-wake.md." {
		t.Errorf("the woken turn: %v", turns[3])
	}
	if out, _ := r.mustLey("", "notes", "show", "e2e-wake.md"); out != "woken by the schedule\n" {
		t.Errorf("the note holds %q", out)
	}
	raw, err := os.ReadFile(filepath.Join(r.data, "conversations", cv.GetConversationId(), "transcript.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"wake":{"origin":"schedule","automation_id":"auto_`) || !strings.Contains(string(raw), `[Wake: the daemon started this turn`) {
		t.Errorf("the transcript does not keep the wake as a wake:\n%s", raw)
	}
}
