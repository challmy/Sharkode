// H.264 media over SRTP. Each access unit carries its input-frame identity in a
// user_data_unregistered SEI; that identity must never drift across lost packets.
package peer

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	w "github.com/pion/webrtc/v4"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const mediaLimit = 1500000
const videoBurst = 16
const videoQueueSize = 8
const videoBacklogLimit = 100 * time.Millisecond

var tag = []byte("SharkodeFrameV01")
var badVideo = errors.New("invalid video access unit")

type videoPath struct {
	pressure      videoPressure
	datagrams     datagramRecovery
	openingRead   atomic.Int64
	openingChecks atomic.Uint32
	refresh       atomic.Bool
	tx            *w.TrackLocalStaticRTP
	seq           uint16
	packets       chan receivedVideo

	// Only writers touch the history. Readers take frames directly from the
	// channel, so no decoder, JSON processing or read timeout holds this lock.
	writeMu       sync.Mutex
	acceptedVideo bool
	posted        [videoQueueSize]time.Time
	next          int
}

type receivedVideo struct {
	data         []byte
	first, ready time.Time
}

// A newer complete IDR makes earlier queued frames unnecessary. A paused
// reader can accumulate a large delay even when the queue is only partly
// full. Keep ordinary bursts and never cut a chain on a dependent frame.
func (v *videoPath) enqueue(frame receivedVideo, key bool) bool {
	v.writeMu.Lock()
	defer v.writeMu.Unlock()
	// A delayed opening JPEG must never replace a newer video frame, even after queue wrap.
	if bytes.HasPrefix(frame.data, []byte("\x00SP1")) && v.acceptedVideo {
		return false
	}
	if n := len(v.packets); key && n > 0 {
		// The remaining FIFO is the last n successful writes. A simultaneous
		// read can only shorten this prefix, and the new IDR replaces it.
		oldest := v.posted[(v.next+len(v.posted)-n)%len(v.posted)]
		if n == cap(v.packets) || frame.ready.Sub(oldest) >= videoBacklogLimit {
		drain:
			for {
				select {
				case <-v.packets:
				default:
					break drain
				}
			}
		}
	}
	select {
	case v.packets <- frame:
		v.acceptedVideo = true
		v.posted[v.next] = frame.ready
		v.next = (v.next + 1) % len(v.posted)
		return true
	default:
		return false
	}
}

func (p *Link) EnableVideoReceiver() error {
	t, e := p.pc.AddTransceiverFromKind(w.RTPCodecTypeVideo, w.RTPTransceiverInit{Direction: w.RTPTransceiverDirectionRecvonly})
	if e != nil {
		return e
	}
	var codecs []w.RTPCodecParameters
	for _, c := range t.Receiver().GetParameters().Codecs {
		if strings.EqualFold(c.MimeType, w.MimeTypeH264) && strings.Contains(c.SDPFmtpLine, "packetization-mode=1") {
			codecs = append(codecs, c)
		}
	}
	if len(codecs) == 0 {
		return badVideo
	}
	return t.SetCodecPreferences(codecs)
}
func (p *Link) enableSender() error {
	t, e := w.NewTrackLocalStaticRTP(w.RTPCodecCapability{MimeType: w.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=4d001f"}, "desktop", "sharkode")
	if e != nil {
		return e
	}
	s, e := p.pc.AddTrack(t)
	if e != nil {
		return e
	}
	p.vid.tx = t
	go func() {
		for {
			packets, _, err := s.ReadRTCP()
			if err != nil {
				return
			}
			for _, packet := range packets {
				if rr, ok := packet.(*rtcp.ReceiverReport); ok {
					enc := s.GetParameters().Encodings
					if len(enc) > 0 {
						p.vid.pressure.observe(time.Now(), uint32(enc[0].SSRC), rr)
					}
				}
				if _, ok := packet.(*rtcp.PictureLossIndication); ok {
					p.vid.datagrams.feedback(time.Now())
					p.vid.refresh.Store(true)
				}
			}
		}
	}()
	return nil
}

// TakeVideoRefresh consumes the remote decoder's request for a new random-access frame.
func (p *Link) TakeVideoRefresh() bool { return p.vid.refresh.Swap(false) }

func annex(meta, avcc []byte) ([]byte, error) {
	if len(meta) == 0 || len(meta) > 16384 || len(avcc) == 0 || len(avcc) > mediaLimit {
		return nil, badVideo
	}
	data := []byte(base64.RawStdEncoding.EncodeToString(meta))
	n := len(tag) + len(data)
	a := []byte{0, 0, 0, 1, 6, 5}
	for n >= 255 {
		a = append(a, 255)
		n -= 255
	}
	a = append(a, byte(n))
	a = append(a, tag...)
	a = append(a, data...)
	a = append(a, 128)
	for len(avcc) > 0 {
		if len(avcc) < 4 {
			return nil, badVideo
		}
		n := int(binary.BigEndian.Uint32(avcc))
		avcc = avcc[4:]
		if n < 1 || n > len(avcc) {
			return nil, badVideo
		}
		a = append(a, 0, 0, 0, 1)
		a = append(a, avcc[:n]...)
		avcc = avcc[n:]
	}
	return a, nil
}

func (p *Link) WriteVideo(meta, avcc []byte, stamp int64) error {
	a, e := annex(meta, avcc)
	if e != nil {
		return e
	}
	if p.vid.tx == nil {
		return badVideo
	}
	pay := codecs.H264Payloader{DisableStapA: true}
	chunks := pay.Payload(p.vid.datagrams.payloadSize(time.Now()), a)
	// Large desktop IDRs can contain hundreds of RTP packets. Spread just
	// those bursts over the media lane; leave input and small frames alone.
	var next time.Time
	for i, c := range chunks {
		if len(chunks) > 80 && i%videoBurst == 0 {
			if delay := time.Until(next); delay > 0 {
				select {
				case <-p.done:
					return errors.New("closed")
				case <-time.After(delay):
				}
			}
			next = time.Now().Add(4 * time.Millisecond)
		}
		p.vid.seq++
		if e = p.vid.tx.WriteRTP(&rtp.Packet{Header: rtp.Header{Version: 2, Timestamp: uint32(stamp), SequenceNumber: p.vid.seq, Marker: i == len(chunks)-1}, Payload: c}); e != nil {
			return e
		}
	}
	return nil
}
func unpack(a []byte) (out []byte, key bool) {
	// receiveVideo transfers exclusive ownership of this access unit. Compact
	// the NALs in place, reusing the removed base64 SEI space for the prefix.
	storage := a
	video := a[:0]
	var meta []byte
	for len(a) >= 4 {
		n := int(binary.BigEndian.Uint32(a))
		if n < 1 || n > len(a)-4 {
			return nil, false
		}
		u := a[4 : 4+n]
		k := u[0] & 31
		if k == 6 && len(u) > 2 && u[1] == 5 {
			size := 0
			i := 2
			for i < len(u) {
				v := int(u[i])
				i++
				size += v
				if v != 255 {
					break
				}
			}
			if size >= len(tag) && size <= len(u)-i && bytes.HasPrefix(u[i:], tag) {
				var e error
				meta, e = base64.RawStdEncoding.DecodeString(string(u[i+len(tag) : i+size]))
				if e != nil {
					return nil, false
				}
				a = a[n+4:]
				continue
			}
		}
		if k == 5 {
			key = true
		}
		video = append(video, a[:4+n]...)
		a = a[n+4:]
	}
	if len(a) != 0 || len(meta) == 0 || len(video) == 0 {
		return nil, false
	}
	start := 4 + len(meta)
	out = storage[:start+len(video)]
	copy(out[start:], video)
	binary.BigEndian.PutUint32(out, uint32(len(meta)))
	copy(out[4:start], meta)
	return out, key
}

// Recover short UDP reordering before deciding that the H.264 reference chain
// is broken. In-order traffic never waits; a persistent gap costs at most
// eight positions unless we just requested a local repair. A paced IDR
// sends 16 datagrams per burst. Keep at most 32 bursts for a bounded
// round trip. Never block a complete independent picture behind a repair.
type videoPacketOrder struct {
	started     bool
	next        uint16
	pending     map[uint16]*rtp.Packet
	repairUntil time.Time
}

// WriteVideo always sends the Sharkode identity SEI before the video NALs.
// A gap *before* it cannot damage the new frame. Still require unpack to
// validate the full identity, and never bridge a gap with a predicted frame.
func startsIdentity(payload []byte) bool {
	if len(payload) < 3 {
		return false
	}
	if payload[0]&31 == 28 && payload[1] == 0x86 {
		payload = payload[1:]
	} else if payload[0]&31 != 6 {
		return false
	}
	if payload[1] != 5 {
		return false
	}
	data := payload[2:]
	for len(data) > 0 && data[0] == 255 {
		data = data[1:]
	}
	return len(data) > 0 && bytes.HasPrefix(data[1:], tag)
}

// Short GOPs can end with a complete independent picture in the reorder
// buffer. Do not wait forever for eight more packets on a now idle screen.
func (o *videoPacketOrder) independent() (uint16, bool) {
	for start, p := range o.pending {
		if !startsIdentity(p.Payload) {
			continue
		}
		idr := false
		for offset := 0; offset < len(o.pending); offset++ {
			q := o.pending[start+uint16(offset)]
			if q == nil || q.Timestamp != p.Timestamp || len(q.Payload) == 0 {
				break
			}
			typ := q.Payload[0] & 31
			if typ == 5 || (typ == 28 && len(q.Payload) > 1 && q.Payload[1] == 0x85) {
				idr = true
			}
			if q.Marker {
				if idr {
					return start, true
				}
				break
			}
		}
	}
	return 0, false
}

// The bitmap of one NACK pair covers one burst, including sequence wrap.
func (o *videoPacketOrder) missingBefore(seq uint16) []uint16 {
	ahead := uint16(seq - o.next)
	if !o.started || ahead == 0 || ahead > videoBurst || o.pending[seq] != nil {
		return nil
	}
	missing := make([]uint16, 0, ahead)
	for i := o.next; i != seq; i++ {
		if o.pending[i] == nil {
			missing = append(missing, i)
		}
	}
	return missing
}

func (o *videoPacketOrder) accept(pkt *rtp.Packet, consume func(*rtp.Packet)) {
	if !o.started {
		o.started = true
		o.next = pkt.SequenceNumber
	}
	ahead := int16(pkt.SequenceNumber - o.next)
	if ahead < 0 {
		return
	} // duplicate or late retransmission
	if ahead > 0 {
		if o.pending == nil {
			o.pending = make(map[uint16]*rtp.Packet, 8)
		}
		o.pending[pkt.SequenceNumber] = pkt
		// A newly complete IDR must end here or include the successor.
		// Avoid rescanning a growing queue for every in-order fragment behind a gap.
		var start uint16
		var ok bool
		if pkt.Marker || o.pending[pkt.SequenceNumber+1] != nil {
			start, ok = o.independent()
		}
		if ok {
			for seq := range o.pending {
				if int16(seq-start) < 0 {
					delete(o.pending, seq)
				}
			}
			o.next = start
		} else {
			if ahead < 8 || (ahead < videoRepairPackets && time.Now().Before(o.repairUntil)) {
				return
			}
			closest := pkt.SequenceNumber
			for sequence := range o.pending {
				if uint16(sequence-o.next) < uint16(closest-o.next) {
					closest = sequence
				}
			}
			o.next = closest
		}
	} else {
		consume(pkt)
		o.next++
	}
	for {
		next := o.pending[o.next]
		if next == nil {
			return
		}
		delete(o.pending, o.next)
		consume(next)
		o.next++
	}
}
func (p *Link) receiveVideo(t *w.TrackRemote, _ *w.RTPReceiver) {
	if !strings.EqualFold(t.Codec().MimeType, w.MimeTypeH264) {
		return
	}
	var seq uint16
	var stamp uint32
	var started, sync, broken bool
	var size int
	var a []byte
	dec := codecs.H264Packet{IsAVC: true}
	var order videoPacketOrder
	watch := pictureWatch{link: p}
	defer watch.stop()
	var partial bool
	for _, fb := range t.Codec().RTCPFeedback {
		if fb.Type == "nack" && fb.Parameter == "" {
			watch.nackSupported = true
			break
		}
	}
	var firstPacket time.Time
	p.wire.ssrc.Store(int64(t.SSRC()))
	// Retain recent first reads, including out-of-order frames. Every frame
	// includes at least two RTP packets, even during a 64-packet repair.
	type observedFrame struct {
		timestamp uint32
		at        time.Time
	}
	var observed [34]observedFrame
	var observedNext int
	var recent observedFrame
	requestRefresh := watch.lostSync
	consume := func(pkt *rtp.Packet) {
		newFrame := !started || stamp != pkt.Timestamp
		if newFrame {
			firstPacket = recent.at
			if recent.timestamp != pkt.Timestamp {
				for _, entry := range observed {
					if entry.timestamp == pkt.Timestamp && !entry.at.IsZero() {
						firstPacket = entry.at
						break
					}
				}
			}
			stamp = pkt.Timestamp
			broken = false
			size = 0
			a = nil
			dec = codecs.H264Packet{IsAVC: true}
		}
		if started && pkt.SequenceNumber != seq+1 {
			p.planner.gaps.Add(1)
			broken = !newFrame || !startsIdentity(pkt.Payload)
			sync = false
		}
		started = true
		seq = pkt.SequenceNumber
		partial = !pkt.Marker
		size += len(pkt.Payload)
		if broken || size > mediaLimit+32768 {
			requestRefresh()
			sync = false
			return
		}
		part, e := dec.Unmarshal(pkt.Payload)
		if e != nil {
			requestRefresh()
			broken = true
			sync = false
			return
		}
		a = append(a, part...)
		if !pkt.Marker {
			return
		}
		out, key := unpack(a)
		a = nil // the queued reader now owns the backing buffer
		if out == nil {
			requestRefresh()
			sync = false
			return
		}
		if !sync && !key {
			requestRefresh()
			return
		}
		sync = true
		if !p.vid.enqueue(receivedVideo{out, firstPacket, time.Now()}, key) {
			requestRefresh()
			sync = false
			return
		}
		if key {
			watch.recovered()
		}
		p.planner.frames.Add(1)
		p.planner.bytes.Add(uint64(size))
	}
	for {
		pkt, _, e := t.ReadRTP()
		if e != nil {
			return
		}
		at := time.Now()
		us := at.Sub(p.wire.origin).Microseconds() + 1
		if prev := p.wire.lastPacket.Swap(us); prev == 0 {
			p.wire.packet.CompareAndSwap(0, us)
		} else if delta := us - prev; delta > p.wire.maxSilence.Load() {
			p.wire.maxSilence.Store(delta)
		}
		if recent.at.IsZero() || pkt.Timestamp != recent.timestamp {
			recent = observedFrame{pkt.Timestamp, at}
			found := false
			for _, entry := range observed {
				if entry.timestamp == pkt.Timestamp && !entry.at.IsZero() {
					recent = entry
					found = true
					break
				}
			}
			if !found {
				observed[observedNext] = recent
				observedNext = (observedNext + 1) % len(observed)
			}
		}
		// WriteVideo starts each new track at sequence 1 with the identity.
		// If we join inside its first burst, the normal gap detector has no
		// predecessor. Do not guess for late joins or an intact new SEI.
		if !order.started && watch.nackSupported && pkt.SequenceNumber > 1 &&
			pkt.SequenceNumber <= videoBurst+1 && !startsIdentity(pkt.Payload) {
			order.started, order.next = true, 1
		}
		// Reserve room before accept: a whole paced burst can disappear
		// together. Give short Wi-Fi reordering two milliseconds to resolve
		// before asking the sender for anything. Never extend a live gap.
		var missing []uint16
		if watch.nackSupported && len(order.pending) == 0 {
			missing = order.missingBefore(pkt.SequenceNumber)
			if len(missing) > 0 {
				// Keep the gap recoverable through the existing NACK budget.
				order.repairUntil = at.Add(p.repairBudget(at))
			}
		}
		order.accept(pkt, consume)
		if len(order.pending) == 0 {
			order.repairUntil = time.Time{}
		}
		watch.observe(&order, partial && !broken, missing)
	}
}
func (p *Link) ReadVideo(ms int) ([]byte, error) {
	return p.readVideo(ms, false)
}

// ReadVideoTimed prepends assembly and reader-queue durations (big-endian
// microseconds). Used by mobile diagnostics and the physical-device benchmark.
func (p *Link) ReadVideoTimed(ms int) ([]byte, error) {
	return p.readVideo(ms, true)
}

// A lost first picture on a quiet desktop leaves no RTP sequence gap,
// track callback or SSRC in wireStats. Once the viewer is actually reading,
// use the negotiated receiver until a complete picture arrives. This is
// not a packet observation. Never invent a frame, sequence number or SSRC.
func (p *Link) openingDeadline(now time.Time) time.Duration {
	if p.pc == nil || p.planner == nil || p.planner.frames.Load() != 0 || p.vid.openingChecks.Load() >= 3 || p.CaptureFailed() {
		return 0
	}
	select {
	case <-p.opened:
	default:
		return 0
	}
	select {
	case <-p.done:
		return 0
	default:
	}
	micros := now.Sub(p.wire.origin).Microseconds() + 1
	p.vid.openingRead.CompareAndSwap(0, micros)
	elapsed := time.Duration(micros-p.vid.openingRead.Load()) * time.Microsecond
	n := p.vid.openingChecks.Load()
	slots := [...]time.Duration{500 * time.Millisecond, 1100 * time.Millisecond, 1750 * time.Millisecond}
	if n >= uint32(len(slots)) || elapsed >= 2*time.Second {
		return 0
	}
	if elapsed < slots[n] {
		return slots[n] - elapsed
	}
	// Let a paced keyframe finish. A lone fragment must not disable recovery.
	if last := p.wire.lastPacket.Load(); last > 0 {
		if remaining := 180*time.Millisecond - time.Duration(micros-last)*time.Microsecond; remaining > 0 {
			return remaining
		}
	}
	// A scheduled check is not a sent PLI. Maintain the opening time limit,
	// including when the receiver is missing or RTCP is not yet writable.
	if age := p.ago(&p.wire.lastRefresh); age >= 0 && age < 250 {
		return time.Duration(250-age) * time.Millisecond
	}
	for _, r := range p.pc.GetReceivers() {
		track := r.Track()
		if track == nil || track.Kind() != w.RTPCodecTypeVideo || track.SSRC() == 0 {
			continue
		}
		if p.planner.frames.Load() == 0 && !p.CaptureFailed() {
			if p.requestRefreshFor(int64(track.SSRC())) {
				p.vid.openingChecks.CompareAndSwap(n, n+1)
				if n+1 >= uint32(len(slots)) {
					return 0
				}
				return max(250*time.Millisecond, slots[n+1]-elapsed)
			}
		}
		break
	}
	return 100 * time.Millisecond
}

func (p *Link) readVideo(ms int, timed bool) ([]byte, error) {
	now := time.Now()
	deadline := now.Add(time.Duration(ms) * time.Millisecond)
	for {
		wait := deadline.Sub(now)
		recheck := p.motionDeadline(now)
		if opening := p.openingDeadline(now); opening > 0 && (recheck <= 0 || opening < recheck) {
			recheck = opening
		}
		split := recheck > 0 && recheck < wait
		if split {
			wait = recheck
		}
		select {
		case b := <-p.vid.packets:
			if !timed {
				return b.data, nil
			}
			out := make([]byte, 16, 16+len(b.data))
			binary.BigEndian.PutUint64(out, uint64(b.ready.Sub(b.first).Microseconds()))
			binary.BigEndian.PutUint64(out[8:], uint64(time.Since(b.ready).Microseconds()))
			return append(out, b.data...), nil
		case <-p.done:
			return nil, errors.New("closed")
		case <-time.After(wait):
			now = time.Now()
			if !split || !now.Before(deadline) {
				return []byte{0}, nil
			}
		}
	}
}
