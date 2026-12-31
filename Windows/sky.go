package main

import (
	"context"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// One physical cable per host. Revoking and immediately granting again must
// never revive a press made under the previous permission.
type skyGate struct {
	pilot      pilotGate
	open       func(bool) (skyOutput, byte)
	generation atomic.Uint64
	lease      sync.Mutex
}

func (g *skyGate) enabled() bool { return g.generation.Load()&1 != 0 }
func (g *skyGate) set(on bool) {
	for {
		old := g.generation.Load()
		if (old&1 != 0) == on || g.generation.CompareAndSwap(old, old+1) {
			return
		}
	}
}

type skyOutput interface {
	write([]byte) bool
	alive() bool
	close()
}
type skyChannel interface {
	ReadMic(int) ([]byte, error)
	SendMic([]byte) error
}
type skyReceiver struct {
	gate       *skyGate
	watching   func() bool
	open       func(bool) (skyOutput, byte)
	output     skyOutput
	generation uint64
	token      [16]byte
	last       time.Time
	count      int
}

func (r *skyReceiver) stop() {
	if r.output != nil {
		r.output.close()
		r.output = nil
		r.gate.lease.Unlock()
	}
}
func (r *skyReceiver) valid() bool {
	return r.generation&1 != 0 && r.gate.generation.Load() == r.generation && r.watching()
}
func (r *skyReceiver) packet(b []byte, now time.Time) []byte {
	if r.output != nil && (!r.valid() || now.Sub(r.last) > 650*time.Millisecond || !r.output.alive()) {
		r.stop()
	}
	if len(b) != 17 && len(b) != 657 {
		return nil
	}
	id := [16]byte(b[1:17])
	reply := func(code byte) []byte { return append([]byte{code}, id[:]...) }
	if len(b) == 17 && (b[0] == 1 || b[0] == 10) {
		r.stop()
		r.generation = r.gate.generation.Load()
		if !r.valid() || !r.gate.lease.TryLock() {
			return reply(4)
		}
		prepare := b[0] == 10
		out, fail := r.open(prepare)
		if out == nil {
			r.gate.lease.Unlock()
			return reply(fail)
		}
		r.output = out
		if !r.valid() {
			r.stop()
			return reply(4)
		}
		if prepare {
			r.stop()
			return reply(11)
		}
		r.token = id
		r.count = 0
		r.last = now
		return reply(2)
	}
	if r.output == nil || id != r.token {
		return nil
	}
	if len(b) == 17 && (b[0] == 3 || b[0] == 12) {
		r.stop()
		return nil
	}
	if len(b) != 657 || b[0] != 8 {
		return nil
	}
	if !r.output.write(b[17:]) {
		r.stop()
		return reply(5)
	}
	r.last = now
	r.count++
	if r.count%8 == 1 {
		return reply(9)
	}
	return nil
}
func receiveSky(ctx context.Context, p skyChannel, g *skyGate, watching func() bool, sources ...func() string) {
	r := skyReceiver{gate: g, open: g.open, watching: func() bool { return ctx.Err() == nil && watching() }}
	defer r.stop()
	var pilot pilotSession
	pilot.ctx = ctx
	pilot.gate = g
	pilot.watching = r.watching
	if len(sources) > 0 {
		pilot.source = sources[0]
	}
	defer pilot.close()
	for ctx.Err() == nil {
		b, err := p.ReadMic(100)
		if err != nil || ctx.Err() != nil {
			return
		}
		now := time.Now()
		pilot.tick(now)
		if l := pilot.live; l != nil {
			select {
			case msg := <-l.notes:
				if p.SendMic(msg) != nil || msg[0] == 45 {
					pilot.close()
				}
			default:
				if l.ctx.Err() != nil {
					pilot.close()
				}
			}
		}
		if len(b) > 0 && (b[0] >= 20 || b[0] == 3 && pilot.active) {
			if reply := pilot.receive(b, now); reply != nil && p.SendMic(reply) != nil && reply[0] == 2 {
				pilot.close()
			}
			continue
		}
		if reply := r.packet(b, now); reply != nil && p.SendMic(reply) != nil {
			r.stop()
		}
	}
}

// WinMM truncates endpoint names at 31 UTF-16 code units.
func isSkyCable(name string) bool {
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(name)), "cable input (vb-audio virtual c")
}

type skyWindows struct{ chat, sky uintptr }

func skyPanelTitle(title string) bool {
	switch strings.ToLower(strings.TrimSpace(title)) {
	case "skydive", "skydive - chatgpt", "chatgpt - skydive", "skydive — chatgpt", "chatgpt — skydive", "skydive | chatgpt", "chatgpt | skydive":
		return true
	}
	return false
}

// A preflight confirms the audio path, not ChatGPT's internal mode. Embedded
// panels can be listening even when the sidebar is hidden or inaccessible.
func skyOwner(prepare bool, scan func() skyWindows, launch func(uintptr)) uintptr {
	apps := scan()
	if prepare && apps.sky == 0 && apps.chat != 0 {
		launch(apps.chat)
		apps = scan() // Opening a panel can replace the original HWND.
	}
	if apps.sky != 0 {
		return apps.sky
	}
	return apps.chat
}
