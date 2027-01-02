package peer

import (
	"bytes"
	"testing"
	"time"
)

func TestMicDirect(t *testing.T) {
	v, e := NewLink("", "")
	if e != nil {
		t.Fatal(e)
	}
	defer v.Close()
	h, e := NewLink("", "")
	if e != nil {
		t.Fatal(e)
	}
	defer h.Close()
	if e = v.EnableVideoReceiver(); e != nil {
		t.Fatal(e)
	}
	o, e := v.Offer()
	if e != nil {
		t.Fatal(e)
	}
	a, e := h.Answer(o)
	if e != nil {
		t.Fatal(e)
	}
	if e = v.Accept(a); e != nil || !v.Ready(5000) {
		t.Fatal("connect", e)
	}
	if v.OpenMic() != nil || v.OpenInput() != nil {
		t.Fatal("open")
	}
	for i := 0; i < 200 && !(v.MicReady() && h.MicReady() && v.InputReady() && h.InputReady()); i++ {
		time.Sleep(10 * time.Millisecond)
	}
	if v.SendMic(make([]byte, 701)) == nil {
		t.Fatal("accepted oversized")
	}
	for i := 0; i < 50; i++ {
		b := bytes.Repeat([]byte{byte(i)}, 657)
		if v.SendMic(b) != nil {
			t.Fatal("send")
		}
		if v.SendInput([]byte("click")) != nil {
			t.Fatal("control")
		}
		if d, e := h.ReadMic(500); e != nil || !bytes.Equal(d, b) {
			t.Fatal("mic", i)
		}
		if d, e := h.ReadInput(500); e != nil || string(d) != "click" {
			t.Fatal("input", i)
		}
		if h.SendMic(b[:17]) != nil {
			t.Fatal("ack")
		}
		if d, e := v.ReadMic(500); e != nil || !bytes.Equal(d, b[:17]) {
			t.Fatal("ack read")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// Simulate the initial UI stall when a remote speech session opens.
func TestPilotMicInitialBurst(t *testing.T) {
	v, _ := NewLink("", "")
	h, _ := NewLink("", "")
	defer v.Close()
	defer h.Close()
	o, e := v.Offer()
	if e != nil {
		t.Fatal(e)
	}
	a, e := h.Answer(o)
	if e != nil {
		t.Fatal(e)
	}
	if v.Accept(a) != nil || !v.Ready(5000) {
		t.Fatal("no peer")
	}
	if e := v.OpenVoiceMic(); e != nil {
		t.Fatal(e)
	}
	for i := 0; i < 150 && (!v.MicReady() || !h.MicReady()); i++ {
		time.Sleep(10 * time.Millisecond)
	}
	for i := 0; i < 18; i++ {
		b := make([]byte, 661)
		b[0] = 28
		b[20] = byte(i)
		if e := v.SendMic(b); e != nil {
			t.Fatal(e)
		}
		time.Sleep(20 * time.Millisecond)
	}
	for i := 0; i < 18; i++ {
		b, e := h.ReadMic(500)
		if e != nil || len(b) != 661 {
			t.Fatalf("frame %d missing", i)
		}
		if b[20] != byte(i) {
			t.Fatalf("expected frame %d, received %d", i, b[20])
		}
	}
}

func TestSkyHandshake(t *testing.T) {
	v, e := NewLink("", "")
	if e != nil {
		t.Fatal(e)
	}
	defer v.Close()
	h, e := NewLink("", "")
	if e != nil {
		t.Fatal(e)
	}
	defer h.Close()
	o, e := v.Offer()
	if e != nil {
		t.Fatal(e)
	}
	a, e := h.Answer(o)
	if e != nil {
		t.Fatal(e)
	}
	if v.Accept(a) != nil || !v.Ready(5000) || v.OpenMic() != nil {
		t.Fatal("connect")
	}
	for i := 0; i < 200 && (!v.MicReady() || !h.MicReady()); i++ {
		time.Sleep(10 * time.Millisecond)
	}
	id := bytes.Repeat([]byte{55}, 16)
	msg := func(k byte) []byte { return append([]byte{k}, id...) }
	exchange := func(from, to *Link, b []byte) {
		t.Helper()
		if e := from.SendMic(b); e != nil {
			t.Fatal(e)
		}
		if got, e := to.ReadMic(500); e != nil || !bytes.Equal(got, b) {
			t.Fatalf("type %d reply len %d err %v", b[0], len(got), e)
		}
	}
	exchange(v, h, msg(1))
	exchange(h, v, msg(2))
	if !v.voice.numbered.Load() {
		t.Fatal("v2 negotiation missing")
	}
	for i := range 4 {
		exchange(v, h, append(msg(8), bytes.Repeat([]byte{byte(i)}, 640)...))
	}
	if v.voice.sequence != 4 {
		t.Fatal("not numbered")
	}
	exchange(v, h, msg(3))
	exchange(v, h, append(msg(28), make([]byte, 644)...))
}
func TestSkyJitterBuffer(t *testing.T) {
	var tx, rx voiceTransport
	now := time.Now()
	raw := make([]byte, 657)
	raw[0] = 8
	if len(tx.encode(raw)) != 657 {
		t.Fatal("old host")
	}
	tx.numbered.Store(true)
	rx.active = true
	for i := range 12 {
		raw[17] = byte(i)
		packet := tx.encode(raw)
		if i == 2 {
			continue
		}
		rx.push(packet, now)
		rx.push(packet, now)
	}
	if len(rx.frames) != 8 || rx.expected != 12 {
		t.Fatal("duplicate, loss or backlog")
	}
	for i := range 8 {
		if b, _ := rx.pop(now); b != nil {
			t.Fatal("unpaced burst")
		}
		now = now.Add(20 * time.Millisecond)
		b, _ := rx.pop(now)
		if len(b) != 657 || b[17] != byte(i+4) {
			t.Fatal("bad sample", i)
		}
	}
	rx.push(raw, now)
	if len(rx.frames) > 0 {
		t.Fatal("legacy replay")
	}
	rx.push(tx.encode(raw), now)
	rx.receive(nil, append([]byte{3}, make([]byte, 16)...), now)
	if len(rx.frames) > 0 {
		t.Fatal("speech after stop")
	}
	rx.active = true
	rx.push(raw, now)
	if b, _ := rx.pop(now.Add(25 * time.Millisecond)); !bytes.Equal(b, raw) {
		t.Fatal("legacy phone")
	}
	rx.push(raw, now)
	if b, _ := rx.pop(now.Add(time.Second)); b != nil {
		t.Fatal("stale speech")
	}
}
