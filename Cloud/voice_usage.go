package main

import (
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"
)

const voiceTable = "voice-usage-v1"

var voiceID = regexp.MustCompile("^[a-fA-F0-9]{32}$")
var voiceZone = time.FixedZone("CST", 8*3600)

type voiceEvent struct {
	Mode, Stage, ID string
	Ms              int
}
type voiceTotals struct{ Open, Ready, Press, Heard, Submit, Done, Failed, Input, AckMS, AckN, DoneMS, DoneN int64 }
type voiceTurn struct {
	ID, Day string
	Seen    uint16
}
type voiceUser struct {
	Total           voiceTotals
	Days            map[string]voiceTotals
	Recent          []voiceTurn
	First, FirstUse string
	Returned        bool
}

const (
	vOpen uint16 = 1 << iota
	vReady
	vPress
	vHeard
	vSubmit
	vDone
	vFailed
	vInput
	vAckSample
)

var voiceStages = map[string]uint16{"open": vOpen, "ready": vReady, "press": vPress, "heard": vHeard, "submit": vSubmit, "done": vDone, "failed": vFailed, "input": vInput}

func (e voiceEvent) valid() bool {
	stage := voiceStages[e.Stage]
	return voiceID.MatchString(e.ID) && stage != 0 && e.Ms >= 0 && e.Ms <= 600000 && (e.Mode == "pilot" || e.Mode == "skydive" && stage <= vHeard)
}
func (g *gateway) voiceUsage(w http.ResponseWriter, r *http.Request) {
	u := g.principal(r)
	if u == "" || deviceScope(r) != "" {
		w.WriteHeader(401)
		return
	}
	var e voiceEvent
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512))
	d.DisallowUnknownFields()
	if d.Decode(&e) != nil || d.Decode(new(any)) != io.EOF || !e.valid() {
		w.WriteHeader(400)
		return
	}
	if !g.publicBudget(r, "voice-usage/"+u, 360, time.Minute) {
		w.WriteHeader(429)
		return
	}
	err := g.biz.db.Update(func(t *bolt.Tx) error {
		if _, err := g.user(u); err != nil {
			return nil
		}
		var profile voiceUser
		k := u + "/" + e.Mode
		if err := load(t, voiceTable, k, &profile); err != nil {
			return err
		}
		if !profile.add(e, time.Now()) {
			return nil
		}
		return save(t, voiceTable, k, profile)
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	respond(w, map[string]bool{"ok": true})
}

// Clients send only a random per-action ID. Merge out-of-order reports and
// repeated terminal replies without retaining a history of individual actions.
func (p *voiceUser) add(e voiceEvent, now time.Time) bool {
	today := now.In(voiceZone)
	day := today.Format(time.DateOnly)
	cutoff := today.AddDate(0, 0, -29).Format(time.DateOnly)
	if p.Days == nil {
		p.Days = map[string]voiceTotals{}
		p.First = day
	}
	for k := range p.Days {
		if k < cutoff {
			delete(p.Days, k)
		}
	}
	id := strings.ToLower(e.ID)
	var turn *voiceTurn
	for i := range p.Recent {
		if p.Recent[i].ID == id {
			turn = &p.Recent[i]
			break
		}
	}
	if turn == nil {
		if len(p.Recent) >= 64 {
			p.Recent = p.Recent[1:]
		}
		p.Recent = append(p.Recent, voiceTurn{ID: id, Day: day})
		turn = &p.Recent[len(p.Recent)-1]
	}
	if turn.Day < cutoff {
		return false
	}
	s := voiceStages[e.Stage]
	// A late audio acknowledgement can still supply the latency after submit.
	ack := s == vHeard && e.Ms > 0 && turn.Seen&vAckSample == 0
	if (turn.Seen&s != 0 && !ack) || (s >= vDone && turn.Seen&(vDone|vFailed|vInput) != 0) {
		return false
	}
	if s >= vDone {
		s |= vSubmit
	}
	if s >= vSubmit {
		s |= vHeard
	}
	if s >= vHeard {
		s |= vPress
	}
	if s == vReady {
		s |= vOpen
	}
	if ack {
		s |= vAckSample
	}
	fresh := s &^ turn.Seen
	turn.Seen |= s
	if fresh&vHeard != 0 {
		if p.FirstUse == "" {
			p.FirstUse = turn.Day
		} else if p.FirstUse != turn.Day {
			p.Returned = true
		}
	}
	row := p.Days[turn.Day]
	for _, v := range []*voiceTotals{&row, &p.Total} {
		if fresh&vOpen != 0 {
			v.Open++
		}
		if fresh&vReady != 0 {
			v.Ready++
		}
		if fresh&vPress != 0 {
			v.Press++
		}
		if fresh&vHeard != 0 {
			v.Heard++
		}
		if fresh&vSubmit != 0 {
			v.Submit++
		}
		if fresh&vDone != 0 {
			v.Done++
		}
		if fresh&vFailed != 0 {
			v.Failed++
		}
		if fresh&vInput != 0 {
			v.Input++
		}
		if ack {
			v.AckMS += int64(e.Ms)
			v.AckN++
		}
		if e.Stage == "done" && e.Ms > 0 {
			v.DoneMS += int64(e.Ms)
			v.DoneN++
		}
	}
	p.Days[turn.Day] = row
	return true
}

type voiceDay struct {
	Day   string
	Users int
	Heard int64
}
type voiceSummary struct {
	voiceTotals
	Since                                                                              string
	OpenUsers, ReadyUsers, PressUsers, Users, DoneUsers, Returned, Free, Pro, Lifetime int
	Days                                                                               []voiceDay
}

func (s *voiceSummary) merge(p voiceUser, c customer, now time.Time) {
	if s.Since == "" || p.First < s.Since {
		s.Since = p.First
	}
	a := p.Total
	s.Open += a.Open
	s.Ready += a.Ready
	s.Press += a.Press
	s.Heard += a.Heard
	s.Submit += a.Submit
	s.Done += a.Done
	s.Failed += a.Failed
	s.Input += a.Input
	s.AckMS += a.AckMS
	s.AckN += a.AckN
	s.DoneMS += a.DoneMS
	s.DoneN += a.DoneN
	if a.Open+a.Ready+a.Press > 0 {
		s.OpenUsers++
	}
	if a.Ready+a.Heard > 0 {
		s.ReadyUsers++
	}
	if a.Press > 0 {
		s.PressUsers++
	}
	if a.Done > 0 {
		s.DoneUsers++
	}
	if a.Heard == 0 {
		return
	}
	s.Users++
	if p.Returned {
		s.Returned++
	}
	switch {
	case c.Disabled || c.BenefitsPaused || c.expiry() <= now.Unix():
		s.Free++
	case c.permanent():
		s.Lifetime++
	default:
		s.Pro++
	}
	for i, d := range s.Days {
		if n := p.Days[d.Day].Heard; n > 0 {
			s.Days[i].Users++
			s.Days[i].Heard += n
		}
	}
}
func (g *gateway) voiceReport(w http.ResponseWriter, r *http.Request) {
	now := time.Now().In(voiceZone)
	out := map[string]*voiceSummary{"pilot": {}, "skydive": {}}
	for _, s := range out {
		for i := 29; i >= 0; i-- {
			s.Days = append(s.Days, voiceDay{Day: now.AddDate(0, 0, -i).Format(time.DateOnly)})
		}
	}
	err := g.biz.db.View(func(t *bolt.Tx) error {
		return bucket(t, voiceTable).ForEach(func(k, b []byte) error {
			user, mode, ok := strings.Cut(string(k), "/")
			if !ok || out[mode] == nil {
				return nil
			}
			var p voiceUser
			if err := json.Unmarshal(b, &p); err != nil {
				return err
			}
			c, err := person(t, user)
			if err != nil {
				return err
			}
			out[mode].merge(p, c, now)
			return nil
		})
	})
	if err != nil {
		w.WriteHeader(500)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, map[string]any{"modes": out, "speech": readSpeechUsage()})
}
