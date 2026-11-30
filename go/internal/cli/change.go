// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"strings"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/ui"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// Changes made by other clients, rendered as sentences.
//
// An event carries the whole changed object and never a delta (invariant 6).
// That suits the wire but is noise on a terminal: `ley set mode am` in
// another terminal emits a channel event *and* a capture event -- the capture
// because every interactive write stamps its don't-disturb activity clock --
// and a state-dump renderer prints both, 26-character ids and all, into the
// middle of somebody's listening session.
//
// The mirror already holds the previous copy of every object, so the client
// can diff and report what moved. Rendering a diff is presentation; the daemon
// still sends whole objects and invariant 6 is untouched. A change gets a line
// only if the listener could act on it: a retune, a mode, a squelch, their
// audio going away. Activity timestamps and ids do not qualify.

// beforeEvent returns the mirror's copy of the object ev names, from before
// the event is folded in. It must be called before session.apply. A nil result
// means this session had not seen the object yet.
func (s *verbSession) beforeEvent(ev *leylinev1.Event) any {
	switch b := ev.Body.(type) {
	case *leylinev1.Event_Capture:
		if c := captureByID(s.State, b.Capture.CaptureId); c != nil {
			return c
		}
	case *leylinev1.Event_Channel:
		if c := channelByID(s.State, b.Channel.ChannelId); c != nil {
			return c
		}
	case *leylinev1.Event_Sink:
		if s.Sink != nil && s.Sink.SinkId == b.Sink.SinkId {
			return s.Sink
		}
	case *leylinev1.Event_Device:
		if d := deviceByID(s.State, b.Device.DeviceId); d != nil {
			return d
		}
	}
	return nil
}

// deviceByID finds a device in a state snapshot.
func deviceByID(state *leylinev1.GetStateResponse, id string) *leylinev1.DeviceDescriptor {
	if state == nil {
		return nil
	}
	for _, d := range state.Devices {
		if d.DeviceId == id {
			return d
		}
	}
	return nil
}

// change is one field that moved, split at the verb so that a write touching
// three knobs reads as one sentence ("set the mode to AM, the filter to
// 25.000 kHz and the squelch to -20 dBFS") rather than as three clauses each
// repeating "set".
type change struct{ verb, what string }

// changeLine renders one other-client event as a sentence, and reports whether
// the session's own channel is gone -- the one change a live verb cannot
// continue past. An empty line with ended false means nothing worth reporting
// moved.
func (s *verbSession) changeLine(before any, ev *leylinev1.Event) (line string, ended bool) {
	st := s.app.ErrStyle
	var what []change
	switch b := ev.Body.(type) {
	case *leylinev1.Event_Capture:
		was, _ := before.(*leylinev1.Capture)
		what = captureChanges(was, b.Capture, s.Capture, s.device.GetGainElements(), st)
	case *leylinev1.Event_Channel:
		was, _ := before.(*leylinev1.Channel)
		what, ended = s.channelChanges(was, b.Channel, st)
	case *leylinev1.Event_Sink:
		was, _ := before.(*leylinev1.Sink)
		what = sinkChanges(was, b.Sink, s.Sink, st)
	case *leylinev1.Event_Device:
		was, _ := before.(*leylinev1.DeviceDescriptor)
		what = deviceChanges(was, b.Device, s.device, st)
	}
	if len(what) == 0 {
		return "", ended
	}
	return whoChanged(ev.CausedBy) + " " + sentence(what), ended
}

// whoChanged returns a readable name for the client that caused an event. The
// id stays in --json, where a script might key on it.
func whoChanged(ci *leylinev1.ClientInfo) string {
	if ci == nil {
		return "something"
	}
	// The assistant's tool server dials as an MCP client labelled "assistant"
	// (docs/dev/assistant.md, "The tools"); it is named as itself, as the app names it.
	if ci.Kind == "mcp" && ci.Label == "assistant" {
		return "the assistant"
	}
	switch ci.Kind {
	case "cli":
		return "another terminal"
	case "app":
		return "the app"
	case "mcp":
		return "an agent"
	case "job":
		// An automation acts as a job-kind client under its own id, labelled with its name in
		// the daemon's quotes (AutomationRuntime.identity), and is named as the app names it.
		if strings.HasPrefix(ci.ClientId, "auto_") {
			if name := strings.Trim(ci.Label, `"`); name != "" {
				return fmt.Sprintf("the automation %q", name)
			}
			return "an automation"
		}
		return "a job"
	case "daemon":
		return "the daemon"
	}
	if ci.Label != "" {
		return ci.Label
	}
	return "another client"
}

// sentence words a run of changes, folding neighbours that share a verb into
// one clause.
func sentence(what []change) string {
	var clauses []string
	for i := 0; i < len(what); {
		j := i
		var objs []string
		for ; j < len(what) && what[j].verb == what[i].verb; j++ {
			objs = append(objs, what[j].what)
		}
		clauses = append(clauses, what[i].verb+" "+andList(objs))
		i = j
	}
	return andList(clauses)
}

// andList reads a list as English: "a", "a and b", "a, b and c".
func andList(parts []string) string {
	switch len(parts) {
	case 0:
		return ""
	case 1:
		return parts[0]
	case 2:
		return parts[0] + " and " + parts[1]
	}
	return strings.Join(parts[:len(parts)-1], ", ") + " and " + parts[len(parts)-1]
}

// captureChanges lists what moved on the capture this session is riding on.
// Everything else about a capture -- its activity clock above all, which every
// interactive write in every terminal stamps -- is bookkeeping a listener
// cannot act on.
func captureChanges(was, now, ours *leylinev1.Capture, els []*leylinev1.GainElement, st ui.Style) []change {
	if ours == nil || now.CaptureId != ours.CaptureId || was == nil {
		return nil
	}
	var out []change
	if was.CenterHz != now.CenterHz {
		out = append(out, change{"retuned", "the radio to " + units.FormatFrequency(now.CenterHz)})
	}
	if was.SampleRate != now.SampleRate {
		out = append(out, change{"set", "the sample rate to " + units.FormatFrequency(now.SampleRate)})
	}
	if g := gainChange(was.Gains, now.Gains, els); g != "" {
		out = append(out, change{"set", g})
	}
	if was.State != now.State {
		// State unset is the destroy tombstone, not a state the radio is in;
		// printing the enum word there says "state unspecified" for "gone".
		if now.State == leylinev1.CaptureState_CAPTURE_STATE_UNSPECIFIED {
			out = append(out, change{"stopped", "this radio"})
		} else {
			out = append(out, change{"left", "the radio " + inkState(st, stateWord(now.State.String()))})
		}
	}
	return out
}

// gainChange words the first gain element that moved. Every element is on the
// event (full state), but a person setting gain sets one. The level is in the
// words every gain line uses (stageLevel), with the stage named on a radio with
// several: "the gain to 30 dB", "the gain to VGA 20 dB", "the gain to AMP on".
func gainChange(was, now []*leylinev1.GainState, els []*leylinev1.GainElement) string {
	prev := map[string]*leylinev1.GainState{}
	for _, g := range was {
		prev[g.Element] = g
	}
	for _, g := range now {
		p := prev[g.Element]
		if p == nil || (p.Auto == g.Auto && p.Db == g.Db) {
			continue
		}
		level := stageLevel(g, gainElement(els, g.Element))
		if len(now) > 1 {
			level = g.Element + " " + level
		}
		return "the gain to " + level
	}
	return ""
}

// channelChanges lists what moved on a channel. Only this session's own
// channel is reported field by field. Other channels' settings are not
// reported, but a channel joining or leaving the shared capture is.
func (s *verbSession) channelChanges(was, now *leylinev1.Channel, st ui.Style) ([]change, bool) {
	ours := s.Channel != nil && now.ChannelId == s.Channel.ChannelId
	// The daemon marks a destroyed channel by emitting it one last time with
	// its state unset (SessionStore.destroyChannel). That is the whole wire
	// signal, so a renderer that prints the enum name says STATE_UNSPECIFIED
	// where it means "gone".
	gone := now.State == leylinev1.ChannelState_CHANNEL_STATE_UNSPECIFIED
	if !ours {
		return otherChannelChanges(s.State, was, now, gone), false
	}
	if gone {
		return []change{{"stopped", "this channel"}}, true
	}
	var out []change
	if was == nil {
		return nil, false
	}
	if was.State != now.State {
		switch now.State {
		case leylinev1.ChannelState_OUT_OF_CAPTURE:
			out = append(out, change{"retuned", "the radio away from this channel (" + st.Cmd("ley tune") + " again to follow)"})
		case leylinev1.ChannelState_CHANNEL_ACTIVE:
			out = append(out, change{"brought", "the radio back to this channel"})
		}
	}
	if was.OffsetHz != now.OffsetHz {
		out = append(out, change{"moved", "this channel to " + channelFreqLabel(s.State, now)})
	}
	if was.Mode != now.Mode {
		out = append(out, change{"set", "the mode to " + strings.ToUpper(leyline.ModeName(now.Mode))})
	}
	if was.BandwidthHz != now.BandwidthHz {
		out = append(out, change{"set", "the filter to " + units.FormatFrequency(uint64(now.BandwidthHz))})
	}
	if squelchMoved(was.SquelchDb, now.SquelchDb) {
		if units.SquelchOff(now.SquelchDb) {
			out = append(out, change{"turned", "the squelch off"})
		} else {
			out = append(out, change{"set", fmt.Sprintf("the squelch to %.0f dBFS", now.SquelchDb) + autoSuffix(now)})
		}
	}
	return out, false
}

// otherChannelChanges reports only a channel arriving on or leaving the
// capture this session shares -- both move the radio's load and neither is
// visible any other way.
func otherChannelChanges(state *leylinev1.GetStateResponse, was, now *leylinev1.Channel, gone bool) []change {
	switch {
	case gone && was != nil:
		return []change{{"closed", "the channel at " + channelFreqLabel(state, now)}}
	case !gone && was == nil:
		return []change{{"opened", fmt.Sprintf("a channel at %s (%s)", channelFreqLabel(state, now), strings.ToUpper(leyline.ModeName(now.Mode)))}}
	}
	return nil
}

// squelchMoved compares two squelch settings, where NaN means off and NaN !=
// NaN: a plain comparison would report a change on every event of an
// unsquelched channel.
func squelchMoved(was, now float64) bool {
	if units.SquelchOff(was) || units.SquelchOff(now) {
		return units.SquelchOff(was) != units.SquelchOff(now)
	}
	return was != now
}

// sinkChanges reports what moved on this session's own audio sink. A sink that
// has been detached is emitted one last time with its state unset, the same
// tombstone the channel uses.
func sinkChanges(was, now, ours *leylinev1.Sink, st ui.Style) []change {
	if ours == nil || now.SinkId != ours.SinkId {
		return nil
	}
	if now.State == leylinev1.SinkState_SINK_STATE_UNSPECIFIED {
		return []change{{"stopped", "the audio (" + st.Cmd("ley tune") + " again to get it back)"}}
	}
	if was == nil {
		return nil
	}
	wv, nv := was.GetSystemAudio(), now.GetSystemAudio()
	if wv == nil || nv == nil || wv.GetVolume() == nv.GetVolume() {
		return nil
	}
	if nv.GetVolume() == 0 {
		return []change{{"muted", "the audio"}}
	}
	return []change{{"set", fmt.Sprintf("the volume to %.2f", nv.GetVolume())}}
}

// deviceChanges reports the radio this session is listening through leaving or
// coming back. Other devices are not reported.
func deviceChanges(was, now, ours *leylinev1.DeviceDescriptor, st ui.Style) []change {
	if ours == nil || now.DeviceId != ours.DeviceId || was == nil || was.State == now.State {
		return nil
	}
	switch now.State {
	case leylinev1.DeviceState_DISCONNECTED:
		return []change{{"unplugged", "the radio (" + st.Cmd("ley devices") + " lists what is left)"}}
	case leylinev1.DeviceState_AVAILABLE, leylinev1.DeviceState_IN_USE:
		return []change{{"plugged", "the radio back in"}}
	case leylinev1.DeviceState_NOT_ANSWERING:
		return []change{{"left", "the radio alone: " + st.Err(now.StateDetail)}}
	}
	return nil
}
