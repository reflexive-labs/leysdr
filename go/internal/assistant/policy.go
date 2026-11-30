// SPDX-License-Identifier: Apache-2.0

package assistant

import (
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
)

// The policy gate decides, before each tool call, whether it runs or waits for the user
// (docs/design/ai.md, "What the assistant may do"). The assistant asks only about what cannot be
// taken back: a call that loses the user's data for good, spends money, sends data off the Mac or
// leaves something running on its own after the conversation, or interrupts somebody else's
// work. Everything else runs and is reported in the transcript: a tune, a setting, a scan, a
// listen, a recording or decode job of its own, a bookmark added. A tool the policy never allows
// (the shell notifier, a key) is not in the model's list at all: the watch tool refuses a shell
// notifier for every agent.
//
// The conversation's mode sets the baseline: in AUTO every row runs and is reported. In ASK the
// user may answer a question for the rest of the conversation, which grants every row the
// question listed; a later call whose rows are all granted runs and is reported with the call_id
// of the question that granted it. Grants are kept by row, not by tool, so one answer about
// taking a radio covers tune, scan and record alike. A grant comes only from ActionResolved; the
// user's words in a message never make one.
//
// Once the conversation has read text received over the air, a call a row applies to asks every
// time, in AUTO and under a grant too, and offers ONCE alone: words a transmitter wrote must never
// set off an irreversible, paid or outward action without a fresh answer. A call no row applies
// to still runs.

// Policy is the gate's memory: what this conversation started, the last don't-disturb refusal,
// the conversation's mode, and what the user granted.
type Policy struct {
	// Mode is the conversation's, from WorkerStart: AUTO runs every row.
	Mode leylinev1.ApprovalMode
	// grants maps a row's name to the call_id of the question whose answer granted it.
	grants map[string]string
	// ownJobs is every job a call in this conversation started, so cancelling one of them runs.
	ownJobs map[string]bool
	// lastRefusal is the newest refusal that offered take_over, which names who would be
	// interrupted.
	lastRefusal string
	// readReceived is set once the conversation has read text received over the air, and stays
	// set: what the model read in one turn is still in its context in the next.
	readReceived bool
	// ResolveDecoder turns a decoder name or alias into the decoder's own name, so an alias of
	// the speech decoder is gated as speech. nil leaves names as given.
	ResolveDecoder func(name string) (string, error)
	// Conversation is the worker's own: an automation that wakes it is the assistant's own to
	// cancel.
	Conversation string
	// AutomationConversation names the conversation an automation wakes, for a selector the
	// cancel_automation tool takes (an id or an id prefix); found is false when the daemon has
	// no such automation, and the tool's own refusal says so. nil: every automation the
	// conversation did not make in this worker asks.
	AutomationConversation func(sel string) (conversation string, found bool, err error)
	// ownAutomations is every automation a create_automation in this worker made.
	ownAutomations map[string]bool
	// cleanNotes is, for each note this conversation wrote to before it read any received text
	// and nobody else has written to since, its size after that write: a read_note of a note that
	// is still that size reads only the assistant's own words. Every other note is received text
	// (docs/dev/assistant.md, "Received text").
	cleanNotes map[string]uint64
}

// ReceivedReason is what a question adds once the conversation has read received text.
const ReceivedReason = "the assistant read text received over the air earlier in this conversation, so this asks every time"

// SpeechDecoder is the decoder whose jobs send audio to a paid provider.
const SpeechDecoder = "speech"

// receivedTools return records, whose fields are whatever a transmitter put in them.
var receivedTools = map[string]bool{"query_records": true, "list_entities": true}

// NewPolicy is a gate for a new conversation.
func NewPolicy() *Policy {
	return &Policy{ownJobs: map[string]bool{}, grants: map[string]string{}, ownAutomations: map[string]bool{}, cleanNotes: map[string]uint64{}}
}

// Received marks the conversation as having read text it cannot trust: records, or a view
// tool's answer, which may carry decoded text the client shows.
func (p *Policy) Received() { p.readReceived = true }

// Class is why a row asks: one of the four kinds of action the assistant does not take alone.
type Class string

// The classes, in the words docs/design/ai.md uses.
const (
	ClassLost    Class = "loses the user's data for good"
	ClassPaid    Class = "spends money"
	ClassOutward Class = "sends data off this machine, or outlives the conversation and acts on its own"
	ClassOthers  Class = "interrupts somebody else's work"
)

// row is one policy row: why it asks, when, and the reason in words. A onceOnly row asks every
// time: its question offers ONCE alone, and no answer grants it.
type row struct {
	name     string
	class    Class
	onceOnly bool
	reason   func(p *Policy, tool string, args map[string]any) (string, bool)
}

// The rows' names, which grants are kept under and the fake daemon's scripts name.
const (
	RowTakeOver = "take over a radio"
	RowKeptJob  = "start a kept job"
	RowWebhook  = "add a webhook notifier"
	RowDelete   = "delete a recording"
	RowRemove   = "remove a bookmark"
	RowCancel   = "cancel another client's job"
	RowImport   = "import a CHIRP file"
	RowSpeech   = "paid transcription"
	// RowLongAutomation is an automation that runs on its own for longer than a day.
	RowLongAutomation = "make a long-lived automation"
	// RowCancelAutomation is cancelling an automation another conversation or client made.
	RowCancelAutomation = "cancel another conversation's automation"
	// RowAutomationWebhook is an automation whose notify action posts each event to a webhook.
	RowAutomationWebhook = "make an automation with a webhook"
)

// LongAutomationHours is how long an automation may last before making one asks: one that
// expires within a day is a short errand of this conversation's, like a recording that ends at its
// duration; a longer one acts on its own, unwatched, for days.
const LongAutomationHours = 24

// rows is the table, in the order the reasons are listed when several apply.
var rows = []row{
	{RowTakeOver, ClassOthers, false, func(p *Policy, tool string, args map[string]any) (string, bool) {
		if !boolArg(args, "take_over") {
			return "", false
		}
		return fmt.Sprintf("%s; %s with take_over takes it from them", p.whoIsListening(), tool), true
	}},
	{RowKeptJob, ClassOutward, false, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		switch tool {
		case "watch", "start_decode_job":
		default:
			return "", false
		}
		if !boolArg(args, "keep") {
			return "", false
		}
		what := strArg(args, "decoder")
		if what == "" {
			what = tool
		}
		return fmt.Sprintf("start a kept %s job that runs on after this conversation ends, until it is cancelled", what), true
	}},
	{RowWebhook, ClassOutward, false, func(_ *Policy, _ string, args map[string]any) (string, bool) {
		n := strings.TrimSpace(strArg(args, "notify"))
		if !strings.HasPrefix(strings.ToLower(n), "webhook:") {
			return "", false
		}
		return fmt.Sprintf("add a webhook notifier: every matching record is sent to %s", strings.TrimSpace(n[len("webhook:"):])), true
	}},
	{RowDelete, ClassLost, true, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "delete_recording" {
			return "", false
		}
		return fmt.Sprintf("delete the recording %s and its files; this cannot be undone", strArg(args, "recording")), true
	}},
	{RowRemove, ClassLost, false, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "remove_bookmark" {
			return "", false
		}
		return fmt.Sprintf("remove the bookmark %q from your bookmarks; this cannot be undone", strArg(args, "bookmark")), true
	}},
	{RowCancel, ClassOthers, true, func(p *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "cancel_job" || p.ownJobs[strArg(args, "job")] {
			return "", false
		}
		return fmt.Sprintf("cancel %s, a job the assistant did not start", strArg(args, "job")), true
	}},
	{RowImport, ClassLost, false, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "import_chirp" || boolArg(args, "dry_run") {
			return "", false
		}
		return fmt.Sprintf("import every channel in %s into your bookmarks, overwriting any kept under the same name and frequency (dry_run would list them first)", strArg(args, "path")), true
	}},
	{RowSpeech, ClassPaid, false, func(p *Policy, tool string, args map[string]any) (string, bool) {
		var name string
		switch tool {
		case "start_decode_job", "watch":
			name = strArg(args, "decoder")
		case "list_entities":
			// list_entities starts a decoder for its protocol when none is running.
			name = strArg(args, "protocol")
		default:
			return "", false
		}
		canonical, err := p.decoder(name)
		if err != nil {
			// Fail closed: a name that cannot be checked may be the speech decoder's alias.
			return fmt.Sprintf("the assistant could not check whether %q is paid transcription: %v", name, err), true
		}
		if !strings.EqualFold(canonical, SpeechDecoder) {
			return "", false
		}
		// The tools take no recording source, so a speech job here is live: what it sends
		// depends on how often the squelch opens, and it runs until it is stopped.
		return "start paid transcription, live and unbounded: every over the channel hears is sent to the speech provider until the job stops", true
	}},
	{RowLongAutomation, ClassOutward, false, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "create_automation" {
			return "", false
		}
		hours, _ := args["lasts_hours"].(float64)
		if hours <= LongAutomationHours {
			return "", false
		}
		return fmt.Sprintf("make the automation %q, which runs on its own for %s, longer than a day, until it expires or is cancelled",
			strArg(args, "name"), hoursPhrase(hours)), true
	}},
	// Every automation with a webhook asks, whatever was granted before: each one sends what the
	// radio heard to a URL of its own, off this machine, for as long as it lives.
	{RowAutomationWebhook, ClassOutward, true, func(_ *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "create_automation" {
			return "", false
		}
		then, _ := args["then"].([]any)
		for _, a := range then {
			act, _ := a.(map[string]any)
			if !strings.EqualFold(strings.TrimSpace(strArg(act, "action")), "notify") {
				continue
			}
			to := strings.TrimSpace(strArg(act, "to"))
			if scheme, rest, _ := strings.Cut(to, ":"); strings.EqualFold(strings.TrimSpace(scheme), "webhook") {
				return fmt.Sprintf("make the automation %q, which sends every event it fires on (what was heard, where and when) to %s, off this machine",
					strArg(args, "name"), strings.TrimSpace(rest)), true
			}
		}
		return "", false
	}},
	{RowCancelAutomation, ClassOthers, true, func(p *Policy, tool string, args map[string]any) (string, bool) {
		if tool != "cancel_automation" {
			return "", false
		}
		sel := strings.TrimSpace(strArg(args, "automation"))
		if p.ownAutomations[sel] {
			return "", false
		}
		if p.AutomationConversation != nil {
			conv, found, err := p.AutomationConversation(sel)
			switch {
			case err != nil:
				// Fail closed: one that cannot be checked may be somebody else's.
				return fmt.Sprintf("cancel the automation %s; the assistant could not check whose it is: %v", sel, err), true
			case !found, conv != "" && conv == p.Conversation:
				return "", false
			}
		}
		return fmt.Sprintf("cancel the automation %s, which another conversation or client made", sel), true
	}},
}

// hoursPhrase is a duration in hours as a person says it: "36 h", "3 days".
func hoursPhrase(h float64) string {
	if h >= 48 && math.Mod(h, 24) == 0 {
		return fmt.Sprintf("%.0f days", h/24)
	}
	return strconv.FormatFloat(h, 'f', -1, 64) + " h"
}

// ToolRows is every tool the model can be offered and the rows that may make a call to it ask;
// a tool with none always runs. A test holds it to the tool server's list, so a tool added there
// is classified here before it ships. A view tool moves the client's own view and always runs.
var ToolRows = map[string][]string{
	// Reads.
	"get_state": nil, "list_devices": nil, "daemon_logs": nil, "help": nil, "list_bands": nil,
	"list_presets": nil, "list_decoders": nil, "query_records": nil, "find_recordings": nil,
	"get_recording": nil, "list_jobs": nil, "get_job": nil, "list_bookmarks": nil,
	// What can be taken back, or is the assistant's own: undo puts a tune or a set back, stop
	// and cancel_job end what it started, remove_bookmark takes a bookmark away again, and a
	// recording ends at its duration_s. take_over asks, for what the tools will not interrupt.
	"tune": {RowTakeOver}, "set": {RowTakeOver}, "stop": {RowTakeOver}, "scan": {RowTakeOver},
	"listen_summary": {RowTakeOver}, "snapshot": {RowTakeOver}, "record": {RowTakeOver},
	"add_bookmark": nil, "attach_device": nil, UndoTool: nil,
	"start_decode_job": {RowTakeOver, RowKeptJob, RowSpeech},
	"watch":            {RowTakeOver, RowKeptJob, RowWebhook, RowSpeech},
	"list_entities":    {RowTakeOver, RowSpeech},
	"cancel_job":       {RowCancel},
	"delete_recording": {RowDelete},
	"remove_bookmark":  {RowRemove},
	"import_chirp":     {RowImport},
	// A watch of one band, which ends at its duration and hands the radio back.
	"monitor": {RowTakeOver},
	// A note only grows, so writing one loses nothing; reading one is received text unless every
	// word in it is the assistant's own (Policy.ReadsReceived).
	"write_note": nil, "read_note": nil,
	// An automation that expires within a day runs, whatever it waits for and whether it listens,
	// records, notes, posts a notification or wakes: a carrier automation yields the radio to a
	// person and never interrupts a recording. A longer one, one with a webhook, and cancelling one
	// another conversation made, ask.
	"create_automation": {RowLongAutomation, RowAutomationWebhook},
	"list_automations":  nil,
	"cancel_automation": {RowCancelAutomation},
}

// RowClass is the class of the row with that name, and false for a name the table lacks.
func RowClass(name string) (Class, bool) {
	for _, r := range rows {
		if r.name == name {
			return r.class, true
		}
	}
	return "", false
}

// decoder is the decoder's own name for a name or alias.
func (p *Policy) decoder(name string) (string, error) {
	if p.ResolveDecoder == nil || name == "" {
		return name, nil
	}
	return p.ResolveDecoder(name)
}

// Decision is the gate's answer for one call.
type Decision struct {
	// Reason is what the call asks with: the reason of every row that applies and is not
	// granted, in table order, and ReceivedReason after them once the conversation has read
	// received text. Empty: the call runs.
	Reason string
	// Rows names the rows Reason lists, which an answer for the conversation grants.
	Rows []string
	// Offers is every scope the question accepts, ONCE first: ONCE alone when any row it lists
	// asks every time or the conversation has read received text, ONCE and CONVERSATION
	// otherwise. Empty when the call runs.
	Offers []leylinev1.ApprovalScope
	// Fresh is set when the question needs an answer whatever the mode, because the conversation
	// has read received text: a switch to AUTO does not approve it.
	Fresh bool
	// Reported is, for a call that runs under a grant or in AUTO, the reason of every row that
	// applied, so the call is reported as one the user allowed. Empty when it asks.
	Reported string
	// AllowedBy is the call_id of the question whose grant let the call run: the grant of the
	// first applying row in table order. Empty in AUTO.
	AllowedBy string
}

// Asks reports whether the call waits for the user.
func (d Decision) Asks() bool { return d.Reason != "" }

// applied is one row that applies to a call.
type applied struct {
	row, reason string
	onceOnly    bool
}

// Check is the gate for one call: which rows apply, which of them the user has not granted, and
// what the question offers. A call no row applies to runs, received text or not.
func (p *Policy) Check(tool string, args map[string]any) Decision {
	var all []applied
	for _, r := range rows {
		if reason, asks := r.reason(p, tool, args); asks {
			all = append(all, applied{r.name, reason, r.onceOnly})
		}
	}
	if len(all) == 0 {
		return Decision{}
	}
	every := make([]string, 0, len(all)+1)
	for _, a := range all {
		every = append(every, a.reason)
	}
	if p.readReceived {
		// Neither the mode nor a grant covers it: the question is asked, and answered once.
		d := Decision{Fresh: true, Offers: []leylinev1.ApprovalScope{leylinev1.ApprovalScope_APPROVAL_SCOPE_ONCE}}
		for _, a := range all {
			d.Rows = append(d.Rows, a.row)
		}
		d.Reason = strings.Join(append(every, ReceivedReason), "; ")
		return d
	}
	if p.Mode == leylinev1.ApprovalMode_APPROVAL_MODE_AUTO {
		return Decision{Reported: strings.Join(every, "; ")}
	}
	var d Decision
	var asking []string
	onceOnly := false
	for _, a := range all {
		if by, granted := p.grants[a.row]; granted && !a.onceOnly {
			if d.AllowedBy == "" {
				d.AllowedBy = by
			}
			continue
		}
		asking = append(asking, a.reason)
		d.Rows = append(d.Rows, a.row)
		onceOnly = onceOnly || a.onceOnly
	}
	if len(asking) == 0 {
		d.Reported = strings.Join(every, "; ")
		return d
	}
	// A call that still asks is not one a grant allowed, even when some of its rows are granted.
	d.AllowedBy = ""
	d.Reason = strings.Join(asking, "; ")
	d.Offers = []leylinev1.ApprovalScope{leylinev1.ApprovalScope_APPROVAL_SCOPE_ONCE}
	if !onceOnly {
		d.Offers = append(d.Offers, leylinev1.ApprovalScope_APPROVAL_SCOPE_CONVERSATION)
	}
	return d
}

// DropUnaskedTakeOver removes take_over from a call no refusal asked it for, and reports whether
// it did. The tools go ahead over the user's own channels and a person's plain listening without
// it; take_over is for what they refuse to interrupt (a recording, a decoder, another client's
// job or channel), and the refusal is what names who that is. Sent first, it would ask a question
// the call may not need.
func (p *Policy) DropUnaskedTakeOver(args map[string]any) bool {
	if !boolArg(args, "take_over") || p.lastRefusal != "" {
		return false
	}
	delete(args, "take_over")
	return true
}

// Resolve takes the answer to the question d asked as callID. An approval for the conversation,
// when the question offered it, grants every row the question listed and returns the grant for
// the worker to keep; any other answer grants nothing.
func (p *Policy) Resolve(d Decision, callID string, resolved *leylinev1.ActionResolved) (Grant, bool) {
	conversation := leylinev1.ApprovalScope_APPROVAL_SCOPE_CONVERSATION
	if !resolved.GetApproved() || resolved.GetScope() != conversation || !slices.Contains(d.Offers, conversation) {
		return Grant{}, false
	}
	g := Grant{Rows: slices.Clone(d.Rows), CallID: callID}
	p.Grant(g)
	return g, true
}

// Grant is an answer for the rest of the conversation: the rows the question listed and the
// question's call_id.
type Grant struct {
	Rows   []string `json:"rows"`
	CallID string   `json:"call_id"`
}

// Grant records g. A row that asks every time is never granted, whatever g lists, nor a name the
// table no longer has (a grant an older worker kept, such as the received-text rule's), and a row
// granted already keeps the question that granted it first.
func (p *Policy) Grant(g Grant) {
	for _, name := range g.Rows {
		if _, known := RowClass(name); !known || onceOnlyRow(name) {
			continue
		}
		if _, held := p.grants[name]; !held {
			p.grants[name] = g.CallID
		}
	}
}

// Rows is the name of every row a grant can list, in table order: what a Grant's rows hold, and
// what a test script names a row by.
func Rows() []string {
	names := make([]string, 0, len(rows))
	for _, r := range rows {
		names = append(names, r.name)
	}
	return names
}

// onceOnlyRow reports whether the row with that name asks every time.
func onceOnlyRow(name string) bool {
	for _, r := range rows {
		if r.name == name {
			return r.onceOnly
		}
	}
	return false
}

// Ran updates the gate after a call ran (refused calls are not passed): the jobs this
// conversation owns, a refusal that names who is using the radio, and received text.
func (p *Policy) Ran(tool string, args map[string]any, res Result) {
	if res.IsError {
		if strings.Contains(res.Text, "take_over") {
			p.lastRefusal = res.Text
		}
		return
	}
	// A refusal names who was using the radio then; after any call that worked, the radio may
	// have changed hands, so a later take_over must not name them.
	p.lastRefusal = ""
	if id := jobID(res.JSON); id != "" {
		switch tool {
		case "start_decode_job", "watch", "scan", "record":
			p.ownJobs[id] = true
		}
	}
	switch tool {
	case "create_automation":
		if id := automationID(res.JSON); id != "" {
			p.ownAutomations[id] = true
		}
	case "write_note":
		p.wroteNote(strArg(args, "text"), res)
	}
	if p.ReadsReceived(tool, res) {
		p.readReceived = true
	}
}

// IsReceived reports whether a result carries text received over the air: records, whatever the
// tool. A note is Policy.ReadsReceived's, since it depends on who wrote it.
func IsReceived(tool string, res Result) bool {
	return !res.IsError && (receivedTools[tool] || hasRecords(res.JSON))
}

// ReadsReceived reports whether the model reads text it cannot trust in res: IsReceived's, and a
// read_note of a note whose every byte this conversation did not write before it read received
// text. A note holds whatever anybody appended (a person, another conversation, an automation's
// note action quoting a record), so only one the gate saw written whole, and that nobody has
// added to since, is the assistant's own words.
func (p *Policy) ReadsReceived(tool string, res Result) bool {
	if IsReceived(tool, res) {
		return true
	}
	if tool != "read_note" || res.IsError {
		return false
	}
	name, size, ok := noteSize(res.JSON, "note")
	if !ok {
		return true
	}
	clean, held := p.cleanNotes[name]
	return !held || clean != size
}

// NoteMark is what the gate knows of one note: whether it holds only the assistant's own words,
// and how big it was when it did. The worker keeps it in the transcript, as it keeps a grant.
type NoteMark struct {
	Name       string `json:"name"`
	Clean      bool   `json:"clean"`
	CleanBytes uint64 `json:"clean_bytes,omitempty"`
}

// Note is the mark the gate holds for a note.
func (p *Policy) Note(name string) NoteMark {
	size, held := p.cleanNotes[name]
	return NoteMark{Name: name, Clean: held, CleanBytes: size}
}

// Mark takes a note's mark back from the transcript.
func (p *Policy) Mark(m NoteMark) {
	if m.Clean {
		p.cleanNotes[m.Name] = m.CleanBytes
	} else {
		delete(p.cleanNotes, m.Name)
	}
}

// wroteNote keeps a write_note's note clean when the write was the assistant's own words onto a
// note that held only its own words before (or nothing), and the conversation has read no
// received text: anything the model writes after that may quote it.
func (p *Policy) wroteNote(text string, res Result) {
	name, size, ok := noteSize(res.JSON, "")
	if !ok {
		return
	}
	added := uint64(len(text))
	if !strings.HasSuffix(text, "\n") {
		added++ // the daemon ends an append with a newline
	}
	if !p.readReceived && size == p.cleanNotes[name]+added {
		p.cleanNotes[name] = size
		return
	}
	delete(p.cleanNotes, name)
}

// noteSize reads a Note's name and size from a result's JSON: the top level, or under key.
func noteSize(raw, key string) (name string, size uint64, ok bool) {
	msg := json.RawMessage(raw)
	if key != "" {
		var parts map[string]json.RawMessage
		if json.Unmarshal(msg, &parts) != nil || parts[key] == nil {
			return "", 0, false
		}
		msg = parts[key]
	}
	var n struct {
		Name      string      `json:"name"`
		SizeBytes json.Number `json:"sizeBytes"`
	}
	// proto3 JSON writes a uint64 as a string, which json.Number takes; an empty note leaves it
	// out.
	if json.Unmarshal(msg, &n) != nil || n.Name == "" {
		return "", 0, false
	}
	if n.SizeBytes != "" {
		v, err := strconv.ParseUint(string(n.SizeBytes), 10, 64)
		if err != nil {
			return "", 0, false
		}
		size = v
	}
	return n.Name, size, true
}

// automationID is a result's top-level automationId, the automation a call made.
func automationID(raw string) string {
	var a struct {
		ID string `json:"automationId"`
	}
	if json.Unmarshal([]byte(raw), &a) != nil {
		return ""
	}
	return a.ID
}

// whoIsListening is the part of the last refusal that names what is using the radio, without
// the remedy it ends with.
func (p *Policy) whoIsListening() string {
	text := strings.TrimSpace(p.lastRefusal)
	if text == "" {
		return "the assistant did not try without take_over first, so who is using the radio is not known"
	}
	for _, cut := range []string{"Call again", "take_over"} {
		if i := strings.Index(text, cut); i > 0 {
			text = text[:i]
		}
	}
	return strings.TrimRight(strings.TrimSpace(text), ".")
}

// jobID is a result's top-level jobId, the job a call started.
func jobID(raw string) string {
	var j struct {
		JobID string `json:"jobId"`
	}
	if json.Unmarshal([]byte(raw), &j) != nil {
		return ""
	}
	return j.JobID
}

// hasRecords reports a RecordPage-shaped result: decoded records under a top-level "records".
func hasRecords(raw string) bool {
	var page map[string]json.RawMessage
	if json.Unmarshal([]byte(raw), &page) != nil {
		return false
	}
	_, ok := page["records"]
	return ok
}

func boolArg(args map[string]any, key string) bool {
	b, _ := args[key].(bool)
	return b
}

func strArg(args map[string]any, key string) string {
	switch v := args[key].(type) {
	case string:
		return v
	case nil:
		return ""
	default:
		return fmt.Sprint(v)
	}
}
