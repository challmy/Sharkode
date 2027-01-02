package peer

import (
	"encoding/binary"
	"errors"
	w "github.com/pion/webrtc/v4"
	"sync"
	"time"
)

// Only open after the authenticated answer advertises systemAudio. Older peers
// deliberately close the entire link on unknown data channel labels.
const speakerLabel = "sharkode-output-24k-mono-v1"
const speakerTTL = 2500 * time.Millisecond

// Five 20 ms blocks bound queue depth, but not age during a reader pause.
type speakerBlock struct {
	data []byte
	at   time.Time
}
type speakerLane struct {
	sync.Mutex
	dc      *w.DataChannel
	queue   chan speakerBlock
	allowed bool
	id      int64
	until   time.Time
}

func (p *Link) attachSpeaker(d *w.DataChannel, viewer bool) {
	s := &p.speaker
	s.Lock()
	defer s.Unlock()
	if s.dc != nil {
		go d.Close()
		return
	}
	s.dc = d
	s.queue = make(chan speakerBlock, 5)
	d.OnMessage(func(m w.DataChannelMessage) {
		b := m.Data
		if len(b) < 9 || len(b) > 968 {
			return
		}
		if !viewer {
			if len(b) != 9 {
				return
			}
			s.command(int64(binary.BigEndian.Uint64(b)), b[8], time.Now())
			return
		}
		if len(b) != 9 && len(b)%2 != 0 {
			return
		}
		block := speakerBlock{b, time.Now()}
		select {
		case s.queue <- block:
		default:
			select {
			case <-s.queue:
			default:
			}
			select {
			case s.queue <- block:
			default:
			}
		}
	})
}
func (s *speakerLane) command(id int64, kind byte, now time.Time) {
	s.Lock()
	defer s.Unlock()
	if id <= 0 {
		return
	}
	if kind == 1 && s.allowed {
		s.id = id
		s.until = now.Add(speakerTTL)
	}
	if kind == 0 && s.id == id {
		s.id = 0
	}
}
func (p *Link) SetSpeakerAllowed(allowed bool) {
	s := &p.speaker
	s.Lock()
	defer s.Unlock()
	s.allowed = allowed
	if !allowed {
		s.id = 0
	}
}
func (p *Link) SpeakerRequest() int64 {
	select {
	case <-p.done:
		return 0
	default:
	}
	s := &p.speaker
	s.Lock()
	defer s.Unlock()
	if !s.allowed || time.Now().After(s.until) || s.dc == nil || s.dc.ReadyState() != w.DataChannelStateOpen {
		return 0
	}
	return s.id
}
func (p *Link) OpenSpeaker() error {
	s := &p.speaker
	s.Lock()
	exists := s.dc != nil
	s.Unlock()
	if exists {
		return nil
	}
	life := uint16(75)
	d, e := p.pc.CreateDataChannel(speakerLabel, &w.DataChannelInit{MaxPacketLifeTime: &life})
	if e == nil {
		p.attachSpeaker(d, true)
	}
	return e
}
func (p *Link) speakerChannel() *w.DataChannel {
	s := &p.speaker
	s.Lock()
	defer s.Unlock()
	return s.dc
}
func (p *Link) RequestSpeaker(id int64, on bool) bool {
	d := p.speakerChannel()
	if id <= 0 || d == nil || d.ReadyState() != w.DataChannelStateOpen {
		return false
	}
	var b [9]byte
	binary.BigEndian.PutUint64(b[:], uint64(id))
	if on {
		b[8] = 1
	}
	return d.Send(b[:]) == nil
}

// One-byte replies are ready (1) or capture failed (2). Otherwise PCM16LE.
// Drop sound under pressure rather than building a backlog alongside video.
func (p *Link) SendSpeaker(id int64, pcm []byte) bool {
	if id <= 0 || len(pcm) == 0 || len(pcm) > 960 || (len(pcm) != 1 && len(pcm)%2 != 0) || p.SpeakerRequest() != id {
		return false
	}
	d := p.speakerChannel()
	if d.BufferedAmount() > 3840 {
		return false
	}
	return d.Send(append(binary.BigEndian.AppendUint64(nil, uint64(id)), pcm...)) == nil
}
func (p *Link) ReadSpeaker(id int64, ms int) ([]byte, error) {
	s := &p.speaker
	s.Lock()
	q := s.queue
	s.Unlock()
	t := time.NewTimer(time.Duration(ms) * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case block := <-q:
			b := block.data
			// Ready/error responses are state, not audio.
			if len(b) > 9 && time.Since(block.at) > 100*time.Millisecond {
				continue
			}
			if int64(binary.BigEndian.Uint64(b)) == id {
				return b[8:], nil
			}
		case <-p.done:
			return nil, errors.New("closed")
		case <-t.C:
			return []byte{0}, nil
		}
	}
}
