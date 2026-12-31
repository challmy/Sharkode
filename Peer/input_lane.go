package peer

import (
	"encoding/json"
	"errors"
	"strings"
	"time"
)

type inputLink interface {
	InputReady() bool
	SendInput([]byte) error
	readTimedInput(int) (inputPacket, error)
}

type receipt struct {
	id, frame  string
	sent       time.Time
	continuous bool
}
type inputLane struct {
	link    inputLink
	pending []receipt
	delays  [3]time.Duration
	next    int
}

// Target about 30 updates/s on stable high-latency paths. One delayed
// receipt never widens the window. Shrink promptly on recovery or stalls.
func (l *inputLane) limit() int {
	d := min(l.delays[0], l.delays[1], l.delays[2])
	return min(8, max(3, 1+int(d/(33*time.Millisecond))))
}

func (l *inputLane) confirm() (receipt, string, error) {
	want := l.pending[0]
	// The lane is ordered. Skip stale receipts without extending the original
	// deadline. A later matching ID supersedes lost deltas, never replay input.
	deadline := time.Now().Add(3500 * time.Millisecond)
	var packet inputPacket
	var ack struct{ ID, Reason string }
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			l.pending = nil
			return want, "", errors.New("电脑未确认操作结果")
		}
		var err error
		packet, err = l.link.readTimedInput(int((remaining + time.Millisecond - 1) / time.Millisecond))
		if err != nil {
			l.pending = nil
			return want, "", err
		}
		if len(packet.data) == 1 && packet.data[0] == 0 {
			l.pending = nil
			return want, "", errors.New("电脑未确认操作结果")
		}
		ack.ID, ack.Reason = "", ""
		if json.Unmarshal(packet.data, &ack) != nil || ack.ID == "" {
			continue
		}
		match := -1
		for i, r := range l.pending {
			if strings.EqualFold(ack.ID, r.id) {
				match = i
				break
			}
		}
		if match < 0 {
			continue
		}
		want = l.pending[match]
		l.pending = l.pending[match+1:]
		break
	}
	if want.continuous {
		d := packet.at.Sub(want.sent)
		if d <= 0 || d > 350*time.Millisecond || ack.Reason != "" {
			d = 0
		}
		l.delays[l.next] = d
		l.next = (l.next + 1) % len(l.delays)
	}
	return want, ack.Reason, nil
}
func (l *inputLane) send(b json.RawMessage) (any, error) {
	p := l.link
	if !p.InputReady() || len(b) > 16384 {
		return false, nil
	}
	var action struct {
		ID, Frame string
		Gesture   map[string]json.RawMessage
	}
	if err := json.Unmarshal(b, &action); err != nil {
		return nil, err
	}
	if _, ok := action.Gesture["type"]; ok {
		return false, nil
	}
	var rel struct {
		Phase string `json:"_0"`
	}
	_ = json.Unmarshal(action.Gesture["padRelative"], &rel)
	continuous := action.Gesture["scrollPixels"] != nil || action.Gesture["padWheel"] != nil || rel.Phase == "wheel" || rel.Phase == "dragMove" || rel.Phase == "dragMoveTo"
	for continuous && len(l.pending) >= l.limit() {
		prior, reason, err := l.confirm()
		if err != nil {
			return nil, err
		}
		if reason != "" && prior.frame == action.Frame {
			return map[string]string{"reason": reason}, nil
		}
	}
	sent := time.Now()
	if err := p.SendInput(b); err != nil {
		return nil, err
	}
	if action.Gesture["pointerMove"] != nil || rel.Phase == "move" {
		return true, nil
	}
	l.pending = append(l.pending, receipt{action.ID, action.Frame, sent, continuous})
	if continuous {
		return true, nil
	}
	for len(l.pending) > 0 {
		_, reason, err := l.confirm()
		if err != nil {
			return nil, err
		}
		if len(l.pending) == 0 && reason != "" {
			return map[string]string{"reason": reason}, nil
		}
	}
	return true, nil
}
