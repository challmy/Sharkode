package main

import (
	"context"
	"encoding/binary"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var skySetupRequests = make(chan struct{}, 1)

// One physical cable per host. Revoking and immediately granting again must
// never revive a press made under the previous permission.
type skyGate struct {
	setupAt                                 atomic.Int64
	protect                                 func() (skyProtection, byte)
	protectionReason                        atomic.Uint32
	protected                               atomic.Bool
	protectionFailed                        atomic.Int64
	lastPCM, lastSound, lastBusy, lastFault atomic.Int64
	lastStart, lastMissing, lastGap         atomic.Int64
	pilot                                   pilotGate
	open                                    func(bool) (skyOutput, byte)
	generation                              atomic.Uint64
	lease                                   sync.Mutex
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

type skyWriteResult byte

const (
	skyFailed skyWriteResult = iota
	skyQueued
	skyBusy
)

// Keep 7 for a genuinely missing cable. A protection fault cannot be
// repaired by repeating the phone's configuration wizard.
const (
	skyGuardUnavailable byte = 50 + iota
	skyCaptureMissing
	skyCaptureMuted
	skyIsolationFailed
	skyRouteFailed
	skyGuardTimeout
)

func (g *skyGate) protectionError(now time.Time, code byte) byte {
	if code < skyGuardUnavailable || code > skyGuardTimeout {
		code = skyGuardUnavailable
	}
	g.protectionReason.Store(uint32(code))
	g.protectionFailed.Store(now.UnixMilli())
	return code
}
func (g *skyGate) audioStatus(now time.Time) string {
	recent := func(v int64) bool { return v != 0 && now.UnixMilli()-v < 3500 }
	if failed := g.protectionFailed.Load(); failed > 0 && now.UnixMilli()-failed < 30000 {
		switch byte(g.protectionReason.Load()) {
		case skyCaptureMissing:
			return "未找到唯一的 CABLE Output 录音端，请在 Windows 声音设置中检查是否启用。"
		case skyCaptureMuted:
			return "CABLE Output 已静音或音量为零，请检查录音音量。"
		case skyIsolationFailed:
			return "无法确认其他麦克风已静音，请关闭占用麦克风的程序后重试。"
		case skyRouteFailed:
			return "无法切换默认录音设备，请将默认输入和默认通信输入设为 CABLE Output 后重试。"
		case skyGuardTimeout:
			return "启动麦克风保护超时，请稍后再试。"
		}
		if note, _ := skyGuardNote.Load().(string); note != "" {
			return "麦克风保护失败 · " + note + "。备用检查未通过，已停止传音。"
		}
		return "麦克风保护未就绪，已停止传音。"
	}
	prefix := ""
	if g.protected.Load() {
		prefix = "仅保留虚拟麦克风，其他录音输入已静音。"
	}
	return prefix + g.signalStatus(now, recent)
}
func (g *skyGate) signalStatus(now time.Time, recent func(int64) bool) string {
	pcm := g.lastPCM.Load()
	// Keep stage information long enough to open Settings after leaving the phone.
	since := func(ms int64) bool { return ms > 0 && now.UnixMilli()-ms < 120000 }
	if since(g.lastMissing.Load()) {
		return "上次传音时 ChatGPT 或 SkyDive 窗口已关闭，请重新打开并连接。"
	}
	if since(g.lastGap.Load()) {
		if pcm == 0 {
			return "上次已建立语音连接，但没有收到手机音频帧。"
		}
		return "上次传音超过 1.5 秒没有收到可播放的音频，连接已结束。"
	}
	if pcm == 0 && g.protected.Load() && recent(g.lastStart.Load()) {
		return "已建立语音连接，正在等待手机音频。"
	}
	if fault := g.lastFault.Load(); fault != 0 && fault >= pcm {
		if !recent(fault) {
			return ""
		}
		return "音频设备未能持续接收声音，请检查 VB-CABLE 后重新进入传音。"
	}
	if !recent(pcm) {
		if since(pcm) {
			if g.lastSound.Load() == 0 {
				return "上次收到手机音频，但未检测到声音。"
			}
			return "上次有声音写入 CABLE Input，尚不能确认 SkyDive 收听情况。"
		}
		return ""
	}
	if now.UnixMilli()-pcm > 1500 {
		return "手机声音已中断，等待重新连接。"
	}
	if !recent(g.lastSound.Load()) {
		return "手机音频已到达，暂未检测到声音。说话时仍无变化请检查手机麦克风。"
	}
	if recent(g.lastBusy.Load()) {
		return "检测到音频积压，已跳过过期片段，继续传音。"
	}
	return "手机有声音，已写入 CABLE Input。"
}
func hasSkySignal(pcm []byte) bool {
	for len(pcm) >= 2 {
		v := int16(binary.LittleEndian.Uint16(pcm))
		if v > 32 || v < -32 {
			return true
		}
		pcm = pcm[2:]
	}
	return false
}

type skyOutput interface {
	write([]byte) skyWriteResult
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
	guard      skyProtection
	prepared   bool
	mode       [16]byte
	generation uint64
	token      [16]byte
	last       time.Time
	count      int
}

func (r *skyReceiver) stop() {
	if r.output == nil && r.guard == nil {
		return
	}
	if r.output != nil {
		r.output.close()
		r.output = nil
	}
	if r.guard != nil {
		r.guard.close()
		r.guard = nil
		r.gate.protected.Store(false)
	}
	r.prepared = false
	r.gate.lease.Unlock()
}
func (r *skyReceiver) valid() bool {
	return r.generation&1 != 0 && r.gate.generation.Load() == r.generation && r.watching()
}
func (r *skyReceiver) packet(b []byte, now time.Time) []byte {
	if r.guard != nil && !r.guard.alive() {
		r.stop()
		return append([]byte{r.gate.protectionError(now, skyIsolationFailed)}, r.token[:]...)
	}
	if r.output != nil || r.guard != nil {
		switch {
		case !r.valid():
			r.stop()
		case now.Sub(r.last) > 1500*time.Millisecond:
			if r.output != nil {
				r.gate.lastGap.Store(now.UnixMilli())
			}
			r.stop()
		case r.output != nil && !r.output.alive():
			r.gate.lastMissing.Store(now.UnixMilli())
			r.stop()
		}
	}
	if len(b) != 17 && len(b) != 657 {
		return nil
	}
	id := [16]byte(b[1:17])
	reply := func(code byte) []byte { return append([]byte{code}, id[:]...) }
	if len(b) == 17 && (b[0] == 1 || b[0] == 10) {
		prepare := b[0] == 10
		if !r.prepared || prepare {
			r.stop()
			r.generation = r.gate.generation.Load()
			if !r.valid() || !r.gate.lease.TryLock() {
				return reply(4)
			}
			if r.gate.protect != nil {
				var code byte
				r.guard, code = r.gate.protect()
				if r.guard == nil {
					r.gate.lease.Unlock()
					if code == 7 {
						return reply(7)
					}
					return reply(r.gate.protectionError(time.Now(), code))
				}
				r.gate.protected.Store(true)
				r.gate.protectionFailed.Store(0)
				if !r.valid() {
					r.stop()
					return reply(4)
				}
			}
		}
		out, fail := r.open(prepare)
		if out == nil {
			if r.guard != nil {
				r.stop()
			} else {
				r.gate.lease.Unlock()
			}
			return reply(fail)
		}
		r.output = out
		if !r.valid() {
			r.stop()
			return reply(4)
		}
		if r.guard != nil && !r.guard.alive() {
			r.stop()
			return reply(r.gate.protectionError(time.Now(), skyIsolationFailed))
		}
		if prepare {
			r.mode = id
			if r.guard != nil {
				// Keep protection while the phone moves from preflight to live audio.
				r.output.close()
				r.output = nil
				r.prepared = true
				r.last = time.Now()
				r.token = id
			} else {
				r.stop()
			}
			return reply(11)
		}
		r.prepared = false
		r.gate.lastMissing.Store(0)
		r.gate.lastGap.Store(0)
		r.gate.lastStart.Store(now.UnixMilli())
		r.gate.lastSound.Store(0)
		r.gate.lastBusy.Store(0)
		r.gate.lastFault.Store(0)
		r.gate.lastPCM.Store(0)
		r.token = id
		r.count = 0
		r.last = now
		if r.guard != nil {
			r.last = time.Now()
		}
		return reply(2)
	}
	if len(b) == 17 && b[0] == 12 && id == r.mode {
		r.stop()
		return nil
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
	switch r.output.write(b[17:]) {
	case skyBusy:
		// A jitter burst may fill the render ring. Never acknowledge a dropped
		// frame, and never reset audio still waiting to play on a brief stall.
		r.gate.lastBusy.Store(now.UnixMilli())
		if now.Sub(r.last) < 750*time.Millisecond {
			return nil
		}
		fallthrough
	case skyFailed:
		r.gate.lastFault.Store(now.UnixMilli())
		r.stop()
		return reply(5)
	}
	r.last = now
	r.gate.lastPCM.Store(now.UnixMilli())
	if hasSkySignal(b[17:]) {
		r.gate.lastSound.Store(now.UnixMilli())
	}
	r.count++
	if r.count%8 == 1 {
		return reply(9)
	}
	return nil
}
func receiveSky(ctx context.Context, p skyChannel, g *skyGate, watching func() bool, sources ...func() string) {
	r := skyReceiver{gate: g, open: g.open, watching: func() bool { return ctx.Err() == nil && watching() }}
	defer r.stop()
	var setupID string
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
		// Even a constant stream of setup or Pilot messages must not keep
		// the microphone guard alive after the SkyDive source stops.
		if r.guard != nil && len(b) > 0 && b[0] >= 14 {
			if reply := r.packet(nil, now); reply != nil {
				_ = p.SendMic(reply)
			}
		}
		pilot.tick(now)
		if l := pilot.live; l != nil {
			select {
			case msg := <-l.notes:
				_ = p.SendMic(msg)
				if msg[0] == 45 {
					pilot.endLive()
				}
			default:
				if l.ctx.Err() != nil && len(l.notes) == 0 {
					pilot.endLive()
				}
			}
		}
		if len(b) == 17 && (b[0] == 14 || b[0] == 15) {
			if !r.watching() || pilot.active || r.output != nil || r.guard != nil {
				continue
			}
			id := string(b[1:])
			if b[0] == 14 && id != setupID {
				setupID = id
				prev := g.setupAt.Load()
				if now.Unix()-prev >= 5 && g.setupAt.CompareAndSwap(prev, now.Unix()) {
					select {
					case skySetupRequests <- struct{}{}:
					default:
					}
				}
			}
			if setupID == id {
				code := byte(17)
				if failed := g.protectionFailed.Load(); failed > 0 && now.UnixMilli()-failed < 30000 {
					code = byte(g.protectionReason.Load())
				} else if g.enabled() && skyCheck() == "ready" {
					code = 16
				}
				_ = p.SendMic(append([]byte{code}, b[1:]...))
			}
			continue
		}
		if len(b) > 0 && (b[0] >= 20 || b[0] == 3 && pilot.active) {
			if reply := pilot.receive(b, now); reply != nil && p.SendMic(reply) != nil && reply[0] == 2 {
				pilot.close()
			}
			continue
		}
		if reply := r.packet(b, now); reply != nil {
			_ = p.SendMic(reply)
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

type skyCapture uint8

const (
	skyUnknown skyCapture = iota
	skyIdle
	skyUnidentified
	skyChatCapture
)

func skyMicHint(cable skyCapture, other bool) string {
	const selectMic = "请在 ChatGPT 中选择 CABLE Output，然后关掉再打开 SkyDive 麦克风。"
	switch {
	case other && cable == skyChatCapture:
		return "ChatGPT 或 SkyDive 同时使用多个输入设备。" + selectMic
	case other:
		return "检测到 ChatGPT 或 SkyDive 正在使用其他麦克风。" + selectMic
	case cable == skyChatCapture:
		return "检测到 ChatGPT 或 SkyDive 正在使用 CABLE Output。"
	case cable == skyUnidentified:
		return "CABLE Output 正在使用，暂时无法确认是 ChatGPT。" + selectMic
	case cable == skyIdle:
		return "暂未检测到应用使用 CABLE Output。" + selectMic
	default:
		return "暂时无法确认麦克风选择。" + selectMic
	}
}
