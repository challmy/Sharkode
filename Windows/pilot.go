package main

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"net/url"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

// Authorizations are never persisted. Every reconfiguration revokes the previous lease.
type pilotConfig struct {
	Endpoint, Model, Key string
	Vision, OCR          bool
	Protocol             string
}

func (c pilotConfig) valid() bool {
	if c.Protocol != "" {
		_, e := c.liveRequest()
		return e == nil && c.Vision
	}
	u, e := url.Parse(c.Endpoint)
	return e == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil && u.RawQuery == "" && u.Fragment == "" && strings.HasSuffix(u.Path, "/chat/completions") && c.Model != "" && c.Key != "" && !strings.ContainsAny(c.Key, " \t\n\r")
}

type pilotPermission struct {
	last   atomic.Pointer[string]
	config pilotConfig
	token  string
	ctx    context.Context
	cancel context.CancelFunc
}
type pilotGate struct {
	current atomic.Pointer[pilotPermission]
	busy    atomic.Bool
}

func (g *pilotGate) disable() {
	if old := g.current.Swap(nil); old != nil {
		old.cancel()
	}
}
func (g *pilotGate) enable(c pilotConfig, token string) {
	ctx, cancel := context.WithCancel(context.Background())
	if old := g.current.Swap(&pilotPermission{config: c, token: token, ctx: ctx, cancel: cancel}); old != nil {
		old.cancel()
	}
}

type pilotReply struct {
	code byte
	msg  string
	goal string
}
type pilotSession struct {
	live              *livePilot
	stream            *pilotStream
	frames            int
	timing            *pilotTiming
	stage             *atomic.Pointer[string]
	progress          chan string
	ctx               context.Context
	gate              *skyGate
	watching          func() bool
	source            func() string
	screen            string
	active, recording bool
	mode, press       [16]byte
	used              map[[16]byte]bool
	permission        *pilotPermission
	last              time.Time
	pcm               []byte
	result            pilotReply
	job               chan pilotReply
	cancel            context.CancelFunc
	memory            []string
	marks             *pilotMarks
	endMarks          context.CancelFunc
	run               func(context.Context, *pilotPermission, string, []byte, []string) pilotReply
}

func (s *pilotSession) close() {
	if !s.active {
		return
	}
	if s.cancel != nil {
		s.cancel()
	}
	s.stream.stop()
	s.stream = nil
	if s.live != nil {
		s.live.cancel()
		s.live = nil
	}
	s.endMarks()
	s.active = false
	s.recording = false
	s.job = nil
	s.pcm = nil
	s.memory = nil
	s.permission = nil
	s.gate.lease.Unlock()
}
func (s *pilotSession) tick(now time.Time) {
	if !s.active {
		return
	}
	if !s.watching() || s.source() == "" || s.source() != s.screen || s.permission.ctx.Err() != nil || now.Sub(s.last) > 5*time.Second || pilotEscape() {
		s.close()
		return
	}
	if s.recording && s.live == nil && now.Sub(s.last) > 2*time.Second {
		s.lost()
	}
	select {
	case r := <-s.job:
		s.cancel()
		s.job = nil
		s.result = r
		stage := "正在转写"
		if s.stage != nil {
			if label := s.stage.Load(); label != nil {
				stage = *label
			}
		}
		s.permission.remember(pilotSummary(r, stage) + s.timing.summary())
		switch r.code {
		case 34:
			s.show("已完成")
		case 36:
			s.show("需要确认 · 请查看手机")
		default:
			s.show(pilotFailureLabel(r.msg, stage))
		}
		if r.goal != "" {
			s.memory = append(s.memory, r.goal+" → "+r.msg)
			if len(s.memory) > 4 {
				s.memory = s.memory[len(s.memory)-4:]
			}
		}
	default:
	}
}

// Drop the failed audio turn while preserving the authorized mode and its
// normal inactivity, permission, display and Escape checks in tick.
func (s *pilotSession) endLive() {
	if s.live == nil {
		return
	}
	s.live.cancel()
	s.live = nil
	s.recording = false
	s.pcm = nil
	s.result = pilotReply{code: 32}
}
func (s *pilotSession) lost() {
	if s.live != nil {
		s.endLive()
		return
	}
	s.stream.stop()
	s.stream = nil
	s.recording = false
	s.pcm = nil
	s.permission.remember("语音不完整，未执行")
	s.show("语音不完整 · 请重说")
	s.result = pilotReply{code: 35, msg: "声音不完整，未执行，请重说。"}
}
func (s *pilotSession) receive(b []byte, now time.Time) []byte {
	if len(b) < 17 {
		return nil
	}
	id := [16]byte(b[1:17])
	ack := func(code byte) []byte { return append([]byte{code}, id[:]...) }
	switch b[0] {
	case 20:
		if len(b) != 17 {
			return nil
		}
		if s.active && s.mode == id {
			if s.permission.config.Protocol != "" {
				return ack(42)
			}
			return ack(21)
		}
		perm := s.gate.pilot.current.Load()
		if perm == nil || !s.watching() || s.source == nil || !isDisplay(s.source()) {
			return ack(25)
		}
		if !perm.config.valid() {
			return ack(26)
		}
		if s.active {
			s.close()
		}
		if !s.gate.lease.TryLock() {
			return ack(27)
		}
		s.permission = perm
		s.active = true
		mc, release := context.WithCancel(s.ctx)
		s.endMarks = release
		s.marks = &pilotMarks{ctx: mc}
		s.progress = make(chan string, 32)
		go pilotProgressLoop(mc, s.source(), s.progress)
		s.show("已就绪")
		s.mode = id
		s.screen = s.source()
		s.last = now
		s.result = pilotReply{code: 32}
		s.used = make(map[[16]byte]bool)
		if s.permission.config.Protocol != "" {
			return ack(42)
		}
		return ack(21)
	case 24:
		if len(b) == 17 && s.active && id == s.mode {
			s.close()
		}
	case 31:
		if len(b) != 17 && len(b) != 18 {
			return nil
		}
		if !s.active || id != s.mode {
			return ack(30)
		}
		if !s.recording {
			s.last = now
		}
		msg := s.result.msg
		if s.result.code == 33 && s.stage != nil {
			if label := s.stage.Load(); label != nil {
				msg = *label
			}
		}
		const pageSize = 660
		if len(msg) > pageSize && len(b) == 18 {
			if len(msg) > 255*pageSize {
				return append(ack(35), "回复过长，请缩短后重试。"...)
			}
			count := (len(msg) + pageSize - 1) / pageSize
			page := int(b[17])
			if page >= count {
				page = 0
			}
			tag := sha256.Sum256([]byte(msg))
			head := append(ack(37), s.result.code, byte(page), byte(count))
			return append(append(head, tag[:8]...), msg[page*pageSize:min(len(msg), (page+1)*pageSize)]...)
		}
		if len(msg) > pageSize {
			msg = msg[:pageSize]
			for !utf8.ValidString(msg) {
				msg = msg[:len(msg)-1]
			}
			msg += "…"
		}
		return append(ack(s.result.code), msg...)
	case 22, 43:
		if len(b) != 33 || !s.active || [16]byte(b[17:]) != s.mode {
			return ack(30)
		}
		if (b[0] == 43) != (s.permission.config.Protocol != "") {
			return ack(29)
		}
		if s.recording && id == s.press {
			return ack(2)
		}
		if s.used[id] || len(s.used) >= 2048 || s.job != nil || s.recording || s.gate.pilot.busy.Load() {
			return ack(4)
		}
		s.used[id] = true
		s.press = id
		s.recording = true
		s.frames = 0
		if b[0] == 43 {
			s.beginLive(s.ctx)
		}
		s.show("正在听")
		s.last = now
		s.pcm = nil
		s.result = pilotReply{code: 32}
		return ack(2)
	case 28, 23, 3:
		if !s.active || !s.recording || id != s.press {
			return nil
		}
		if s.live != nil && b[0] != 28 {
			s.endLive()
			return nil
		}
		if b[0] == 3 {
			s.stream.stop()
			s.stream = nil
			s.show("已取消")
			s.recording = false
			s.pcm = nil
			return nil
		}
		n := s.frames
		if len(b) < 21 || binary.BigEndian.Uint32(b[17:]) != uint32(n) {
			s.lost()
			return ack(29)
		}
		s.last = now
		if b[0] == 28 {
			if len(b) != 661 || (s.live == nil && n >= 4500) {
				s.lost()
				return ack(29)
			}
			if s.live != nil {
				select {
				case s.live.audio <- append([]byte(nil), b[21:]...):
				default:
					s.lost()
					return ack(29)
				}
			} else if s.run != nil {
				s.pcm = append(s.pcm, b[21:]...)
			} else if strings.Contains(s.permission.token, ":dev.") {
				if s.stream == nil {
					s.stream = startPilotStream(s.permission.ctx, s.permission.token, pilotSpeechURL)
					if prep, ok := pilotNative(false).(interface{ prepareApps(context.Context) }); ok {
						prep.prepareApps(s.permission.ctx)
					}
				}
				// The queue holds at most one full permitted press, so the peer thread never blocks.
				s.stream.audio <- append([]byte(nil), b[21:]...)
			}
			s.frames++
			if n%6 == 0 {
				return ack(9)
			}
			return nil
		}
		if len(b) != 21 || n == 0 || !s.gate.pilot.busy.CompareAndSwap(false, true) {
			s.lost()
			return ack(29)
		}
		s.recording = false
		s.result = pilotReply{code: 33, msg: "正在转写"}
		ctx, cancel := context.WithTimeout(s.ctx, 3*time.Minute)
		updates := s.progress
		stage := new(atomic.Pointer[string])
		s.stage = stage
		ctx = context.WithValue(ctx, pilotStageKey{}, func(label string) {
			stage.Store(&label)
			select {
			case updates <- label:
			default:
			}
		})
		s.show("正在转写")
		stop := context.AfterFunc(s.permission.ctx, cancel)
		out := make(chan pilotReply, 1)
		s.job = out
		s.cancel = cancel
		audio, perm, screen, run, history := s.pcm, s.permission, s.screen, s.run, s.memory
		s.pcm = nil
		stream := s.stream
		s.stream = nil
		s.timing = nil
		if run == nil {
			timing := &pilotTiming{start: time.Now(), path: "听写"}
			s.timing = timing
			marks := s.marks
			run = func(ctx context.Context, p *pilotPermission, screen string, pcm []byte, h []string) pilotReply {
				defer stream.stop()
				defer func() { timing.finished = time.Now() }()
				return runPilot(ctx, p, screen, h, marks, stream, timing)
			}
		}
		go func() {
			defer stop()
			defer cancel()
			res := run(ctx, perm, screen, audio, history)
			s.gate.pilot.busy.Store(false)
			out <- res
		}()
	}
	return nil
}
