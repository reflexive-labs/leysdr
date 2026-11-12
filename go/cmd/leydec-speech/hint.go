// SPDX-License-Identifier: Apache-2.0

package main

import "strings"

// hintEnv names a vocabulary hint that takes the place of --hint, so a measurement can vary the
// hint without reinstalling the manifest that carries --hint.
const hintEnv = "LEYDEC_SPEECH_HINT"

// defaultHint is the vocabulary every call starts with: the phonetic alphabet, spelled the way
// go/pkg/callsign reads it, and the words of a net. A speech model writes a callsign spoken
// phonetically as the words it heard, and with these in the prompt it spells them the way the
// callsign pattern folds them back. Whisper reads at most 224 tokens of prompt, keeping the last,
// so this stays short and --hint, which comes after it, is never the part cut.
const defaultHint = "Amateur radio. Alpha, Bravo, Charlie, Delta, Echo, Foxtrot, Golf, Hotel, India, " +
	"Juliet, Kilo, Lima, Mike, November, Oscar, Papa, Quebec, Romeo, Sierra, Tango, Uniform, " +
	"Victor, Whiskey, X-ray, Yankee, Zulu. Niner. Net control, check-in, go ahead, over, roger, " +
	"copy, QSL, QSO, 73, this is, clear, monitoring, repeater, simplex."

// vocabularyHint is the prompt sent with the audio: the default, then the hint from
// LEYDEC_SPEECH_HINT when it is set and from --hint otherwise.
func vocabularyHint(flagHint string, getenv func(string) string) string {
	extra := strings.TrimSpace(flagHint)
	if env := strings.TrimSpace(getenv(hintEnv)); env != "" {
		extra = env
	}
	if extra == "" {
		return defaultHint
	}
	return defaultHint + " " + extra
}

// carryRunes bounds the words carried from one piece of a transmission into the prompt of the
// next. The default hint is about 90 tokens and 200 characters of English about 50, so hint and
// carry stay well inside the 224 tokens Whisper reads; a long --hint pushes the start of the
// default hint out first, never the carry, which goes last.
const carryRunes = 200

// carryTail is the end of the previous piece's text as context for the next: at most carryRunes,
// starting on a word, trimmed. Empty when there is nothing to carry.
func carryTail(previous string) string {
	r := []rune(strings.TrimSpace(previous))
	if len(r) <= carryRunes {
		return string(r)
	}
	tail := r[len(r)-carryRunes:]
	if r[len(r)-carryRunes-1] != ' ' {
		// The cut fell inside a word: start after it.
		i := 0
		for i < len(tail) && tail[i] != ' ' {
			i++
		}
		tail = tail[i:]
	}
	return strings.TrimSpace(string(tail))
}

// promptFor is the prompt sent with one segment: the vocabulary hint, then, for a segment that
// continues the one before it (a transmission cut at the manifest's max_segment_ms), the tail of
// what that one said, so the model reads on from the words before the cut instead of starting
// cold. previous is empty for a segment that does not continue.
func promptFor(hint, previous string) string {
	tail := carryTail(previous)
	switch {
	case tail == "":
		return hint
	case hint == "":
		return tail
	}
	return hint + " " + tail
}
