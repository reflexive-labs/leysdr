// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/spf13/cobra"
	"google.golang.org/protobuf/proto"

	"github.com/reflexive-labs/leysdr/go/internal/session"
	"github.com/reflexive-labs/leysdr/go/internal/ui"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// `ley mcp` is the MCP adapter (docs/reference/mcp.md): an MCP server an agent's
// client spawns, speaking MCP on stdin and stdout and leyline.v1 to the
// daemon over the same socket every other client uses. It is a client of the
// daemon, not a second surface on it (AGENTS.md invariant 1), and every tool
// is a `ley` verb seen from an agent: the same protos, the same proto3 JSON
// `--json` prints, the same decisions and refusals. The daemon computes;
// this process renders (invariant 2) -- the one picture it draws, the
// snapshot PNG, is drawn from rows the daemon already made.

func newMCPCommand(app *App) *cobra.Command {
	var logPath string
	cmd := &cobra.Command{
		Use:   "mcp",
		Short: "Serve the radio to an agent over MCP (stdin and stdout)",
		Long: `mcp runs a Model Context Protocol server for a coding agent or an assistant:
the agent's MCP client starts 'ley mcp' as a subprocess and speaks MCP over
its stdin and stdout, and mcp speaks to the daemon the way every other ley
verb does. Each tool is a ley verb seen from an agent -- list_devices is
'ley devices', tune is 'ley tune', scan is 'ley scan', query_records is
'ley records' -- and returns the same proto3 JSON '--json' prints, plus a
short text summary so the agent spends its context on reasoning.

Tools: list_devices, get_state, daemon_logs, help, list_bands, list_presets,
tune, set, stop, attach_device, scan, listen_summary, snapshot,
list_decoders, query_records, list_entities, start_decode_job, watch,
record, find_recordings, get_recording, delete_recording, list_bookmarks,
add_bookmark, remove_bookmark, import_chirp, list_jobs, get_job,
cancel_job, monitor, write_note, read_note. The shell notifier is not among
them: watch takes macos or a webhook. The resources ley://recordings/<job_id> and ley://records/<job_id>
read a recording's manifest and a kept decode job's records. Anything an agent
starts here (a channel from tune, a decode job without keep) ends when the
agent disconnects, the way a ley verb's ends at Ctrl-C; keep: true on a tool
leaves it running, and a recording always outlives the call that made it.

The socket has no authentication, so an agent that can start 'ley mcp' can
do anything a shell running ley can: tune, take a radio over, cancel jobs.
That is the same trust a local shell already has. There is no network
transport; a remote agent waits on the remote-access milestone.

Configure it in an MCP client as the command 'ley' with the argument 'mcp'
(and '--socket PATH' when the daemon is not on the default socket; --log
PATH when its log is not the default one, so daemon_logs reads the right
file). --json is refused: the whole conversation is JSON already.`,
		Example: `  ley mcp                     # what an MCP client runs; not for typing at a prompt
  claude mcp add leyline -- ley mcp
  {"mcpServers": {"leyline": {"command": "ley", "args": ["mcp"]}}}`,
		GroupID: GroupData,
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if app.JSON {
				return noJSONErrorf("mcp", "it speaks MCP over stdin and stdout; ley state --json is the snapshot")
			}
			app.logFile = logPath
			return runMCP(cmd.Context(), app)
		},
	}
	cmd.Flags().StringVar(&logPath, "log", "", "the daemon's log file the daemon_logs tool reads (default: the log ley daemon start writes; a daemon started by hand logs where it was told)")
	return cmd
}

// runMCP serves MCP on stdin and stdout until the client hangs up or the
// process is interrupted. The daemon is dialled first so a missing daemon is
// the ordinary exit-3 line on stderr rather than a tool error the agent
// discovers one call in.
func runMCP(ctx context.Context, app *App) error {
	app.clientKind, app.clientLabel = "mcp", "ley mcp"
	srv, err := newMCPServer(ctx, app, nil)
	if err != nil {
		return err
	}
	defer srv.close()
	if app.IsTTY() {
		fmt.Fprintln(app.Stderr, "ley mcp speaks MCP on stdin and stdout; an agent's MCP client starts it. Ctrl-C stops.")
	}
	if err := srv.server.Run(ctx, &mcp.StdioTransport{}); err != nil && ctx.Err() == nil {
		return err
	}
	// Interrupted, or the client closed stdin: both are the end of a
	// conversation, not a failure, so the exit is 0 as a live verb's is.
	return nil
}

// mcpServer is one `ley mcp` process: the MCP server, the long-lived
// connection that keeps this process present on the daemon, and the App the
// tools were started with.
type mcpServer struct {
	app    *App
	client *leyline.Client
	server *mcp.Server
	// presenceDone closes when the presence loop has stopped.
	presenceDone chan struct{}
	// user is, on the assistant's server, the client the person talking to the assistant is at
	// (mcp_assistant.go); nil on `ley mcp`.
	user func() *leylinev1.ClientInfo
	// conversation is, on the assistant's server, the worker's conversation: the one its
	// automations wake (mcp_tools_automation.go). Empty on `ley mcp`, which offers no automation
	// tools, since a wake needs a conversation to start a turn in.
	conversation string
}

// sincePlanWatch bounds how long a job that went ahead over claims that yield is
// watched for taking somebody else's (keepOnlyOurs). The daemon places a job a few hundred
// milliseconds after StartJob answers.
const sincePlanWatch = 3 * time.Second

// keepOnlyOurs closes the race goesAhead leaves open. Plan and StartJob are two calls, so a claim
// somebody else makes between them would be taken over without a refusal. It waits for the job
// to hold its radio and looks for a claim that does not yield (mcp_assistant.go) and is not a
// view, that the job left DISPLACED. Finding one, it cancels the job at once and returns the refusal naming that claim;
// otherwise nil. Only a claim that needs the tuning can be displaced: a person's presence with
// no channel takes the capture as it is (docs/design/claims.md), so it is not looked for.
func (srv *mcpServer) keepOnlyOurs(ctx context.Context, jobID string) error {
	st, c := srv.displacedSincePlan(ctx, jobID)
	if c == nil {
		return nil
	}
	cctx, cancel := session.CleanupContext(ctx, confirmTimeout)
	defer cancel()
	_, _ = srv.client.Jobs.CancelJob(cctx, &leylinev1.JobRef{JobId: jobID})
	return fmt.Errorf("stopped at once: %s came to the radio after this server checked it, and this job had paused it. take_over: true insists",
		claimName(st, c))
}

// displacedSincePlan polls the daemon's state until the job holds a claim of its own and the
// move that placed it has been published, the job ends, or sincePlanWatch passes, and returns
// the first claim somebody else holds that the job displaced, with the state it was read from.
func (srv *mcpServer) displacedSincePlan(ctx context.Context, jobID string) (*leylinev1.GetStateResponse, *leylinev1.Claim) {
	deadline := time.Now().Add(sincePlanWatch)
	// A sweep claims its capture before the first retune; its move is published once the
	// capture's tuning generation passes the one it was claimed at.
	sweepGen := map[string]uint64{}
	for {
		st, err := srv.client.State(ctx)
		if err != nil {
			return nil, nil
		}
		placed := false
		for _, capture := range st.GetCaptures() {
			for _, c := range capture.GetClaims() {
				h := c.GetHolder().GetClientId()
				if h == jobID {
					switch gen, seen := sweepGen[capture.GetCaptureId()]; {
					case c.GetKind() != leylinev1.ClaimKind_CLAIM_SWEEP:
						// A channel or an IQ claim is made after the retune that placed it.
						placed = true
					case !seen:
						sweepGen[capture.GetCaptureId()] = capture.GetTuningGeneration()
					case capture.GetTuningGeneration() != gen:
						placed = true
					}
					continue
				}
				if c.GetState() == leylinev1.ClaimState_CLAIM_DISPLACED && c.GetDisplacedBy().GetClientId() == jobID &&
					c.GetPriority() != leylinev1.ClaimPriority_PRIORITY_VIEW {
					if ok, _ := srv.yields(st, c); !ok {
						return st, c
					}
				}
			}
		}
		if placed || !jobLive(st, jobID) || time.Now().After(deadline) {
			return st, nil
		}
		select {
		case <-ctx.Done():
			return st, nil
		case <-time.After(50 * time.Millisecond):
		}
	}
}

// jobLive reports whether the state lists the job as running. A job the state does not list yet
// counts as live.
func jobLive(st *leylinev1.GetStateResponse, jobID string) bool {
	for _, j := range st.GetJobs() {
		if j.GetJobId() == jobID {
			return isLiveJob(j)
		}
	}
	return true
}

// afterOutcome puts a note on the line after a result's text, which ends without a newline: the
// outcome leads, because a result's first line is what a client shows under the call.
func afterOutcome(text, note string) string {
	if note == "" {
		return text
	}
	return text + "\n" + note
}

// onlyOursNote is what the text says when a job went ahead over this server's own claims. It
// follows the outcome, never leads it.
const onlyOursNote = "only this server's own channel or recent tune was in the way, so this went ahead without take_over.\n"

// mcpInstructions is what the agent reads about the server before its first
// call: the shape of the answers, what is not here yet, and the honesty rule.
const mcpInstructions = `Leyline is a software-defined radio: one daemon owns the radio, and these tools drive it the way the ley command does. Every tool's result is two text blocks: first what the ley verb would have said (the decisions a tune made, the scan table, the squelch that never opened), then the proto3 JSON mapping of the leyline.v1 messages (the same shapes 'ley <verb> --json' prints). Read the sentences; parse the JSON. A bare frequency number is MHz (146.52); add a unit to be exact (1010k, 146520000); presets such as noaa and calling are accepted where a frequency is.

A daemon restart shows in get_state: DaemonInfo.pid and startedAtNs change and the event sequence starts over; daemon_logs says why. A job started before a restart is gone with it, except a decode job started with keep, which comes back as the same job.

Only one thing can use the radio at a time. tune, set (a freq that moves the radio), stop (another client's channel), scan, snapshot, start_decode_job, watch and record refuse to pause somebody else's channel, a decoder or a recording and say what they would pause; take_over: true insists. Your own channels never count. dry_run: true on scan, start_decode_job, watch and record says where the job would go and whom it would pause, and starts nothing.

help returns the ley help topics, and list_bands and list_presets the names a frequency argument accepts. The bookmarks (list_bookmarks, add_bookmark, remove_bookmark, import_chirp) are the user's own file, shared with the Mac app. Ask the user before a call that writes something they did not spell out: a watch with keep or a webhook notifier, several bookmarks at once (import_chirp has dry_run to show them first), and a remove_bookmark. watch has no shell notifier; that is for a person to set up. A channel tune makes, or a decode job started without keep, ends when this server exits; a recording does not -- it is written to disk and stays there.

monitor watches one band for up to 5 minutes and returns the carriers that came and went; scan sweeps. write_note appends to a note in the daemon's notes folder (ley://notes/<name>, a file the user can open) and read_note reads one back; a note only grows.

The detector does not overclaim: a detection is a carrier that stood above the measured noise floor with the looks that saw it; nothing here names a protocol or a station unless a decoder decoded it. Audio and samples never cross this connection: record writes files on the daemon's machine and get_recording hands back their paths, for another tool to open. Not available yet: snapshot resources (ley:// store), transcripts of watched audio, signal identification, and external identity lookups.`

// newMCPServer dials the daemon, opens the presence stream and registers the
// tool table. A daemon that is not running is reported the way every verb
// reports it. user is set for the assistant's server alone, which also reads
// its own instructions.
func newMCPServer(ctx context.Context, app *App, user func() *leylinev1.ClientInfo) (*mcpServer, error) {
	return newMCPServerFor(ctx, app, "", user)
}

// newMCPServerFor is newMCPServer for a conversation: the assistant's server, which also offers
// the automation tools.
func newMCPServerFor(ctx context.Context, app *App, conversation string, user func() *leylinev1.ClientInfo) (*mcpServer, error) {
	c, err := app.dial(ctx)
	if err != nil {
		return nil, app.notRunning(err)
	}
	if _, err := c.State(ctx); err != nil {
		c.Close()
		return nil, app.notRunning(err)
	}
	srv := &mcpServer{app: app, client: c, presenceDone: make(chan struct{}), user: user, conversation: conversation}
	instructions := mcpInstructions
	if user != nil {
		instructions = assistantInstructions
	}
	srv.server = mcp.NewServer(&mcp.Implementation{Name: "leyline", Title: "Leyline SDR", Version: Version},
		&mcp.ServerOptions{Instructions: instructions})
	srv.registerTools()
	srv.registerResources()
	go srv.keepPresence(ctx)
	return srv, nil
}

// NewAssistantToolServer is the `ley mcp` server the assistant's worker drives in process
// (docs/dev/assistant.md): the same tools, guards and refusals, dialled with client kind mcp and
// label assistant so its writes are attributed to the assistant. user is the client the person
// talking to the assistant is at, read at each call: that client's channels are the user's own,
// and a person's plain listening is paused without take_over (mcp_assistant.go). conversation
// is the worker's, which the automation tools wake; empty leaves them out. closeServer ends its
// presence, and with it every channel and job it started without keep. lookupEnv reads
// LEYLINE_BOOKMARKS as `ley mcp` does; nil is os.LookupEnv.
func NewAssistantToolServer(ctx context.Context, socket, conversation string, user func() *leylinev1.ClientInfo, lookupEnv func(string) (string, bool), stderr io.Writer) (server *mcp.Server, closeServer func(), err error) {
	if lookupEnv == nil {
		lookupEnv = os.LookupEnv
	}
	app := &App{
		Socket: socket, Stdout: io.Discard, Stderr: stderr, LookupEnv: lookupEnv,
		IsTTY: func() bool { return false }, IsErrTTY: func() bool { return false },
		TermWidth: func() int { return 0 }, TermHeight: func() int { return 0 }, ErrTermWidth: func() int { return 0 },
		clientKind: "mcp", clientLabel: "assistant",
	}
	if user == nil {
		user = func() *leylinev1.ClientInfo { return nil }
	}
	srv, err := newMCPServerFor(ctx, app, conversation, user)
	if err != nil {
		return nil, nil, err
	}
	return srv.server, srv.close, nil
}

// close ends the presence stream and the connection behind it. Whatever this
// process owned on the daemon (channels tune made, decode jobs started
// without keep) is torn down by the daemon after its presence grace.
func (srv *mcpServer) close() {
	srv.client.Close()
	<-srv.presenceDone
}

// keepPresence holds a WatchEvents stream open for the life of the server.
// Presence is per client id and every session this process opens shares the
// process id (docs/dev/engine-internals.md, "Presence"), so a channel a
// tool made on its own short-lived session outlives that session as long as
// this stream is up: it ends when the agent's conversation does, which is
// invariant 8's "ephemeral unless explicitly kept" seen from an agent. A
// stream the daemon closes (a restart) is reopened, since the tools dial
// afresh and would otherwise keep working while their channels were torn down.
func (srv *mcpServer) keepPresence(ctx context.Context) {
	defer close(srv.presenceDone)
	for {
		events, errs, err := srv.client.Events(ctx, leyline.DaemonScope())
		if err == nil {
			// The mirror is not kept: every tool reads a fresh snapshot,
			// because two tools may run at once and a shared mirror would
			// need a lock the session was not written for.
			for range events { //nolint:revive // drained only to keep the stream, and so the presence, open
			}
			err = <-errs
		}
		if ctx.Err() != nil || errors.Is(err, context.Canceled) {
			return
		}
		if leyline.Code(err) == leyline.CodeCanceled {
			// Close() ended the connection: the server is shutting down.
			return
		}
		fmt.Fprintf(srv.app.Stderr, "the daemon closed the event stream (%v); reconnecting so channels made here stay up\n", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Second):
		}
	}
}

// toolApp is the App a tool runs its session with: the same socket and
// environment, prose captured into buffers rather than written to this
// process's stderr, and plain styles, because the captured prose goes back
// to the agent as text and an SGR byte there is noise. What ley would have
// printed on stderr -- "using NFM: 2 m amateur band default", the squelch it
// measured, a retune -- is the list of decisions an agent needs.
func (srv *mcpServer) toolApp() (*App, *bytes.Buffer, *bytes.Buffer) {
	var out, errb bytes.Buffer
	app := &App{
		Stdout: &out, Stderr: &errb,
		Socket: srv.app.Socket, Executable: srv.app.Executable, LookupEnv: srv.app.LookupEnv,
		IsTTY: func() bool { return false }, IsErrTTY: func() bool { return false },
		TermWidth: func() int { return 0 }, TermHeight: func() int { return 0 }, ErrTermWidth: func() int { return 0 },
		Style: ui.Style{}, ErrStyle: ui.Style{}, styled: true,
		clientKind: srv.app.clientKind, clientLabel: srv.app.clientLabel, logFile: srv.app.logFile,
	}
	if srv.user != nil {
		app.yields = srv.yields
	}
	return app, &out, &errb
}

// toolError is the sentence a failed tool call carries: the daemon's own
// message with its stable code in brackets, the way `ley` prints it, minus
// the `ley:` prefix an agent has no use for.
func toolError(err error) error {
	if err == nil {
		return nil
	}
	return errors.New(withCode(err).Error())
}

// protoJSON is one message as the canonical proto3 JSON mapping, the shape
// `--json` prints and the shape every tool returns.
func protoJSON(m proto.Message) (json.RawMessage, error) {
	b, err := jsonMarshal.Marshal(m)
	if err != nil {
		return nil, err
	}
	return json.RawMessage(b), nil
}

// protoResult is the result of a tool whose answer is one message: the text
// beside the proto3 JSON, both as content.
func protoResult(m proto.Message, text string) (*mcp.CallToolResult, any, error) {
	raw, err := protoJSON(m)
	if err != nil {
		return nil, nil, err
	}
	return jsonResult(text, raw), nil, nil
}

// jsonResult is every tool's result: the text a verb would have printed, then
// the JSON, as two text blocks, and no structuredContent. The MCP way would be
// the JSON as structuredContent with the text beside it, and that is how this
// server began; but Claude Code hands the model only structuredContent when
// there is one and drops the content blocks (anthropics/claude-code#55677),
// so all the text the tools returned -- the tune's decisions, the scan's
// table, the squelch that never opened -- reached no agent. Content is what
// every client shows, so everything goes there. text may be empty: a list an
// agent reads whole needs no sentence. The text keeps one trailing newline:
// Claude Code joins the blocks with nothing between, and a table's last row
// ran straight into the JSON's first brace.
func jsonResult(text string, raw json.RawMessage) *mcp.CallToolResult {
	res := &mcp.CallToolResult{}
	if text = strings.TrimRight(text, "\n"); text != "" {
		res.Content = append(res.Content, &mcp.TextContent{Text: text + "\n"})
	}
	res.Content = append(res.Content, &mcp.TextContent{Text: string(raw)})
	return res
}

// composite assembles a structured result out of several messages -- tune's
// capture, channel and sink; listen_summary's channel and transcript -- each
// under its own key and each still the proto3 JSON of its message. The keys
// are the envelope; the values follow the contract.
func composite(parts map[string]any) (json.RawMessage, error) {
	out := make(map[string]json.RawMessage, len(parts))
	for k, v := range parts {
		switch x := v.(type) {
		case nil:
			out[k] = json.RawMessage("null")
		case json.RawMessage:
			out[k] = x
		case proto.Message:
			raw, err := protoJSON(x)
			if err != nil {
				return nil, err
			}
			out[k] = raw
		default:
			b, err := json.Marshal(x)
			if err != nil {
				return nil, err
			}
			out[k] = b
		}
	}
	return json.Marshal(out)
}

// mcpNoArgs is the input of a tool that takes none: an object with no
// properties, which is what the MCP schema requires of every tool.
type mcpNoArgs struct{}

// boolPtr is for the SDK's tool annotations, which take pointers so that
// "unset" can be told from "false".
func boolPtr(b bool) *bool { return &b }
