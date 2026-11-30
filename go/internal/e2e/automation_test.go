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
