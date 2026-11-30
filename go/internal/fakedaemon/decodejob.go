// SPDX-License-Identifier: Apache-2.0

package fakedaemon

import (
	"context"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
	"github.com/reflexive-labs/leysdr/go/pkg/leyline"
	"github.com/reflexive-labs/leysdr/go/pkg/units"
)

// startDecode is Jobs.StartJob(decode) in the fake: look the decoder up, take a capture and a
// channel the way SessionCaptureAllocator does, and run a goroutine that emits records. The
// allocation failures the daemon answers synchronously (an unknown decoder, a missing key, a
// radio somebody else is using) are answered synchronously here too, so a client exercises the
// same paths. A source_uri reads a recording instead of a radio (speechjob.go).
func (d *Daemon) startDecode(ctx context.Context, cfg *leylinev1.DecodeConfig) (*leylinev1.Job, error) {
	man := d.decoderByName(cfg.GetDecoder())
	if man == nil {
		return nil, fail(ctx, errorf(leyline.CodeDecoderNotFound, cfg.GetDecoder(),
			"no decoder called "+quoted(cfg.GetDecoder())+" is installed"))
	}
	if err := d.credentialFor(man); err != nil {
		return nil, fail(ctx, err)
	}
	if cfg.GetSourceUri() != "" {
		return d.startSourceDecode(ctx, cfg, man)
	}
	hz := cfg.GetFrequencyHz()
	if hz == 0 && len(man.GetRecipe().GetFrequenciesHz()) > 0 {
		hz = man.GetRecipe().GetFrequenciesHz()[0]
	}
	// A borrowed channel (DecodeConfig.channel_id) is heard where it is, as the daemon borrows it.
	var borrowed *leylinev1.Channel
	if id := cfg.GetChannelId(); id != "" {
		d.mu.Lock()
		borrowed = d.channels[id]
		if borrowed != nil {
			if c := d.captures[borrowed.CaptureId]; c != nil {
				hz = uint64(int64(c.CenterHz) + borrowed.OffsetHz)
			}
		}
		d.mu.Unlock()
		if borrowed == nil {
			return nil, fail(ctx, errorf(leyline.CodeChannelNotFound, id, "no channel called "+quoted(id)))
		}
	}
	if hz == 0 {
		return nil, fail(ctx, errorf(leyline.CodeInvalidArgument, cfg.GetDecoder(),
			cfg.GetDecoder()+" names no frequency of its own; say which with --freq"))
	}
	bw := man.GetRecipe().GetBandwidthHz()
	mode := man.GetRecipe().GetMode()
	if m := cfg.GetMode(); m != leylinev1.DemodMode_DEMOD_MODE_UNSPECIFIED && m != mode {
		// The mode the request asks for, at its default bandwidth.
		mode, bw = m, 0
	}
	ci := clientFrom(ctx)
	d.touchUnary(ci)

	d.mu.Lock()
	var lease channelLease
	var gainNote string
	var gainErr *leyline.Error
	if borrowed != nil {
		lease = channelLease{channelID: borrowed.ChannelId, captureID: borrowed.CaptureId}
		mode = borrowed.Mode
	} else {
		var err *leyline.Error
		lease, err = d.leaseChannelLocked(ci, cfg, hz, bw, mode)
		if err != nil {
			d.mu.Unlock()
			return nil, fail(ctx, err)
		}
		gainNote, gainErr = d.decodeGainLocked(cfg, man.GetRecipe(), lease)
	}
	job := &leylinev1.Job{
		JobId:        newID("job_"),
		State:        leylinev1.JobState_RUNNING,
		CreatedAtNs:  time.Now().UnixNano(),
		CreatedBy:    ci,
		Config:       &leylinev1.Job_Decode{Decode: proto.Clone(cfg).(*leylinev1.DecodeConfig)},
		StatusDetail: fmt.Sprintf("decoding %s on %s%s", man.GetName(), units.FormatFrequency(hz), gainNote),
	}
	if cfg.GetKeep() {
		job.ResultUris = []string{"ley://records/" + job.JobId}
	}
	d.noteJobMoveLocked(lease, job.JobId, "decode")
	fj := &fakeJob{
		proto: job, owner: ci.GetClientId(), protocol: man.GetName(), hz: hz, keep: cfg.GetKeep(),
		channelID: lease.channelID, captureID: lease.captureID,
		gainNote: gainNote, borrowed: borrowed != nil,
	}
	d.jobs[job.JobId] = fj
	d.jobOrder = append(d.jobOrder, job.JobId)
	d.trimJobsLocked()
	if cfg.GetKeep() {
		d.storeFor(fj)
	}
	if man.GetInput().GetMode() == leylinev1.InputMode_SEGMENTED {
		// A speech job on a radio records its overs as a gated recording under its own id, as the
		// daemon's LiveClips does, so its records name a clip `ley recordings` lists.
		if err := d.openClipsLocked(fj, hz, mode); err != nil {
			delete(d.jobs, job.JobId)
			d.jobOrder = d.jobOrder[:len(d.jobOrder)-1]
			d.mu.Unlock()
			return nil, fail(ctx, errorf(leyline.CodeInternal, "", err.Error()))
		}
	}
	d.emit(byDaemon(), job)
	reply := proto.Clone(job).(*leylinev1.Job)
	spawned := d.withSpeechModel(man)
	d.mu.Unlock()

	if gainErr != nil {
		// The daemon answers with the running job and fails it once the allocation returns.
		go d.declineDecode(job.JobId, gainErr)
		return reply, nil
	}
	if d.opts.DeclineDecode != nil {
		if why := d.opts.DeclineDecode(cfg); why != nil {
			go d.declineDecode(job.JobId, why)
			return reply, nil
		}
	}
	go d.runDecode(job.JobId, spawned)
	return reply, nil
}

// declineDelay is how long after StartJob answers the fake declines a job Options.DeclineDecode
// refused: long enough that the client has the job, as the daemon's allocator runs after the reply.
const declineDelay = 100 * time.Millisecond

// declineDecode ends a job Options.DeclineDecode refused, FAILED with the reason; one cancelled
// first ends as a cancelled decode does.
func (d *Daemon) declineDecode(jobID string, why *leyline.Error) {
	time.Sleep(declineDelay)
	d.mu.Lock()
	j := d.jobs[jobID]
	if j != nil && j.cancelled {
		d.mu.Unlock()
		d.finishDecode(jobID)
		return
	}
	defer d.mu.Unlock()
	if j != nil && j.proto.GetState() == leylinev1.JobState_RUNNING {
		d.failDecodeLocked(j, &leylinev1.ErrorDetail{Code: why.Code, Message: why.Message, Target: why.Target})
	}
}

// decodeGainLocked is the daemon's decode gain (decode.proto, DecodeConfig.gains): the config's
// gains when it sends any, else the recipe's GAIN_FIXED level on the first stage, set only on a
// capture the lease created. A capture the job shares keeps its owner's gain, and the job's
// detail gets "; gain left at the radio's N dB". A refusal of a gain the config sent fails the
// job; a recipe's is skipped on a radio with no gain stage. Caller holds the lock.
func (d *Daemon) decodeGainLocked(cfg *leylinev1.DecodeConfig, recipe *leylinev1.DecoderRecipe,
	lease channelLease,
) (note string, failure *leyline.Error) {
	writes := cfg.GetGains()
	if len(writes) == 0 && cfg.GetGain() != nil {
		writes = []*leylinev1.GainWrite{cfg.GetGain()}
	}
	sent := len(writes) > 0
	if !sent && recipe.GetGain() == leylinev1.GainPolicy_GAIN_FIXED {
		writes = []*leylinev1.GainWrite{{Value: &leylinev1.GainWrite_Db{Db: recipe.GetGainDb()}}}
	}
	c := d.captures[lease.captureID]
	if len(writes) == 0 || c == nil {
		return "", nil
	}
	dev := d.devices[c.GetDeviceId()]
	if !lease.created {
		if len(c.Gains) == 0 {
			return "", nil
		}
		var levels []string
		for _, g := range c.Gains {
			level := "auto"
			if !g.GetAuto() {
				level = strconv.FormatFloat(g.GetDb(), 'f', -1, 64) + " dB"
			}
			if len(c.Gains) > 1 {
				level = g.GetElement() + " " + level
			}
			levels = append(levels, level)
		}
		return "; gain left at the radio's " + strings.Join(levels, ", "), nil
	}
	if !sent && len(dev.GetGainElements()) == 0 {
		return "", nil
	}
	defer d.emit(byDaemon(), c.Capture)
	for _, w := range writes {
		if err := d.applyGainLocked(c, dev, w, lease.captureID); err != nil {
			if sent {
				return "", errorf(err.Code, err.Target, "the gain asked for could not be set: "+err.Message)
			}
			return "; the recipe's gain could not be set: " + err.Message, nil
		}
	}
	return "", nil
}

func quoted(s string) string { return "\"" + s + "\"" }

// credentialFor refuses a decoder whose manifest names a provider with no key set, or with a key
// the provider has refused, as the daemon refuses it before any radio is touched.
func (d *Daemon) credentialFor(man *leylinev1.DecoderManifest) *leyline.Error {
	provider := man.GetCredentialProvider()
	if provider == "" {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	cred := d.ai.credentials[provider]
	if cred == nil {
		return credentialMissing(provider)
	}
	if check := cred.GetLastCheck(); check.GetOutcome() == leylinev1.CredentialCheck_REJECTED {
		return errorf(leyline.CodeCredentialRejected, provider,
			fmt.Sprintf("%s refused the key: %s; replace it with ley ai add %s", provider, check.GetMessage(), provider))
	}
	return nil
}

// pluralRecords is "1 record" or "N records".
func pluralRecords(n uint64) string {
	if n == 1 {
		return "1 record"
	}
	return fmt.Sprintf("%d records", n)
}

// channelLease is what the allocator hands a decode job: the channel it owns, the capture under
// it, and whether the capture is the job's to destroy when it ends.
type channelLease struct {
	channelID, captureID, deviceID string
	created                        bool
	// retuned is a capture moved for the job: the caller names the job as the mover.
	retuned bool
}

// leaseChannelLocked is the allocator's order from docs/design/decoders.md, "Decisions": a
// capture that already covers the frequency, else a radio with no capture, else a capture
// nobody is using, else declined naming who has it. Caller holds the lock.
func (d *Daemon) leaseChannelLocked(ci *leylinev1.ClientInfo, cfg *leylinev1.DecodeConfig,
	hz uint64, bw uint32, mode leylinev1.DemodMode,
) (channelLease, *leyline.Error) {
	var lease channelLease
	for _, c := range d.captures {
		if cfg.GetDeviceId() != "" && c.DeviceId != cfg.GetDeviceId() {
			continue
		}
		if !captureCovers(c, hz, bw) {
			continue
		}
		if !cfg.GetTakeOver() {
			if why := d.busyReason(c.DeviceId); why != "" {
				return lease, errorf(leyline.CodeDeviceBusy, c.DeviceId, why)
			}
		}
		lease.captureID, lease.deviceID = c.CaptureId, c.DeviceId
		break
	}
	if lease.captureID == "" {
		dev := d.scanDevice(cfg.GetDeviceId(), &leylinev1.FrequencyRange{MinHz: hz, MaxHz: hz + 1})
		if dev == nil {
			return lease, errorf(leyline.CodeNoDevice, cfg.GetDeviceId(),
				"no radio here can tune "+units.FormatFrequency(hz))
		}
		if !cfg.GetTakeOver() {
			if why := d.busyReason(dev.DeviceId); why != "" {
				return lease, errorf(leyline.CodeDeviceBusy, dev.DeviceId, why)
			}
		}
		if existing := d.deviceCaptureLocked(dev.DeviceId); existing != nil && cfg.GetTakeOver() && d.sweeping != dev.DeviceId {
			// Taken over: the radio's capture is retuned for the job, as the plan said
			// (planChannelLocked), and every channel it no longer covers is displaced.
			d.retuneForJobLocked(existing, dev, hz)
			lease.captureID, lease.deviceID, lease.retuned = existing.CaptureId, dev.DeviceId, true
		} else {
			c, err := d.createJobCaptureLocked(dev, hz)
			if err != nil {
				return lease, err
			}
			lease.captureID, lease.deviceID, lease.created = c.CaptureId, dev.DeviceId, true
		}
	}
	c := d.captures[lease.captureID]
	owner := &leylinev1.ClientInfo{ClientId: ci.GetClientId(), Kind: "job", Label: "decode"}
	ch := &leylinev1.Channel{
		ChannelId:        newID("chan_"),
		CaptureId:        c.CaptureId,
		OffsetHz:         int64(hz) - int64(c.CenterHz),
		BandwidthHz:      bw,
		Mode:             mode,
		SquelchDb:        noSquelch,
		Agc:              leylinev1.GainMode_AUTO,
		State:            leylinev1.ChannelState_CHANNEL_ACTIVE,
		SubaudibleDetect: false,
		Persistent:       true,
		RequiredHz:       hz,
		Owner:            owner,
	}
	d.channels[ch.ChannelId] = ch
	d.emit(owner, ch)
	lease.channelID = ch.ChannelId
	return lease, nil
}

// retuneForJobLocked moves a capture a job took over to the centre createJobCaptureLocked would
// give it. Its channels keep their frequencies, as the daemon's do, so the ones it no longer
// covers go OUT_OF_CAPTURE. Caller holds the lock.
func (d *Daemon) retuneForJobLocked(c *capture, dev *leylinev1.DeviceDescriptor, hz uint64) {
	centre := hz - c.SampleRate/8
	if !inRange(dev, centre) {
		centre = hz
	}
	for _, ch := range d.channels {
		if ch.CaptureId == c.CaptureId {
			ch.OffsetHz += int64(c.CenterHz) - int64(centre)
		}
	}
	c.CenterHz = centre
	c.TuningGeneration++
	by := byDaemon()
	d.recheckChannelsLocked(by, c)
	d.emit(by, c.Capture)
}

// noteJobMoveLocked names the job as the mover of a capture its lease retuned. Caller holds the
// lock.
func (d *Daemon) noteJobMoveLocked(lease channelLease, jobID, label string) {
	if c := d.captures[lease.captureID]; c != nil && lease.retuned {
		c.movedBy = &leylinev1.ClientInfo{ClientId: jobID, Kind: "job", Label: label}
	}
}

// createJobCaptureLocked makes the capture a decode job needs, centred so the channel sits clear
// of the tuner's own DC spike and inside the flat part of the passband (the allocator's
// frequency - Fs/8).
func (d *Daemon) createJobCaptureLocked(dev *leylinev1.DeviceDescriptor, hz uint64) (*capture, *leyline.Error) {
	rate := RTLSDRDefaultRate
	if dev.Driver == "file" && len(dev.SampleRates) > 0 {
		rate = dev.SampleRates[0]
	}
	centre := hz - rate/8
	if !inRange(dev, centre) {
		centre = hz
	}
	if !inRange(dev, centre) {
		return nil, errorf(leyline.CodeFreqOutOfRange, dev.DeviceId,
			units.FormatFrequency(hz)+" is outside this radio's tuning range")
	}
	now := time.Now()
	by := &leylinev1.ClientInfo{ClientId: "daemon", Kind: "job", Label: "decode"}
	c := &capture{startedAt: now, manualGain: map[string]float64{}, heldByClaims: true, Capture: &leylinev1.Capture{
		CaptureId:  newID("cap_"),
		DeviceId:   dev.DeviceId,
		CenterHz:   centre,
		SampleRate: rate,
		State:      leylinev1.CaptureState_CAPTURE_ACTIVE,
		Activity:   &leylinev1.CaptureActivity{},
		CreatedBy:  by,
	}}
	c.Anchor = &leylinev1.CaptureAnchor{CaptureId: c.CaptureId, HostTimeNs: now.UnixNano(), SampleRate: rate}
	c.file = d.files[dev.DeviceId]
	for _, el := range dev.GainElements {
		c.Gains = append(c.Gains, &leylinev1.GainState{Element: el.Name, Auto: el.SupportsAuto, Db: units.SnapGain(el, el.MaxDb/2)})
	}
	d.captures[c.CaptureId] = c
	dev.State = leylinev1.DeviceState_IN_USE
	d.emit(by, dev)
	d.emit(by, c.Capture)
	d.emit(by, c.Anchor)
	return c, nil
}

// captureCovers reports whether a channel of this width fits inside the capture at hz, the
// allocator's test: |offset| + bw/2 <= Fs/2, and not a capture a sweep is walking.
func captureCovers(c *capture, hz uint64, bw uint32) bool {
	offset := float64(int64(hz) - int64(c.CenterHz))
	if offset < 0 {
		offset = -offset
	}
	return offset+float64(bw)/2 <= float64(c.SampleRate)/2
}

// noSquelch is the channel's squelch: a decoder wants every sample, so nothing is muted.
var noSquelch = math.NaN()

// fakeStations is the traffic a fake decode job emits: three invented stations, one of each of
// the record forms a client has to render. The callsigns are in the LEYTST- block, which no real
// amateur licence issues, so a record from the fake can never be mistaken for one off the air.
var fakeStations = []func(now uint64) *leylinev1.DecodeRecord{
	func(uint64) *leylinev1.DecodeRecord {
		return &leylinev1.DecodeRecord{
			DeviceId: "LEYTST-1", Kind: "position",
			Position: &leylinev1.Position{Latitude: 37.76, Longitude: -122.42},
			Fields: map[string]*leylinev1.FieldValue{
				"symbol":  textField("/>"),
				"comment": textField("fake station, no radio involved"),
				"path":    textField("WIDE1-1"),
				// A delimited FIPS county list, so `ley watch --county` has something to match: it
				// is the field a SAME alert will populate, carried here on the one fake station
				// that has a position so the predicate machinery is proven before SAME lands.
				"fips": textField("06001,06013"),
			},
			Raw: []byte("LEYTST-1>APRS,WIDE1-1:!3745.60N/12225.20W>fake"),
		}
	},
	func(n uint64) *leylinev1.DecodeRecord {
		return &leylinev1.DecodeRecord{
			DeviceId: "LEYTST-2", Kind: "weather",
			Fields: map[string]*leylinev1.FieldValue{
				"temp_c":       numberField(21 + float64(n%3)),
				"wind_kmh":     numberField(12),
				"wind_dir_deg": numberField(270),
				"humidity_pct": numberField(64),
			},
			Raw: []byte("LEYTST-2>APRS:_c270s007g011t070h64"),
		}
	},
	func(uint64) *leylinev1.DecodeRecord {
		return &leylinev1.DecodeRecord{
			DeviceId: "LEYTST-3", Kind: "status",
			Fields: map[string]*leylinev1.FieldValue{"text": textField("fake daemon, monitoring nothing")},
			Raw:    []byte("LEYTST-3>APRS:>fake daemon, monitoring nothing"),
		}
	},
}

func textField(s string) *leylinev1.FieldValue {
	return &leylinev1.FieldValue{Value: &leylinev1.FieldValue_Text{Text: s}}
}

func numberField(v float64) *leylinev1.FieldValue {
	return &leylinev1.FieldValue{Value: &leylinev1.FieldValue_Number{Number: v}}
}

// runDecode emits a record every RecordInterval until the job is cancelled, stamping each one the
// way the daemon does: record id, job, seq, channel, and the levels the channel's meter read.
func (d *Daemon) runDecode(jobID string, man *leylinev1.DecoderManifest) {
	began := time.Now()
	var clipEndMs int64
	for n := uint64(0); ; n++ {
		time.Sleep(RecordInterval)
		if d.jobCancelled(jobID) {
			d.finishDecode(jobID)
			return
		}
		d.mu.Lock()
		if d.stopped {
			d.mu.Unlock()
			return
		}
		j := d.jobs[jobID]
		if j == nil || j.proto.State != leylinev1.JobState_RUNNING {
			d.mu.Unlock()
			continue
		}
		rec := fakeStations[n%uint64(len(fakeStations))](n)
		if man.GetInput().GetMode() == leylinev1.InputMode_SEGMENTED {
			// A speech decoder on a radio hears overs, not stations. Each over is a part of the
			// job's clips with one opening in it, so its record names that part and over 1.
			nowMs := time.Since(began).Milliseconds()
			fromMs := max(clipEndMs, nowMs-int64(fakeOverSeconds*1000))
			rec = d.speechRecord(man, jobID, speechSegment{audioSecs: float64(nowMs-fromMs) / 1000}, n+1)
			rec.ClipUri, rec.Over = "", 0
			if r := j.record; r != nil {
				parts := len(r.manifest.Parts)
				r.closePart(fromMs, nowMs, false)
				if len(r.manifest.Parts) > parts {
					rec.ClipUri, rec.Over = leyline.RecordingPartURI(jobID, len(r.manifest.Parts)), 1
				}
			}
			clipEndMs = nowMs
			rec.Usage.JobId = jobID
		}
		rec.Protocol = man.GetName()
		rec.RecordId = newID("rec_")
		rec.JobId = jobID
		rec.ChannelId = j.channelID
		rec.RssiDbfs, rec.SnrDb = fakeRecordRssiDbfs, fakeRecordSnrDb
		rec.Time = &leylinev1.SampleTime{CaptureId: j.captureID}
		if c := d.captures[j.captureID]; c != nil {
			rec.Time.SampleIndex = c.sampleIndex(time.Now())
		}
		// The predicate is a daemon-side filter before delivery: a record that fails it never
		// reaches a subscriber, the store or the notifier, and never takes a seq, so seq stays
		// contiguous over the records that were delivered (docs/design/decoders.md).
		pred := j.proto.GetDecode().GetPredicate()
		if !matchPredicate(pred, rec) {
			d.mu.Unlock()
			continue
		}
		j.seq++
		rec.Seq = j.seq
		d.publishRecord(j, rec)
		if rec.GetUsage() != nil {
			d.emit(byDaemon(), d.foldUsage(rec.GetUsage()))
		}
		// The liveness the daemon carries in status_detail: the count and the age of the
		// last record. The detail moves on every record; the Job event that carries it goes out
		// for the first record and then every fifth, the daemon's timer at this record rate.
		j.proto.StatusDetail = fmt.Sprintf("decoding %s on %s: %s, last just now%s", man.GetName(),
			units.FormatFrequency(j.hz), pluralRecords(j.seq), j.gainNote)
		if j.seq == 1 || j.seq%5 == 0 {
			d.emit(byDaemon(), proto.Clone(j.proto).(*leylinev1.Job))
		}
		notify := j.proto.GetDecode().GetNotify()
		d.mu.Unlock()
		if notify != nil {
			go d.fireNotify(notify, rec)
		}
	}
}

// fakeOverSeconds is how long each over a live fake speech job hears is.
const fakeOverSeconds = 3.0

// The levels the fake channel's meter reads. A plugin never measures these: the daemon stamps
// them from the channel it decoded on (docs/design/decoders.md, "Decisions").
const (
	fakeRecordRssiDbfs = -25.0
	fakeRecordSnrDb    = 20.0
)

// failDecodeLocked ends a running decode job FAILED with the reason: the radio goes back as
// finishDecode hands it back, and the terminal event goes out last. Caller holds the lock.
func (d *Daemon) failDecodeLocked(j *fakeJob, why *leylinev1.ErrorDetail) {
	by := &leylinev1.ClientInfo{ClientId: "daemon", Kind: "job", Label: "decode"}
	if j.borrowed {
		j.channelID, j.captureID = "", ""
	}
	if j.channelID != "" {
		d.destroyChannelLocked(j.channelID, by)
		j.channelID = ""
	}
	if j.captureID != "" {
		d.releaseJobCaptureLocked(j.captureID, by)
	}
	d.endClipsLocked(j, "error")
	j.proto.State = leylinev1.JobState_FAILED
	j.proto.StatusDetail = why.GetMessage()
	j.proto.Error = why
	d.emit(byDaemon(), proto.Clone(j.proto).(*leylinev1.Job))
}

// finishDecode ends a decode job: the channel goes, the capture goes with it when the job made
// it, and the terminal Job event goes out last, so a client that sees the job end finds the
// radio already released.
func (d *Daemon) finishDecode(jobID string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	j := d.jobs[jobID]
	if j == nil {
		return
	}
	by := &leylinev1.ClientInfo{ClientId: "daemon", Kind: "job", Label: "decode"}
	if j.borrowed {
		j.channelID, j.captureID = "", ""
	}
	if j.channelID != "" {
		d.destroyChannelLocked(j.channelID, by)
		j.channelID = ""
	}
	if j.captureID != "" {
		d.releaseJobCaptureLocked(j.captureID, by)
	}
	if j.proto.State != leylinev1.JobState_RUNNING {
		return
	}
	d.endClipsLocked(j, "cancelled")
	j.proto.State = leylinev1.JobState_CANCELLED
	j.proto.StatusDetail = fmt.Sprintf("stopped after %d records", j.seq)
	d.emit(byDaemon(), j.proto)
	d.trimJobsLocked()
}
