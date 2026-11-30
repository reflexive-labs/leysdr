// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
)

// The daemon folds a carrier automation's detections with ley monitor's rules
// (engine/Sources/LeylineServer/Automations/CarrierFold.swift). Both folds are checked against
// the same recorded detection sequences in fixtures/detections: this test runs ley monitor's fold
// (nearestCarrier, then filterMonitorCarriers at its defaults) over each sequence and compares
// with the expected carriers the engine's CarrierFoldTests read. -update rewrites them from this
// fold, which is the reference.

type foldLine struct {
	TMs           int64   `json:"t_ms"`
	CenterHz      uint64  `json:"center_hz"`
	BandwidthHz   uint32  `json:"bandwidth_hz"`
	SnrDb         float64 `json:"snr_db"`
	Looks         uint32  `json:"looks"`
	LooksPossible uint32  `json:"looks_possible"`
}

type foldExpected struct {
	MinSNRDb float64           `json:"min_snr_db"`
	SkirtDb  float64           `json:"skirt_db"`
	Carriers []foldExpectedRow `json:"carriers"`
}

type foldExpectedRow struct {
	CenterHz  uint64  `json:"center_hz"`
	FirstMs   int64   `json:"first_ms"`
	LastMs    int64   `json:"last_ms"`
	PeakSNRDb float64 `json:"peak_snr_db"`
}

// foldSequence is runMonitor's record closure over the lines, times in ms rather than seconds
// since the start so the engine's test reads the same integers.
func foldSequence(t *testing.T, path string) ([]string, map[string]*monitorCarrier) {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	carriers := map[string]*monitorCarrier{}
	var order []string
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		var l foldLine
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		d := &leylinev1.Detection{CenterHz: l.CenterHz, BandwidthHz: l.BandwidthHz, SnrDb: l.SnrDb, Looks: l.Looks, LooksPossible: l.LooksPossible}
		now := float64(l.TMs)
		if c := nearestCarrier(carriers, order, d); c != nil {
			c.lastS = now
			if d.SnrDb > c.peakSNR {
				c.peakSNR, c.centerHz, c.bwHz = d.SnrDb, d.CenterHz, d.BandwidthHz
			}
			c.looks = max(c.looks, d.Looks)
			c.looksPossible = max(c.looksPossible, d.LooksPossible)
			continue
		}
		id := fmt.Sprintf("carrier-%d", len(order))
		carriers[id] = &monitorCarrier{id: id, centerHz: d.CenterHz, bwHz: d.BandwidthHz, firstS: now, lastS: now, peakSNR: d.SnrDb, looks: d.Looks, looksPossible: d.LooksPossible}
		order = append(order, id)
	}
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	return order, carriers
}

func TestMonitorFoldMatchesTheRecordedSequences(t *testing.T) {
	t.Parallel()
	dir := "../../../fixtures/detections"
	for _, name := range []string{"scan_band", "band_keyed"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			order, carriers := foldSequence(t, filepath.Join(dir, name+".ndjson"))
			o := monitorOptions{minSNR: 8, skirtDb: 25}
			rows, _ := filterMonitorCarriers(order, carriers, o)
			got := foldExpected{MinSNRDb: o.minSNR, SkirtDb: o.skirtDb, Carriers: []foldExpectedRow{}}
			for _, c := range rows {
				got.Carriers = append(got.Carriers, foldExpectedRow{CenterHz: c.centerHz, FirstMs: int64(c.firstS), LastMs: int64(c.lastS), PeakSNRDb: c.peakSNR})
			}
			path := filepath.Join(dir, name+".expected.json")
			if *update {
				out, _ := json.MarshalIndent(got, "", "  ")
				if err := os.WriteFile(path, append(out, '\n'), 0o644); err != nil {
					t.Fatal(err)
				}
				return
			}
			raw, err := os.ReadFile(path)
			if err != nil {
				t.Fatalf("%v (go test ./internal/cli -run TestMonitorFoldMatches -update writes it)", err)
			}
			var want foldExpected
			if err := json.Unmarshal(raw, &want); err != nil {
				t.Fatal(err)
			}
			gotJSON, _ := json.Marshal(got)
			wantJSON, _ := json.Marshal(want)
			if string(gotJSON) != string(wantJSON) {
				t.Errorf("ley monitor's fold of %s:\n got %s\nwant %s", name, gotJSON, wantJSON)
			}
		})
	}
}
