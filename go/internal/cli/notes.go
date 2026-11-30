// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"strconv"
	"strings"

	"github.com/spf13/cobra"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
)

func newNotesCommand(app *App) *cobra.Command {
	cmd := &cobra.Command{
		Use:   "notes",
		Short: "List the notes the assistant and you have written",
		Long: `notes lists the daemon's notes, newest change first: text files the
assistant appends to as it works (a log of a band, what it found overnight),
kept in a folder beside the conversations. A note is ley://notes/<name>, and
'ley notes path' says where the file is, so 'open "$(ley notes path
gmrs-log.md)"' opens it.

A note only grows: 'ley notes append' adds to its end and nothing replaces
what is there. A note stops at 1 MiB and the folder at 64 notes; 'ley notes
delete' removes one, as deleting the file in Finder does.

A name is lower-case letters, digits and -, ending in .md, .txt or .csv.

--json prints a ListResourcesResponse.`,
		Example: `  ley notes                            # every note, newest change first
  ley notes show gmrs-log.md           # print one
  open "$(ley notes path gmrs-log.md)" # open it in its app
  ley notes append gmrs-log.md "14:02 a carrier on 462.5625"
  ley notes delete gmrs-log.md         # asks first; --yes does not`,
		GroupID: GroupLooking,
		Args:    cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			return runNotes(cmd.Context(), app)
		},
	}
	cmd.AddCommand(newNotesShowCommand(app), newNotesPathCommand(app), newNotesAppendCommand(app),
		newNotesDeleteCommand(app))
	return cmd
}

func runNotes(ctx context.Context, app *App) error {
	c, err := app.dial(ctx)
	if err != nil {
		return app.notRunning(err)
	}
	defer c.Close()
	found, err := c.ListNotes(ctx)
	if err != nil {
		return app.notRunning(err)
	}
	if app.JSON {
		return app.printJSON(&leylinev1.ListResourcesResponse{Resources: found})
	}
	s := tableStyle(app)
	cols := []column{{head: "NAME", min: 8}, {head: "SIZE"}, {head: "CHANGED"}}
	for _, r := range found {
		modified, _ := strconv.ParseInt(r.GetMetadata()["modified_at_ns"], 10, 64)
		add(cols, r.GetMetadata()["name"], recordingSize(r.GetSizeBytes()), recordingClock(modified))
	}
	_, _ = printColumns(app.Stdout, s, cols, nil)
	if len(found) == 0 {
		fmt.Fprintln(app.Stdout, s.Muted("(no notes; the assistant writes them, and ley notes append starts one)"))
	}
	return nil
}

func newNotesShowCommand(app *App) *cobra.Command {
	return &cobra.Command{
		Use:   "show <name>",
		Short: "Print one note",
		Long: `show prints the note as it is, with nothing added, so it pipes.

The name is the note's file name or its ley://notes/ URI.

--json prints a NoteText: the note and its whole text.`,
		Example: `  ley notes show gmrs-log.md
  ley notes show gmrs-log.md | tail -5`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			got, err := c.Notes.ReadNote(ctx, &leylinev1.NoteRef{Name: leyline.NoteName(args[0])})
			if err != nil {
				return err
			}
			if app.JSON {
				return app.printJSON(got)
			}
			_, err = io.WriteString(app.Stdout, got.GetText())
			return err
		},
	}
}

func newNotesPathCommand(app *App) *cobra.Command {
	return &cobra.Command{
		Use:   "path <name>",
		Short: "Print where a note is on this machine",
		Long: `path prints the note's file and nothing else, so it composes:

  open "$(ley notes path gmrs-log.md)"      open it in its app
  open -R "$(ley notes path gmrs-log.md)"   reveal it in Finder

With --json it is a LocalPath object ({"path": "..."}).`,
		Example: `  ley notes path gmrs-log.md
  open -R "$(ley notes path gmrs-log.md)"`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			path, err := c.ResolveLocalPath(ctx, leyline.NoteURI(args[0]))
			if err != nil {
				return err
			}
			if app.JSON {
				return app.printJSON(&leylinev1.LocalPath{Path: path})
			}
			fmt.Fprintln(app.Stdout, path)
			return nil
		},
	}
}

func newNotesAppendCommand(app *App) *cobra.Command {
	return &cobra.Command{
		Use:   "append <name> [text...]",
		Short: "Add a line to the end of a note, starting it if need be",
		Long: `append adds the text to the end of the note, and a newline after it when it
has none, creating the note when it does not exist yet. With no text after
the name it reads the text from stdin. Nothing is replaced: a note only
grows, up to 1 MiB.

It prints the note's ley://notes/ URI. --json prints the Note as it stands
after the append.`,
		Example: `  ley notes append gmrs-log.md "14:02 a carrier on 462.5625"
  date | ley notes append night.txt`,
		Args: cobra.MinimumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			text := strings.Join(args[1:], " ")
			if len(args) == 1 {
				if app.IsInTTY() {
					return usageErrorf("nothing to append; give the text after the name, or pipe it in")
				}
				raw, err := io.ReadAll(bufio.NewReader(app.Stdin))
				if err != nil {
					return err
				}
				text = string(raw)
			}
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			note, err := c.Notes.AppendNote(ctx, &leylinev1.AppendNoteRequest{Name: leyline.NoteName(args[0]), Text: text})
			if err != nil {
				return err
			}
			if app.JSON {
				return app.printJSON(note)
			}
			fmt.Fprintln(app.Stdout, note.GetUri())
			return nil
		},
	}
}

func newNotesDeleteCommand(app *App) *cobra.Command {
	var yes bool
	cmd := &cobra.Command{
		Use:   "delete <name>",
		Short: "Delete a note",
		Long: `delete removes the note's file. On a terminal it asks first; --yes deletes
without asking, and is required when stdin is not a terminal. Deleting the
file in Finder does the same thing.

--json prints a DeletedResource: the uri and freed_bytes.`,
		Example: `  ley notes delete gmrs-log.md
  ley notes delete gmrs-log.md --yes`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			name := leyline.NoteName(args[0])
			if !yes && !app.IsInTTY() {
				return usageErrorf("stdin is not a terminal, so nobody can confirm the delete. Run: ley notes delete %s --yes", name)
			}
			ctx := cmd.Context()
			c, err := app.dial(ctx)
			if err != nil {
				return app.notRunning(err)
			}
			defer c.Close()
			uri := leyline.NoteURI(name)
			if !yes {
				res, gerr := c.GetResource(ctx, uri)
				if gerr != nil {
					return gerr
				}
				fmt.Fprintf(app.Stderr, "Delete %s, %s? [y/N] ", name, recordingSize(res.GetSizeBytes()))
				answer, _ := bufio.NewReader(app.Stdin).ReadString('\n')
				if a := strings.ToLower(strings.TrimSpace(answer)); a != "y" && a != "yes" {
					fmt.Fprintln(app.Stderr, "Kept "+name+"; nothing was deleted.")
					return nil
				}
			}
			deleted, err := c.Resources.DeleteResource(ctx, &leylinev1.ResourceRef{Uri: uri})
			if err != nil {
				return err
			}
			fmt.Fprintf(app.Stderr, "%s %s, %s freed\n", app.ErrStyle.Ok("Deleted"), name, recordingSize(deleted.GetFreedBytes()))
			if app.JSON {
				return app.printJSON(deleted)
			}
			return nil
		},
	}
	cmd.Flags().BoolVarP(&yes, "yes", "y", false, "delete without asking")
	return cmd
}
