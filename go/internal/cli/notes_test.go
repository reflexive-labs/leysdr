// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/reflexive-labs/leysdr/go/internal/fakedaemon"
)

func TestNotesAppendShowListPathDelete(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	if out := mustRun(t, sock, "notes"); !strings.Contains(out, "(no notes;") {
		t.Errorf("an empty folder says so:\n%s", out)
	}
	if out := mustRun(t, sock, "notes", "append", "gmrs-log.md", "14:02", "a carrier"); out != "ley://notes/gmrs-log.md\n" {
		t.Errorf("append prints the uri alone, got %q", out)
	}
	mustRun(t, sock, "notes", "append", "ley://notes/gmrs-log.md", "14:03 gone")
	if out := mustRun(t, sock, "notes", "show", "gmrs-log.md"); out != "14:02 a carrier\n14:03 gone\n" {
		t.Errorf("show prints the note as it is, got %q", out)
	}
	out := mustRun(t, sock, "notes")
	for _, want := range []string{"NAME", "SIZE", "CHANGED", "gmrs-log.md", "27 B"} {
		if !strings.Contains(out, want) {
			t.Errorf("the notes table lacks %q:\n%s", want, out)
		}
	}
	var listed struct {
		Resources []struct {
			URI  string `json:"uri"`
			Kind string `json:"kind"`
		} `json:"resources"`
	}
	if err := json.Unmarshal([]byte(mustRun(t, sock, "--json", "notes")), &listed); err != nil {
		t.Fatal(err)
	}
	if len(listed.Resources) != 1 || listed.Resources[0].URI != "ley://notes/gmrs-log.md" || listed.Resources[0].Kind != "NOTE" {
		t.Errorf("--json is the ListResourcesResponse of NOTE resources: %+v", listed)
	}
	if path := mustRun(t, sock, "notes", "path", "gmrs-log.md"); !strings.HasSuffix(path, "/notes/gmrs-log.md\n") {
		t.Errorf("path prints the file, got %q", path)
	}
	mustRun(t, sock, "notes", "delete", "gmrs-log.md", "--yes")
	if _, _, err := run(t, t.Context(), sock, "notes", "show", "gmrs-log.md"); err == nil || !strings.Contains(err.Error(), "no note called gmrs-log.md") {
		t.Errorf("a deleted note is gone: err=%v", err)
	}
}

func TestNotesRefusals(t *testing.T) {
	t.Parallel()
	sock, _ := harness(t, fakedaemon.Options{})
	for _, tc := range []struct {
		args []string
		want string
	}{
		{[]string{"notes", "append", "Log.md", "x"}, "is not a note name"},
		{[]string{"notes", "append", "log", "x"}, "is not a note name"},
		{[]string{"notes", "delete", "log.md"}, "ley notes delete log.md --yes"},
	} {
		_, _, err := run(t, t.Context(), sock, tc.args...)
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("ley %v: err=%v, lacks %q", tc.args, err, tc.want)
		}
	}
}
