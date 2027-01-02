package main

import (
	"io"
	"sync/atomic"
	"time"
)

// Retry only before activation. Never keep sending after a live isolation loss.
func skyRetryScan(scan func() byte) byte {
	code := scan()
	for i := 0; i < 3 && code == skyIsolationFailed; i++ {
		time.Sleep(40 * time.Millisecond)
		code = scan()
	}
	return code
}

// Only the guard that changed an endpoint may restore it. IDs survive
// reordering and a new USB device must never inherit another device's state.
type skyMic interface {
	muted() (bool, bool)
	setMuted(bool) bool
}
type skyIsolation map[string]bool

func (s skyIsolation) protect(devices map[string]skyMic, cable string) bool {
	input := devices[cable]
	if input == nil || cable == "" {
		return false
	}
	if muted, ok := input.muted(); !ok || muted {
		return false
	}
	for id, d := range devices {
		if id == cable {
			continue
		}
		muted, ok := d.muted()
		if !ok {
			return false
		}
		if !muted {
			if !d.setMuted(true) {
				return false
			}
			s[id] = true
			if muted, ok = d.muted(); !ok || !muted {
				return false
			}
		}
	}
	muted, ok := input.muted()
	return ok && !muted
}
func (s skyIsolation) restore(devices map[string]skyMic) {
	for id := range s {
		if d := devices[id]; d != nil {
			if muted, ok := d.muted(); ok && (!muted || d.setMuted(false)) {
				delete(s, id)
			}
		}
	}
}

type skyProtection interface {
	alive() bool
	close()
}

var skyGuardNote atomic.Value

func readSkyGuard(reader io.Reader) (byte, string) {
	stages := []string{"控制管道", "上一轮保护尚未退出或无法取得独占锁", "初始化音频服务", "枚举音频设备", "定位虚拟声卡", "隔离录音设备", "切换默认输入", "切换应用录音偏好"}
	stage := "等待子进程握手"
	for {
		var b [1]byte
		if _, err := io.ReadFull(reader, b[:]); err != nil {
			return skyGuardUnavailable, stage
		}
		if b[0] == 1 || b[0] >= skyGuardUnavailable && b[0] <= skyGuardTimeout {
			return b[0], stage
		}
		if b[0] < 100 || int(b[0]-100) >= len(stages) {
			return skyGuardUnavailable, "无效保护回执"
		}
		stage = stages[b[0]-100]
	}
}

// A nil journal is a read-only policy. Never mute a device that cannot be restored.
func (s skyIsolation) checkDevices(devices map[string]skyMic, cable string) bool {
	if s != nil {
		return s.protect(devices, cable)
	}
	if cable == "" || devices[cable] == nil {
		return false
	}
	for id, dev := range devices {
		muted, ok := dev.muted()
		if !ok || muted != (id != cable) {
			return false
		}
	}
	return true
}
