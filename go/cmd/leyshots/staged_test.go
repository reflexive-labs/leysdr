// SPDX-License-Identifier: Apache-2.0

package main

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"testing"
)

// Every default the app remembers between launches (a `static let …Key = "…"` beside its
// UserDefaults reads) is one a staged launch gives empty, so a launch of the copy by hand cannot
// change where a check run starts; and every key forgotten is still one the app has. The
// inspector groups' @AppStorage keys are not among them: the app clears those itself at a staged
// launch (DeterministicFrames.registerDefaults), and a run reads them back after a press.
func TestStagedForgetsAppDefaults(t *testing.T) {
	dir := filepath.Join("..", "..", "..", sourcesDir, "LeylineApp")
	files, err := filepath.Glob(filepath.Join(dir, "*.swift"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no Swift files in %s: %v", dir, err)
	}
	key := regexp.MustCompile(`static let \w+Key = "([^"]+)"`)
	var keys []string
	for _, p := range files {
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range key.FindAllStringSubmatch(string(b), -1) {
			keys = append(keys, m[1])
			if !slices.Contains(stagedForgotten, m[1]) {
				t.Errorf("%s: the app remembers %q, which stagedForgotten does not give empty", filepath.Base(p), m[1])
			}
		}
	}
	for _, k := range stagedForgotten {
		if !slices.Contains(keys, k) {
			t.Errorf("stagedForgotten gives %q empty, which no file in %s names", k, dir)
		}
	}
}

func TestStagedArgs(t *testing.T) {
	args := stagedArgs()
	if len(args) != 2+2*len(stagedForgotten) || args[0] != "-ApplePersistenceIgnoreState" || args[1] != "YES" {
		t.Fatalf("stagedArgs() = %q", args)
	}
	for i, k := range stagedForgotten {
		if args[2+2*i] != "-"+k || args[3+2*i] != "" {
			t.Errorf("stagedArgs()[%d:%d] = %q, want [-%s \"\"]", 2+2*i, 4+2*i, args[2+2*i:4+2*i], k)
		}
	}
}
