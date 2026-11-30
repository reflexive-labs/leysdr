// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"github.com/reflexive-labs/leysdr/go/internal/daemonrun"
)

// runOptions are `leyshots run`'s inputs: where things are and which scenes to take.
type runOptions struct {
	root, scenes, out, cache string
	only                     []string
	// The programs a run drives.
	leylined, ley, leyfix, tmux, python, swift, app string
	decoders                                        string
	goos                                            string
	stdout                                          io.Writer
	logf                                            func(string, ...any)
	// leyfixSrc is leyfixSourceHash of the checkout, which a cached fixture must match.
	leyfixSrc string
	// stageApp turns app into the bundle a staged run launches (stagedApp: a copy under its own
	// bundle identifier); nil launches app as it is.
	stageApp func(ctx context.Context, app string) (string, error)
}

// errHTMLOnly is a page rendered to HTML on a machine that cannot draw it to a PNG.
var errHTMLOnly = errors.New("HTML only: drawing it to a PNG needs macOS")

// errNeedsMac is a scene that drives the app.
var errNeedsMac = errors.New("needs macOS")

// outcome is what became of one scene.
type outcome struct {
	scene  string
	status string
	shot   *Shot
}

// runScenes takes each selected scene in turn, writes its image and its shots.json entry into
// o.out, and prints a line per scene. Scenes that cannot be taken on this platform are reported,
// not failed; a scene that breaks is reported and the run goes on to the next.
func runScenes(ctx context.Context, o runOptions) error {
	f, err := Load(o.scenes)
	if err != nil {
		return err
	}
	scenes, err := f.Select(o.only)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(o.out, 0o755); err != nil {
		return err
	}
	if o.leyfixSrc == "" {
		if o.leyfixSrc, err = leyfixSourceHash(o.root); err != nil {
			return err
		}
	}
	manifestPath := filepath.Join(o.out, "shots.json")
	manifest, err := readManifest(manifestPath)
	if err != nil {
		return err
	}
	if o.stageApp != nil && o.goos == "darwin" && slices.ContainsFunc(scenes, func(s *Scene) bool {
		return s.Kind == kindApp || s.Kind == kindComposite
	}) {
		if o.app, err = o.stageApp(ctx, o.app); err != nil {
			return err
		}
	}
	tm := &tmuxRunner{bin: o.tmux}
	defer tm.stop()
	if stageManagerOn(ctx) {
		o.logf("warning: Stage Manager is on; it draws a window that is not in front as a thumbnail, and an app shot taken then fails. Turn it off in Control Centre for the run")
	}
	prov := provenance(ctx, o)
	var results []outcome
	failed := 0
	for _, s := range scenes {
		o.logf("%s: %s", s.Name(), s.Kind)
		shot, err := runScene(ctx, o, f, s, tm)
		res := outcome{scene: s.Name(), shot: shot}
		switch {
		case err == nil:
			shot.LeyVersion, shot.Commit = prov.ley, prov.commit
			manifest.put(*shot)
			res.status = fmt.Sprintf("ok %d×%d", shot.Width, shot.Height)
		case errors.Is(err, errHTMLOnly), errors.Is(err, errNeedsMac):
			res.status = "skipped: " + err.Error()
		default:
			failed++
			res.status = "failed: " + err.Error()
		}
		results = append(results, res)
		if ctx.Err() != nil {
			break
		}
	}
	if err := manifest.write(manifestPath); err != nil {
		return err
	}
	for _, r := range results {
		fmt.Fprintf(o.stdout, "%-24s %s\n", r.scene, r.status)
	}
	if failed > 0 {
		return fmt.Errorf("%d scene(s) failed; each scene's daemon log is in %s", failed, filepath.Join(o.out, "run"))
	}
	return nil
}

type prov struct{ ley, commit string }

// provenance is what shots.json records about the tools: `ley --version` and the commit.
func provenance(ctx context.Context, o runOptions) prov {
	var p prov
	if b, err := exec.CommandContext(ctx, o.ley, "--version").Output(); err == nil {
		p.ley = strings.TrimSpace(string(b))
	}
	if b, err := exec.CommandContext(ctx, "git", "-C", o.root, "describe", "--always", "--dirty", "--abbrev=7").Output(); err == nil {
		p.commit = strings.TrimSpace(string(b))
	}
	return p
}

// runScene takes one scene.
func runScene(ctx context.Context, o runOptions, f *File, s *Scene, tm *tmuxRunner) (*Shot, error) {
	out := filepath.Join(o.out, s.Asset)
	shot := &Shot{Asset: s.Asset, Scale: 2, Alt: altText(s.Alt, len(s.Fixtures) > 0), Scene: s.Name()}
	switch s.Kind {
	case kindIcon:
		if o.goos != "darwin" {
			return nil, errNeedsMac
		}
		cmd := exec.CommandContext(ctx, o.swift, filepath.Join(o.root, "scripts", "render-icon.swift"), "--png", "1024", out)
		if b, err := cmd.CombinedOutput(); err != nil {
			return nil, fmt.Errorf("render-icon.swift: %w\n%s", err, b)
		}
		return finish(shot, out)
	case kindTable:
		src, err := os.Open(f.Path(s.Table.Source))
		if err != nil {
			return nil, err
		}
		page, err := tableHTML(s.Name(), s.Table, src)
		_ = src.Close() // read-only
		if err != nil {
			return nil, err
		}
		if err := renderPage(ctx, o, s, page, s.Table.Width, out); err != nil {
			return nil, err
		}
		return finish(shot, out)
	case kindApp, kindComposite:
		if o.goos != "darwin" {
			return nil, errNeedsMac
		}
	}

	run := filepath.Join(o.out, "run", s.Name())
	in := sceneSetup{fixtures: s.Fixtures, clock: s.Clock, bookmarks: f.Path(s.Bookmarks), steps: s.Steps, site: true}
	var err error
	if s.AI != nil {
		if in.ai, err = s.AI.stub(f.Path); err != nil {
			return nil, err
		}
	}
	if s.Speech != nil {
		if in.speech, err = s.Speech.stub(f.Path); err != nil {
			return nil, err
		}
	}
	sr, err := startScene(ctx, o, in, run)
	if err != nil {
		return nil, err
	}
	defer sr.stop()
	shot.Fixtures = map[string]json.RawMessage{}
	for i, ref := range s.Fixtures {
		shot.Fixtures[ref.Name] = sr.fixtures[i].Generator
	}
	env := sr.env
	tm.env = env

	switch s.Kind {
	case kindTerminal:
		panes, err := tm.session(ctx, s.Name(), s.Terminal, s.Settle)
		if err != nil {
			return nil, err
		}
		if err := renderTerminal(ctx, o, s, panes, out); err != nil {
			return nil, err
		}
		return finish(shot, out)
	case kindApp:
		if len(s.App) > 0 {
			d, err := startDriven(ctx, o, f, s, sr, run)
			if err != nil {
				return nil, err
			}
			defer d.quit(ctx)
			if err := d.commands(ctx); err != nil {
				return nil, err
			}
			if err := d.crop(s.Crop, out); err != nil {
				return nil, err
			}
			return finish(shot, out)
		}
		a, err := launchApp(ctx, o.app, f, s, run, env, o.logf)
		if err != nil {
			return nil, err
		}
		defer a.quit()
		if err := a.capture(ctx, s.Crop, out); err != nil {
			return nil, err
		}
		return finish(shot, out)
	case kindComposite:
		// The first pane's command runs before the app starts, so the app opens on the channel it
		// tunes, unless it is to be seen following it (after_app); the rest are typed once the app
		// is showing, so it shows them land.
		if err := tm.open(ctx, s.Name(), s.Terminal); err != nil {
			return nil, err
		}
		defer tm.closeSession(ctx, s.Name())
		first := 0
		if !s.Terminal.Panes[0].AfterApp {
			if err := tm.typePane(ctx, s.Name(), 0, s.Terminal.Panes[0]); err != nil {
				return nil, err
			}
			if err := sleep(ctx, 2); err != nil {
				return nil, err
			}
			first = 1
		}
		var takeApp func(string) error
		if len(s.App) > 0 {
			d, err := startDriven(ctx, o, f, s, sr, run)
			if err != nil {
				return nil, err
			}
			defer d.quit(ctx)
			takeApp = func(p string) error {
				if err := d.commands(ctx); err != nil {
					return err
				}
				return d.crop(s.Crop, p)
			}
		} else {
			a, err := launchApp(ctx, o.app, f, s, run, env, o.logf)
			if err != nil {
				return nil, err
			}
			defer a.quit()
			takeApp = func(p string) error { return a.capture(ctx, s.Crop, p) }
		}
		for i := first; i < len(s.Terminal.Panes); i++ {
			if err := tm.typePane(ctx, s.Name(), i, s.Terminal.Panes[i]); err != nil {
				return nil, err
			}
		}
		if err := sleep(ctx, s.Settle); err != nil {
			return nil, err
		}
		appPNG, termPNG := filepath.Join(run, "app.png"), filepath.Join(run, "terminal.png")
		if err := takeApp(appPNG); err != nil {
			return nil, err
		}
		panes, err := tm.read(ctx, s.Name())
		if err != nil {
			return nil, err
		}
		if err := renderTerminal(ctx, o, s, panes, termPNG); err != nil {
			return nil, err
		}
		var imgs []image.Image
		for _, p := range []string{appPNG, termPNG} {
			img, err := readPNG(p)
			if err != nil {
				return nil, err
			}
			imgs = append(imgs, img)
		}
		// 16 pt of ground around and between them, at 2×.
		if err := writePNG(out, composite(imgs, 2*paddingPx)); err != nil {
			return nil, err
		}
		return finish(shot, out)
	}
	return nil, fmt.Errorf("unknown kind %q", s.Kind)
}

// sceneSetup is what a scene does before anything is shot or checked: the fixtures it plays, the
// daemon's clock, the bookmarks it imports (a path already resolved, or empty) and its ley steps.
type sceneSetup struct {
	fixtures  []FixtureRef
	clock     string
	bookmarks string
	steps     []Step
	// ai, when set, runs the daemon's assistant on a script and adds its key first (ai.go).
	ai *aiStub
	// sweepDwellMs, when set, is the shortest dwell of a scan on a file radio (--file-scan-dwell).
	sweepDwellMs int
	// heldRadios are leylined --test-held-radio values: radios listed as held that never open.
	heldRadios []string
	// speech, when set, makes the daemon's speech decoder the scripted engine (speech.go).
	speech *speechStub
	// site is a site scene's daemon, started with --hide-test-decoders so its list leaves out the
	// test_only decoders a person's app never shows; a check scene's lists them, as its goldens do.
	site bool
}

// sceneRun is a scene's own daemon, set up and running.
type sceneRun struct {
	daemon   *daemonrun.Daemon
	fixtures []*fixtureFile // in the order of sceneSetup.fixtures
	// env points a client at the daemon and the scene's bookmarks file.
	env      []string
	stepsLog *os.File
}

// stop ends the daemon and closes the steps log.
func (sr *sceneRun) stop() {
	_ = sr.stepsLog.Close() // only appended to; a lost line is not worth failing the scene over
	sr.daemon.Stop()
}

// startScene empties the run directory, generates the fixtures, starts the scene's
// leylined --no-hardware there, imports the bookmarks, plays each fixture and runs the steps,
// logging every ley command and its output to steps.log in the run directory.
func startScene(ctx context.Context, o runOptions, in sceneSetup, run string) (*sceneRun, error) {
	if err := os.RemoveAll(run); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(run, 0o755); err != nil {
		return nil, err
	}
	var files []*fixtureFile
	for _, ref := range in.fixtures {
		ff, err := ensureFixture(ctx, o.leyfix, o.cache, ref, o.leyfixSrc, o.logf)
		if err != nil {
			return nil, err
		}
		files = append(files, ff)
	}
	// The plugins (leydec-*) are installed beside ley; the daemon finds them on PATH.
	pathEnv := "PATH=" + filepath.Dir(o.ley) + string(os.PathListSeparator) + os.Getenv("PATH")
	daemonEnv := []string{pathEnv}
	if in.ai != nil {
		aiEnv, err := in.ai.install(run, o.ley)
		if err != nil {
			return nil, err
		}
		daemonEnv = append(daemonEnv, aiEnv...)
	}
	decoders := o.decoders
	if in.speech != nil {
		dir, speechEnv, err := in.speech.install(run, o.decoders)
		if err != nil {
			return nil, err
		}
		decoders = dir
		daemonEnv = append(daemonEnv, speechEnv...)
	}
	d, err := daemonrun.Start(ctx, daemonrun.Options{
		// A shot or check plays its fixtures on the Mac's speakers otherwise, beside the person
		// working there; the channel still has its sink, so the app shows what it would.
		Bin: o.leylined, Dir: run, Decoders: decoders, WallClock: in.clock, Label: "leyshots", Env: daemonEnv,
		Unset: append(slices.Clone(aiEnvNames), speechScriptEnv), NoAudio: true, FileScanDwellMs: in.sweepDwellMs,
		HideTestDecoders: in.site, HeldRadios: in.heldRadios,
	})
	if err != nil {
		return nil, err
	}
	steps, err := os.Create(filepath.Join(run, "steps.log"))
	if err != nil {
		d.Stop()
		return nil, err
	}
	sr := &sceneRun{
		daemon: d, fixtures: files, stepsLog: steps,
		env: []string{
			"LEYLINE_SOCKET=" + d.Socket, "LEYLINE_BOOKMARKS=" + filepath.Join(run, "bookmarks.json"),
			// The names given to transmitters, beside the bookmarks, so a scene that names one
			// never writes the person's own labels.json.
			"LEYLINE_LABELS=" + filepath.Join(run, "labels.json"),
			pathEnv, "COLORTERM=truecolor", "LANG=en_US.UTF-8",
		},
	}
	if in.clock != "" {
		// The app reads the daemon's dates against the same clock (AppControl.wallClockOffset),
		// so an automation's next and ended times are as far off as they are in the daemon.
		sr.env = append(sr.env, "LEYLINE_APP_WALL_CLOCK="+in.clock)
	}
	if err := sr.setUp(ctx, o, in); err != nil {
		sr.stop()
		return nil, err
	}
	return sr, nil
}

// ley runs one ley command against the scene's daemon with stdin, its output in steps.log.
func (sr *sceneRun) ley(ctx context.Context, o runOptions, stdin string, args ...string) error {
	fmt.Fprintf(sr.stepsLog, "$ ley %s\n", strings.Join(args, " "))
	cmd := exec.CommandContext(ctx, o.ley, args...)
	cmd.Env = append(os.Environ(), sr.env...)
	cmd.Stdin = strings.NewReader(stdin)
	cmd.Stdout, cmd.Stderr = sr.stepsLog, sr.stepsLog
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("ley %s: %w; the output is in %s", strings.Join(args, " "), err, sr.stepsLog.Name())
	}
	return nil
}

// play makes each fixture a radio with a channel tuned on it; the channel outlives the command.
// The app needs one tuned before it starts: a staged run does not reopen a band.
func (sr *sceneRun) play(ctx context.Context, o runOptions) error {
	for _, ff := range sr.fixtures {
		if err := sr.ley(ctx, o, "", "play", ff.Path, "--persistent", "--loop"); err != nil {
			return err
		}
	}
	return nil
}

// restart starts the halted daemon again on the same socket, store and data, and plays the
// fixtures again: a daemon does not keep a file device across a restart, while the bookmarks,
// keys and recordings it keeps are still there.
func (sr *sceneRun) restart(ctx context.Context, o runOptions) error {
	if err := sr.daemon.Resume(ctx); err != nil {
		return err
	}
	return sr.play(ctx, o)
}

// setUp imports the bookmarks, plays the fixtures, adds the AI key and runs the steps.
func (sr *sceneRun) setUp(ctx context.Context, o runOptions, in sceneSetup) error {
	leyIn := func(stdin string, args ...string) error { return sr.ley(ctx, o, stdin, args...) }
	ley := func(args ...string) error { return leyIn("", args...) }
	if in.bookmarks != "" {
		if err := ley("bookmarks", "import", in.bookmarks); err != nil {
			return err
		}
	}
	if err := sr.play(ctx, o); err != nil {
		return err
	}
	if in.ai != nil {
		for _, c := range in.ai.steps() {
			if err := leyIn(c.stdin, c.args...); err != nil {
				return err
			}
		}
	}
	for _, st := range in.steps {
		if st.Wait > 0 {
			o.logf("waiting %.0f s", st.Wait)
			if err := sleep(ctx, st.Wait); err != nil {
				return err
			}
			continue
		}
		if err := ley(st.Ley...); err != nil {
			return err
		}
	}
	return nil
}

// finish reads the written image's size and sha256 into the shot.
func finish(shot *Shot, path string) (*Shot, error) {
	w, h, err := pngSize(path)
	if err != nil {
		return nil, err
	}
	shot.Width, shot.Height = w, h
	if shot.PNGSHA256, err = fileSHA256(path); err != nil {
		return nil, err
	}
	return shot, nil
}

// renderTerminal writes the panes as a page beside the image and draws it.
func renderTerminal(ctx context.Context, o runOptions, s *Scene, panes []paneCapture, out string) error {
	page, err := terminalHTML(s.Name(), s.Terminal, panes, ansiToHTML(ctx, o.python, filepath.Join(o.root, "scripts", "ansi2html.py")))
	if err != nil {
		return err
	}
	return renderPage(ctx, o, s, page, terminalWidthPt(s.Terminal.Cols), out)
}

// renderPage writes page as <out>.html and, on macOS, draws it to out with
// scripts/render-html.swift at widthPt points, which gives a 2× PNG.
func renderPage(ctx context.Context, o runOptions, s *Scene, page string, widthPt float64, out string) error {
	htmlPath := strings.TrimSuffix(out, filepath.Ext(out)) + ".html"
	if err := os.WriteFile(htmlPath, []byte(page), 0o644); err != nil {
		return err
	}
	o.logf("%s: wrote %s", s.Name(), htmlPath)
	if o.goos != "darwin" {
		return errHTMLOnly
	}
	cmd := exec.CommandContext(ctx, o.swift, filepath.Join(o.root, "scripts", "render-html.swift"), htmlPath, out,
		"--width", fmt.Sprintf("%.0f", widthPt))
	if b, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("render-html.swift: %w\n%s", err, b)
	}
	return nil
}

// stageManagerOn reports whether macOS's Stage Manager is enabled; false off macOS or when the
// setting cannot be read.
func stageManagerOn(ctx context.Context) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	out, err := exec.CommandContext(ctx, "defaults", "read", "com.apple.WindowManager", "GloballyEnabled").Output()
	return err == nil && strings.TrimSpace(string(out)) == "1"
}
