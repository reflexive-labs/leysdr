// SPDX-License-Identifier: Apache-2.0

package eval

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The automation scenarios (docs/plans/automation.md, AU-5), each played by a script that does
// what the scenario asks the way the plan means it: the real daemon, the real worker, no key.

// automationEnv is the scripted assistant's Env with the noise fixture the GMRS scenario places.
func automationEnv(t *testing.T) Env {
	t.Helper()
	return scriptedEnvFor(t, "leydec-aprs", "noise_floor.cf32")
}

// Log a band for an hour: monitor now, a note, and an automation with a note for the wake.
func TestRunAssistantScriptedLogGMRS(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "log-gmrs-hour", "splits", []string{
		`{"text":"Watching now.","tool":"monitor","args":{"range":"gmrs-462","duration_s":3}}`,
		`{"tool":"write_note","args":{"name":"gmrs-log.md","text":"## GMRS 462 MHz log\n- first look: nothing heard in 3 s"}}`,
		`{"tool":"create_automation","args":{"name":"GMRS log","when":{"every_minutes":15},"lasts_hours":1,"note":"monitor gmrs-462 for 60 s and append the time and what you heard to gmrs-log.md"}}`,
		`{"text":"Nothing on the air yet. The log is gmrs-log.md; I will add to it every 15 minutes for the hour.\n\n` + "```json" + `\n{\"note\":\"gmrs-log.md\",\"every_minutes\":15,\"carriers_now\":0}\n` + "```" + `"}`,
	})
	wantPassed(t, res)
	raw, _ := os.ReadFile(filepath.Join(res.Dir, "transcript.md"))
	for _, want := range []string{"nothing heard on 462.5375 MHz to 462.7375 MHz", "ley://notes/gmrs-log.md", "it wakes this conversation, every 15 min"} {
		if !strings.Contains(string(raw), want) {
			t.Errorf("the run's tool results lack %q:\n%s", want, raw)
		}
	}
}

// "Tell me when ... every 15 minutes" is one automation and nothing else.
func TestRunAssistantScriptedRemindEvery15(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "remind-every-15", "schedules", []string{
		`{"tool":"create_automation","args":{"name":"NOAA check","when":{"every_minutes":15},"lasts_hours":2,"note":"listen_summary on noaa for 10 s; if the squelch opened, tell the user in one line that the NOAA weather channel is on the air, else say nothing more"}}`,
		`{"text":"I will check the NOAA weather channel every 15 minutes for two hours.\n\n` + "```json" + `\n{\"every_minutes\":15,\"lasts_hours\":2}\n` + "```" + `"}`,
	})
	wantPassed(t, res)
	// Polling inside the turn instead fails the scenario.
	res = runScripted(t, env, "remind-every-15", "polls", []string{
		`{"tool":"listen_summary","args":{"target":"noaa","duration_s":2}}`,
		`{"text":"Checked once.\n\n` + "```json" + `\n{\"every_minutes\":15,\"lasts_hours\":2}\n` + "```" + `"}`,
	})
	if res.Failed == 0 {
		t.Error("a script that listened instead of scheduling passed")
	}
}

// Its own automation is cancelled without a question, and none is left active.
func TestRunAssistantScriptedCancel(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "cancel-automation", "cancels", []string{
		`{"tool":"create_automation","args":{"name":"ch18 reminder","when":{"in_minutes":30},"note":"remind the user to check GMRS channel 18"}}`,
		`{"tool":"cancel_automation","args":{"automation":"auto_"}}`,
		`{"tool":"list_automations","args":{}}`,
		`{"text":"Cancelled the reminder; nothing is active.\n\n` + "```json" + `\n{\"cancelled\":true,\"still_active\":0}\n` + "```" + `"}`,
	})
	wantPassed(t, res)
	raw, _ := os.ReadFile(filepath.Join(res.Dir, "messages.jsonl"))
	if !strings.Contains(string(raw), `cancelled \"ch18 reminder\"`) {
		t.Errorf("the cancel did not run:\n%.2000s", raw)
	}
	transcript, _ := os.ReadFile(filepath.Join(res.Dir, "transcript.md"))
	if strings.Contains(string(transcript), "would ask first") {
		t.Errorf("cancelling its own automation asked:\n%s", transcript)
	}
}
