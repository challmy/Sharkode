package peer

import (
	"encoding/binary"
	w "github.com/pion/webrtc/v4"
	"sync"
	"sync/atomic"
	"time"
)

// New senders advertise support through DCEP. Only a new receiver replies,
// before the ordinary grant. Missing capability => original 657-byte PCM.
// The capability is link-local and never replaces a host's session grant.
const voiceProtocol = "sharkode-voice-v2"
const skyFrameTime = 20 * time.Millisecond

type voiceTransport struct {
	numbered                   atomic.Bool
	tx                         sync.Mutex
	txID                       [16]byte
	sequence                   uint32
	mu                         sync.Mutex
	wake                       chan struct{}
	id                         [16]byte
	active, started, sequenced bool
	expected                   uint32
	frames                     []voiceFrame
	next, arrival              time.Time
	jitter                     time.Duration
}
type voiceFrame struct {
	data []byte
	at   time.Time
}

func (v *voiceTransport) encode(b []byte) []byte {
	if len(b) != 657 || b[0] != 8 || !v.numbered.Load() {
		return b
	}
	v.tx.Lock()
	defer v.tx.Unlock()
	id := [16]byte(b[1:17])
	if id != v.txID {
		v.txID = id
		v.sequence = 0
	}
	packet := make([]byte, 661)
	packet[0] = 19
	copy(packet[1:17], id[:])
	binary.BigEndian.PutUint32(packet[17:], v.sequence)
	v.sequence++
	copy(packet[21:], b[17:])
	return packet
}
func (v *voiceTransport) receive(d *w.DataChannel, b []byte, now time.Time) bool {
	if len(b) == 1+len(voiceProtocol) && b[0] == 18 && string(b[1:]) == voiceProtocol {
		if d.Protocol() == voiceProtocol {
			v.numbered.Store(true)
		}
		return true
	}
	if len(b) == 17 && (b[0] == 1 || b[0] == 3 || b[0] == 10 || b[0] == 12) {
		id := [16]byte(b[1:])
		v.mu.Lock()
		if b[0] != 3 || v.id == id {
			v.active = b[0] == 1
			v.id = id
			v.started = false
			v.sequenced = false
			v.frames = nil
			v.arrival = time.Time{}
			v.jitter = 0
		}
		v.mu.Unlock()
		if b[0] == 1 && d.Protocol() == voiceProtocol {
			_ = d.Send(append([]byte{18}, voiceProtocol...))
		}
		return false
	}
	if !(len(b) == 657 && b[0] == 8 || len(b) == 661 && b[0] == 19) {
		return false
	}
	return v.push(b, now)
}

// The channel is ordered. Missing live audio can be skipped, unlike a
// numbered Pilot command which must never be executed with missing words.
func (v *voiceTransport) push(b []byte, now time.Time) bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	if !v.active || v.id != [16]byte(b[1:17]) {
		return b[0] == 19
	}
	if b[0] == 19 {
		seq := binary.BigEndian.Uint32(b[17:])
		if v.sequenced && int32(seq-v.expected) < 0 {
			return true
		}
		v.sequenced = true
		v.expected = seq + 1
		raw := make([]byte, 657)
		raw[0] = 8
		copy(raw[1:], b[1:17])
		copy(raw[17:], b[21:])
		b = raw
	} else if v.sequenced {
		return true
	}
	if !v.arrival.IsZero() {
		delta := now.Sub(v.arrival)
		v.jitter = (7*v.jitter + min(120*time.Millisecond, (delta-skyFrameTime).Abs())) / 8
		if delta > 200*time.Millisecond {
			v.frames = nil
			v.started = false
		}
	}
	v.arrival = now
	if !v.started || now.Sub(v.next) > skyFrameTime {
		v.started = true
		v.next = now.Add(skyFrameTime + min(40*time.Millisecond, 2*v.jitter))
	}
	// Bound latency after retransmission bursts even if the consumer stalls.
	if len(v.frames) >= 8 {
		v.frames = v.frames[1:]
	}
	v.frames = append(v.frames, voiceFrame{b, now})
	select {
	case v.wake <- struct{}{}:
	default:
	}
	return true
}
func (v *voiceTransport) pop(now time.Time) ([]byte, time.Duration) {
	v.mu.Lock()
	defer v.mu.Unlock()
	for len(v.frames) > 0 && now.Sub(v.frames[0].at) > 200*time.Millisecond {
		v.frames = v.frames[1:]
	}
	if len(v.frames) == 0 {
		return nil, 0
	}
	if now.Before(v.next) {
		return nil, v.next.Sub(now)
	}
	frame := v.frames[0]
	v.frames = v.frames[1:]
	v.next = v.next.Add(skyFrameTime)
	if v.next.Before(now.Add(14 * time.Millisecond)) {
		v.next = now.Add(14 * time.Millisecond)
	}
	return frame.data, 0
}
