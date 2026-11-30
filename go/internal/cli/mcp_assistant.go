// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"fmt"
	"strings"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/internal/words"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// What the assistant's tool server knows that `ley mcp`'s does not (docs/dev/assistant.md, "The
// radio and the user's own channels"): who the person talking to the assistant is. The worker
// passes the client the newest message came from, and the server counts that client's channels
// as the user's own, as it counts its own: the app's channel is the same person's who asked, so a
// tune moves it (the window follows a channel made on its radio) and a scan pauses it and hands
// the radio back. A channel somebody else is only listening on is paused too, and the result says
// whose it was. What is never paused without take_over: a recording, a decoder or any other job,
// a sweep, and on set and stop another client's channel itself. `ley mcp` keeps the rule it had:
// only its own claims never count.

// assistantInstructions is what the assistant reads about the server, in place of
// mcpInstructions: the same answers and honesty rule, with the radio shared as this server
// shares it, and no rule to ask the user first, since the assistant's gate decides what asks.
const assistantInstructions = `Leyline is a software-defined radio: one daemon owns the radio, and these tools drive it the way the ley command does. Every tool's result is two text blocks: first what the ley verb would have said (the decisions a tune made, the scan table, the squelch that never opened), then the proto3 JSON mapping of the leyline.v1 messages. Read the sentences; parse the JSON. A bare frequency number is MHz (146.52); add a unit to be exact (1010k, 146520000); presets such as noaa and calling are accepted where a frequency is.

A daemon restart shows in get_state: DaemonInfo.pid and startedAtNs change and the event sequence starts over; daemon_logs says why. A job started before a restart is gone with it, except a decode job started with keep, which comes back as the same job.

Only one thing can use the radio at a time. Your own channels, the channels of the client the user is talking to you from, and a channel somebody is only listening on never stop a call: tune, set, scan, snapshot, listen_summary, record, start_decode_job and watch pause them and say whose they were; a scan, a recording or a decoder hands the radio back when it ends, and so do snapshot and listen_summary unless the app followed the channel they made. A recording, a decoder or another job on the radio is refused, as is setting or stopping another client's channel: the refusal names it, and take_over: true insists. dry_run: true on scan, start_decode_job, watch and record says where the job would go and whom it would pause, and starts nothing.

help returns the ley help topics, and list_bands and list_presets the names a frequency argument accepts. The bookmarks (list_bookmarks, add_bookmark, remove_bookmark, import_chirp) are the user's own file, shared with the Mac app; import_chirp has dry_run to show what it would write first. watch has no shell notifier; that is for a person to set up. A decode job started without keep ends with this conversation; a recording does not -- it is written to disk and stays there.

monitor watches one band for up to 5 minutes and returns the carriers that came and went; scan sweeps. write_note appends to a note in the daemon's notes folder (ley://notes/<name>, a file the user can open from the app) and read_note reads one back; a note only grows. create_automation makes a rule the daemon carries out on its own until it expires: on a schedule, or as something happens on the radio (a carrier in a band or on a channel, a decoded record, a job ending), it listens, records, adds a line to a note, posts a notification or wakes this conversation with your note. list_automations and cancel_automation manage them, and say what each has caught.

The detector does not overclaim: a detection is a carrier that stood above the measured noise floor with the looks that saw it; nothing here names a protocol or a station unless a decoder decoded it. Audio and samples never cross this connection: record writes files on the daemon's machine and get_recording hands back their paths. Not available yet: snapshot resources (ley:// store), transcripts of watched audio, signal identification, and external identity lookups.`

// yields reports whether a move of the radio may pause c without take_over, and whether c is the
// user's own (the client the person is at). The server's own claims always yield. Without a user
// (`ley mcp`), nothing else does.
func (srv *mcpServer) yields(st *leylinev1.GetStateResponse, c *leylinev1.Claim) (ok, users bool) {
	h := c.GetHolder()
	if srv.client != nil && h.GetClientId() == srv.client.ClientID() {
		return true, false
	}
	if srv.user == nil || !plainListening(st, c) {
		return false, false
	}
	u := srv.user()
	return true, u.GetClientId() != "" && h.GetClientId() == u.GetClientId()
}

// plainListening reports whether c is a person listening and nothing more: a presence or a
// channel claim held by an interactive client, with no recording borrowing that client's channel.
// A job's claim, a sweep, an IQ reader and a view are not.
func plainListening(st *leylinev1.GetStateResponse, c *leylinev1.Claim) bool {
	h := c.GetHolder()
	if h.GetKind() == "job" || c.GetPriority() != leylinev1.ClaimPriority_PRIORITY_PERSON {
		return false
	}
	switch c.GetKind() {
	case leylinev1.ClaimKind_CLAIM_LISTEN, leylinev1.ClaimKind_CLAIM_CHANNEL:
	default:
		return false
	}
	owned := map[string]bool{}
	for _, ch := range st.GetChannels() {
		if ch.GetOwner().GetClientId() == h.GetClientId() {
			owned[ch.GetChannelId()] = true
		}
	}
	for _, j := range st.GetJobs() {
		if isLiveJob(j) && owned[j.GetRecord().GetChannelId()] {
			return false
		}
	}
	return true
}

// pausedNames is what a call paused that yields allowed: the user's own claims ("your channel on
// 462.638 MHz") and other people's ("a terminal's channel on 146.520 MHz"), without the server's
// own. app is set when the user's own are the app's.
type pausedNames struct {
	users, others []string
	app           bool
}

func (p *pausedNames) add(st *leylinev1.GetStateResponse, c *leylinev1.Claim, users bool) {
	name := claimName(st, c)
	if !users {
		p.others = appendOnce(p.others, name)
		return
	}
	// claimName says whose first ("the app's channel on …"); the user's own is theirs.
	if _, rest, ok := strings.Cut(name, "'s "); ok {
		name = "your " + rest
	}
	p.users = appendOnce(p.users, name)
	p.app = p.app || c.GetHolder().GetKind() == "app"
}

func (p *pausedNames) empty() bool { return p == nil || len(p.users)+len(p.others) == 0 }

func appendOnce(list []string, s string) []string {
	for _, have := range list {
		if have == s {
			return list
		}
	}
	return append(list, s)
}

// goesAhead is the check before a job: the daemon's plan for req declines it as busy, and every
// claim that blocks it yields. Then the job may take the radio without take_over, and note says
// so: whose it paused, and that the daemon gives the radio back when the job ends (the claims
// design's "Returning is automatic when a job did the displacing"). A plan that cannot be had, or
// that names nobody, does not go ahead.
func (srv *mcpServer) goesAhead(ctx context.Context, req *leylinev1.PlanRequest) (bool, string) {
	if srv.client == nil {
		return false, ""
	}
	p, err := srv.client.Control.Plan(ctx, req)
	if err != nil {
		return false, ""
	}
	d := p.GetDecline()
	if d.GetCode() != leyline.CodeDeviceBusy || len(d.GetBlocking()) == 0 {
		return false, ""
	}
	var st *leylinev1.GetStateResponse
	if srv.user != nil {
		if st, err = srv.client.State(ctx); err != nil {
			return false, ""
		}
	}
	var paused pausedNames
	for _, c := range d.GetBlocking() {
		ok, users := srv.yields(st, c)
		if !ok {
			return false, ""
		}
		if c.GetHolder().GetClientId() != srv.client.ClientID() {
			paused.add(st, c, users)
		}
	}
	if paused.empty() {
		return true, onlyOursNote
	}
	return true, fmt.Sprintf("paused %s while this runs, without take_over, since nothing was recording or decoding there; the daemon puts the radio back when it ends.\n",
		paused.phrase())
}

// phrase names what was paused: the user's own first, then other people's.
func (p *pausedNames) phrase() string {
	return joinAnd(append(append([]string{}, p.users...), p.others...))
}

// retuneNote is what a move of the radio says when it went ahead over claims that yield, and what
// becomes of them. A tune or a set leaves the radio where it moved it: the app's window follows a
// channel made on its radio, and anybody else's channel is paused until the radio is back on its
// frequency.
func (p *pausedNames) retuneNote() string {
	var b strings.Builder
	if len(p.users) > 0 {
		fmt.Fprintf(&b, "moved the radio off %s without take_over", joinAnd(p.users))
		if p.app {
			b.WriteString("; the app follows a channel made on its radio")
		}
		b.WriteString(".\n")
	}
	if len(p.others) > 0 {
		fmt.Fprintf(&b, "paused %s without take_over, since it was only listening; %s until the radio is back on its frequency.\n",
			joinAnd(p.others), words.Pick(len(p.others), "it stays paused", "they stay paused"))
	}
	return b.String()
}

// radioMove is a retune a tool call made over claims that yield: the capture, where it was and
// where it went, and whose claims it paused. The call's App keeps it, so a snapshot or a
// listen_summary can hand the radio back when it is done.
type radioMove struct {
	captureID string
	from, to  uint64
	paused    pausedNames
}

// handBack puts a capture a short call moved back where it was, for the people it paused, and
// returns the sentence the result ends with. made is set when the call made a channel of its own:
// then the app's window followed it, so the radio stays where the call left it when the user's
// own app channel was among those paused. It also stays when anybody has moved it since.
func (srv *mcpServer) handBack(ctx context.Context, app *App, made bool) string {
	m := app.radioMove
	if m == nil || m.paused.empty() || srv.client == nil {
		return ""
	}
	if made && m.paused.app {
		return ""
	}
	whose := m.paused.phrase()
	st, err := srv.client.State(ctx)
	if err != nil {
		return ""
	}
	capture := captureByID(st, m.captureID)
	if capture == nil || capture.GetCenterHz() != m.to {
		return ""
	}
	w := &leylinev1.ParamWrite{Tag: 1, TargetId: m.captureID, Param: &leylinev1.ParamWrite_CenterHz{CenterHz: m.from}}
	sum, err := srv.client.WriteParams(ctx, w)
	if err != nil || sum.GetWritesApplied() < sum.GetWritesReceived() {
		return fmt.Sprintf("could not put the radio back on %s for %s; it is still on %s.\n",
			units.FormatFrequency(m.from), whose, units.FormatFrequency(m.to))
	}
	return fmt.Sprintf("put the radio back on %s for %s.\n", units.FormatFrequency(m.from), whose)
}
