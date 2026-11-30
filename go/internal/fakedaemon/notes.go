// SPDX-License-Identifier: Apache-2.0

package fakedaemon

import (
	"context"
	"fmt"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

// Notes as the daemon keeps them (jobs.proto, "Notes"), held in memory: the
// same name rules and caps, append only, and the NOTE resource. ResolveLocalPath
// names where the daemon would keep the file; the fake writes none.

const (
	noteMaxBytes = 1 << 20
	noteMaxCount = 64
	// fakeNotesDir is the folder the fake's paths name.
	fakeNotesDir = "/tmp/leyline-fake/notes"
)

var noteNameRule = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}\.(md|txt|csv)$`)

type fakeNote struct {
	text       string
	createdNs  int64
	modifiedNs int64
}

type notesSvc struct {
	leylinev1.UnimplementedNotesServer
	d *Daemon
}

// noteName checks a reference, a bare name or its uri, against the daemon's rules.
func noteName(ref string) (string, *leyline.Error) {
	name := leyline.NoteName(ref)
	if !noteNameRule.MatchString(name) {
		return "", errorf(leyline.CodeInvalidArgument, ref,
			name+" is not a note name; a name is lower-case letters, digits and -, then .md, .txt or .csv, as gmrs-log.md")
	}
	return name, nil
}

func noteMissing(name string) *leyline.Error {
	return errorf(leyline.CodeInvalidArgument, name, "there is no note called "+name+"; ley notes lists them")
}

func noteProto(name string, n *fakeNote) *leylinev1.Note {
	return &leylinev1.Note{
		Name: name, Uri: leyline.NoteURI(name), SizeBytes: uint64(len(n.text)),
		CreatedAtNs: n.createdNs, ModifiedAtNs: n.modifiedNs,
	}
}

func noteResource(name string, n *fakeNote) *leylinev1.Resource {
	return &leylinev1.Resource{
		Uri: leyline.NoteURI(name), Kind: leylinev1.ResourceKind_NOTE,
		CreatedAtNs: n.createdNs, SizeBytes: uint64(len(n.text)),
		Metadata: map[string]string{"name": name, "modified_at_ns": strconv.FormatInt(n.modifiedNs, 10)},
	}
}

// AppendNote implements Notes.
func (s notesSvc) AppendNote(ctx context.Context, req *leylinev1.AppendNoteRequest) (*leylinev1.Note, error) {
	d := s.d
	d.touchUnary(clientFrom(ctx))
	name, lerr := noteName(req.GetName())
	if lerr != nil {
		return nil, fail(ctx, lerr)
	}
	text := req.GetText()
	if text == "" {
		return nil, fail(ctx, errorf(leyline.CodeInvalidArgument, name, "there is nothing to append to "+name))
	}
	if !strings.HasSuffix(text, "\n") {
		text += "\n"
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	n := d.notes[name]
	if n == nil && len(d.notes) >= noteMaxCount {
		return nil, fail(ctx, errorf(leyline.CodeFailedPrecondition, name,
			fmt.Sprintf("the notes folder is full at %d notes; delete one before starting %s", noteMaxCount, name)))
	}
	size := len(text)
	if n != nil {
		size += len(n.text)
	}
	if size > noteMaxBytes {
		return nil, fail(ctx, errorf(leyline.CodeFailedPrecondition, name,
			fmt.Sprintf("%s would grow past %d KiB, the most a note holds; start another note", name, noteMaxBytes/1024)))
	}
	now := time.Now().UnixNano()
	if n == nil {
		n = &fakeNote{createdNs: now}
		d.notes[name] = n
	}
	n.text += text
	n.modifiedNs = now
	return noteProto(name, n), nil
}

// ReadNote implements Notes.
func (s notesSvc) ReadNote(ctx context.Context, req *leylinev1.NoteRef) (*leylinev1.NoteText, error) {
	d := s.d
	d.touchUnary(clientFrom(ctx))
	name, lerr := noteName(req.GetName())
	if lerr != nil {
		return nil, fail(ctx, lerr)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	n := d.notes[name]
	if n == nil {
		return nil, fail(ctx, noteMissing(name))
	}
	return &leylinev1.NoteText{Note: noteProto(name, n), Text: n.text}, nil
}

// noteResourcesLocked is every note, newest change first. Caller holds d.mu.
func (d *Daemon) noteResourcesLocked() []*leylinev1.Resource {
	names := make([]string, 0, len(d.notes))
	for name := range d.notes {
		names = append(names, name)
	}
	sort.Slice(names, func(i, j int) bool {
		a, b := d.notes[names[i]], d.notes[names[j]]
		if a.modifiedNs != b.modifiedNs {
			return a.modifiedNs > b.modifiedNs
		}
		return names[i] < names[j]
	})
	out := make([]*leylinev1.Resource, 0, len(names))
	for _, name := range names {
		out = append(out, noteResource(name, d.notes[name]))
	}
	return out
}

// noteResourceCall answers GetResource ("get"), ResolveLocalPath ("path") and
// DeleteResource ("delete") for a ley://notes/ uri; handled is false for any
// other uri.
func (d *Daemon) noteResourceCall(ctx context.Context, uri, call string) (res any, handled bool, err error) {
	if !strings.HasPrefix(uri, "ley://notes/") {
		return nil, false, nil
	}
	name, lerr := noteName(uri)
	if lerr != nil {
		return nil, true, fail(ctx, lerr)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	n := d.notes[name]
	if n == nil {
		return nil, true, fail(ctx, noteMissing(name))
	}
	switch call {
	case "get":
		return noteResource(name, n), true, nil
	case "path":
		return &leylinev1.LocalPath{Path: filepath.Join(fakeNotesDir, name)}, true, nil
	default:
		delete(d.notes, name)
		return &leylinev1.DeletedResource{Uri: leyline.NoteURI(name), FreedBytes: uint64(len(n.text))}, true, nil
	}
}
