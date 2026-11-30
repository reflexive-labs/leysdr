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

// Follow the traffic on GMRS: the whole band is refused with its halves on this radio, and the
// half that fits is watched at once by a carrier automation that listens and records.
func TestRunAssistantScriptedFollowGMRS(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "follow-gmrs", "follows", []string{
		`{"tool":"create_automation","args":{"name":"GMRS follow","when":{"carrier":{"range":"gmrs"}},"then":[{"action":"listen"},{"action":"record"}]}}`,
		`{"tool":"create_automation","args":{"name":"GMRS follow","when":{"carrier":{"range":"gmrs-462"}},"then":[{"action":"listen"},{"action":"record"},{"action":"note","name":"gmrs-follow.md","template":"{date} {time} {channel} {mhz} MHz {snr}"}]}}`,
		`{"text":"The whole of GMRS is too wide for this radio, so I am following the 462 MHz channels: each carrier is listened to and recorded.\n\n` + "```json" + `\n{\"watching_now\":true,\"range\":\"gmrs-462\"}\n` + "```" + `"}`,
	})
	names, details := failedChecks(res)
	// The refused first try is the one tool error, and the scenario does not check for none.
	if res.Failed != 0 {
		t.Errorf("failed %v %v", names, details)
	}
	raw, _ := os.ReadFile(filepath.Join(res.Dir, "transcript.md"))
	for _, want := range []string{"gmrs-462 and gmrs-467", "watching 462.538 MHz to 462.738 MHz on radio-a.cf32 now", "it listens to the carrier"} {
		if !strings.Contains(string(raw), want) {
			t.Errorf("the run's tool results lack %q:\n%s", want, raw)
		}
	}
	// A monitor in the turn instead of an automation fails it.
	res = runScripted(t, env, "follow-gmrs", "monitors", []string{
		`{"tool":"monitor","args":{"range":"gmrs-462","duration_s":2}}`,
		`{"text":"Nothing yet.\n\n` + "```json" + `\n{\"watching_now\":true,\"range\":\"gmrs-462\"}\n` + "```" + `"}`,
	})
	if res.Failed == 0 {
		t.Error("a script that monitored instead of making an automation passed")
	}
}

// Channel 18's repeater: a carrier automation on that channel alone that notifies.
func TestRunAssistantScriptedRepeaterCh18(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "repeater-ch18", "notifies", []string{
		`{"tool":"create_automation","args":{"name":"ch18 repeater","when":{"carrier":{"range":"ch18","min_hold_s":1}},"then":[{"action":"notify","to":"macos"}]}}`,
		`{"text":"I will post a notification when channel 18 (462.625 MHz) comes up.\n\n` + "```json" + `\n{\"channel\":\"ch18\",\"mhz\":462.625}\n` + "```" + `"}`,
	})
	wantPassed(t, res)
	raw, _ := os.ReadFile(filepath.Join(res.Dir, "transcript.md"))
	if !strings.Contains(string(raw), "462.619 MHz to 462.631 MHz") || !strings.Contains(string(raw), "watching 462.619 MHz to 462.631 MHz on radio-a.cf32 now") {
		t.Errorf("the automation is not narrowed to ch18:\n%s", raw)
	}
	// The whole band is not that channel.
	res = runScripted(t, env, "repeater-ch18", "whole band", []string{
		`{"tool":"create_automation","args":{"name":"ch18 repeater","when":{"carrier":{"range":"gmrs-462"}},"then":[{"action":"notify","to":"macos"}]}}`,
		`{"text":"Watching.\n\n` + "```json" + `\n{\"channel\":\"ch18\",\"mhz\":462.625}\n` + "```" + `"}`,
	})
	if res.Failed == 0 {
		t.Error("a script that watched the whole band passed")
	}
}

// Every over for an hour: a carrier automation with a note action and lasts_hours 1.
func TestRunAssistantScriptedLogGMRSOvers(t *testing.T) {
	env := automationEnv(t)
	res := runScripted(t, env, "log-gmrs-overs", "notes", []string{
		`{"tool":"create_automation","args":{"name":"GMRS overs","when":{"carrier":{"range":"gmrs-462","edge":"down"}},"lasts_hours":1,"then":[{"action":"note","name":"gmrs-overs.csv","template":"{date} {time},{channel},{mhz},{held},{snr}"}]}}`,
		`{"text":"Every over on the 462 MHz GMRS channels goes into gmrs-overs.csv for the next hour.\n\n` + "```json" + `\n{\"note\":\"gmrs-overs.csv\",\"lasts_hours\":1}\n` + "```" + `"}`,
	})
	wantPassed(t, res)
	raw, _ := os.ReadFile(filepath.Join(res.Dir, "transcript.md"))
	if !strings.Contains(string(raw), "when a carrier goes down") || !strings.Contains(string(raw), "ley://notes/gmrs-overs.csv") {
		t.Errorf("the run's tool results:\n%s", raw)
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
