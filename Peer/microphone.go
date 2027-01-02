package peer

import (
	"errors"
	w "github.com/pion/webrtc/v4"
	"time"
)

const micLabel = "sharkode-mic-pcm16-v1"

// Ordered with bounded retransmission lifetime. Never block clicks on audio.
func (p *Link) OpenMic() error {
	return p.OpenVoiceMic()
}

// OpenVoiceMic serves the shared iPhone voice picker. Audio must survive a
// short retransmission while Pilot is listening. Keep the channel ordered.
func (p *Link) OpenVoiceMic() error {
	return p.openMicWithLifetime(850)
}
func (p *Link) openMicWithLifetime(life uint16) error {
	protocol := voiceProtocol
	d, e := p.pc.CreateDataChannel(micLabel, &w.DataChannelInit{MaxPacketLifeTime: &life, Protocol: &protocol})
	if e == nil {
		p.attach(d)
	}
	return e
}
func (p *Link) MicReady() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.mic != nil && p.mic.ReadyState() == w.DataChannelStateOpen
}
func (p *Link) SendMic(b []byte) error {
	p.mu.Lock()
	d := p.mic
	p.mu.Unlock()
	if len(b) == 0 || len(b) > 700 || d == nil {
		return errors.New("microphone unavailable")
	}
	// Keep live Skydive latency low. Numbered speech can queue for a short
	// burst, with headroom reserved for end, cancel, and acknowledgements.
	limit := uint64(3200)
	if b[0] == 28 && len(b) == 661 || b[0] == 8 && len(b) == 657 && p.voice.numbered.Load() {
		limit = 24 * 1024
	} else if len(b) <= 33 {
		limit = 28 * 1024
	}
	if d.BufferedAmount() > limit {
		return errors.New("microphone unavailable")
	}
	return d.Send(p.voice.encode(b))
}
func (p *Link) ReadMic(ms int) ([]byte, error) {
	deadline := time.Now().Add(time.Duration(ms) * time.Millisecond)
	for {
		select {
		case <-p.done:
			return nil, errors.New("closed")
		default:
		}
		// Control, grants and Pilot records never wait behind a playout timer.
		select {
		case b := <-p.micQ:
			return b, nil
		default:
		}
		now := time.Now()
		frame, wait := p.voice.pop(now)
		if frame != nil {
			return frame, nil
		}
		remaining := deadline.Sub(now)
		if remaining <= 0 {
			return []byte{0}, nil
		}
		if wait <= 0 || wait > remaining {
			wait = remaining
		}
		select {
		case b := <-p.micQ:
			return b, nil
		case <-p.done:
			return nil, errors.New("closed")
		case <-p.voice.wake:
		case <-time.After(wait):
		}
	}
}
