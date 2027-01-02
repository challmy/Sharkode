package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"sharkode/peer"
	"strings"
	"testing"
	"time"
)

func TestDirectPreviewToWindows(t *testing.T) {
	viewer, e := peer.NewLink("", "")
	if e != nil {
		t.Fatal(e)
	}
	defer viewer.Close()
	offer, e := viewer.Offer()
	if e != nil {
		t.Fatal(e)
	}
	host := newHost(&testDesktop{})
	s := new(peerSession)
	defer s.stop()
	args, _ := json.Marshal(map[string]string{"_0": uuid(), "_1": offer})
	r := s.signal(context.Background(), host, "https://127.0.0.1", map[string]json.RawMessage{"peerOffer": args})
	if r["state"] == nil {
		t.Fatal(r)
	}
	answer := r["state"].(object)["_0"].(object)["peerAnswer"].(string)
	if e = viewer.Accept(answer); e != nil || !viewer.Ready(5000) {
		t.Fatal("connect", e)
	}
	if e = viewer.Send([]byte(`{"window":{"_0":"test"}}`)); e != nil {
		t.Fatal(e)
	}
	raw, e := viewer.Read(3000)
	if e != nil || !strings.Contains(string(raw), "c2NyZWVuLWJ5dGVz") {
		t.Fatal("missing direct preview", e)
	}
	if e = viewer.OpenInput(); e != nil {
		t.Fatal(e)
	}
	until := time.Now().Add(3 * time.Second)
	for !viewer.InputReady() && time.Now().Before(until) {
		time.Sleep(time.Millisecond * 5)
	}
	var result struct {
		State struct {
			Value struct{ Frame struct{ ID string } } `json:"_0"`
		}
	}
	if e = json.Unmarshal(raw, &result); e != nil {
		t.Fatal(e)
	}
	aid := uuid()
	action, _ := json.Marshal(object{"id": aid, "instance": host.instance, "frame": result.State.Value.Frame.ID, "gesture": object{"click": object{"_0": 0.5, "_1": 0.5}}})
	if e = viewer.SendInput(action); e != nil {
		t.Fatal(e)
	}
	ack, e := viewer.ReadInput(2000)
	if e != nil || !strings.Contains(string(ack), aid) || strings.Contains(string(ack), "reason") {
		t.Fatal(string(ack), e)
	}
	s.Lock()
	s.expires = time.Now().Add(-time.Second)
	s.Unlock()
	_ = viewer.Send([]byte(`{"screen":{}}`))
	if _, e = viewer.Read(2000); e == nil {
		t.Fatal("expired lease served frame")
	}
}

type switchTestDesktop struct {
	testDesktop
	video []byte
}

func (*switchTestDesktop) videoReady() bool { return true }
func (*switchTestDesktop) pointerSample(screenContext) object {
	return object{"x": 0.25, "y": 0.75, "shape": "text"}
}

func (d *switchTestDesktop) runVideo(ctx context.Context, target string, push func(screenContext, []byte, [][]byte) error) error {
	for ctx.Err() == nil {
		err := decodeFLV(bytes.NewReader(d.video), func(b []byte, sets [][]byte) error {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(4 * time.Millisecond):
			}
			return push(screenContext{at: time.Now(), title: target}, b, sets)
		})
		if err != io.EOF {
			return err
		}
	}
	return ctx.Err()
}

func TestSwitchVideoWithoutSecondOffer(t *testing.T) {
	source, err := os.ReadFile("testdata/avc.flv")
	if err != nil {
		t.Fatal(err)
	}
	host := newHost(&switchTestDesktop{video: source})
	viewer, err := peer.NewLink("", "")
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.Close()
	if err = viewer.EnableVideoReceiver(); err != nil {
		t.Fatal(err)
	}
	offer, err := viewer.Offer()
	if err != nil {
		t.Fatal(err)
	}
	session := new(peerSession)
	defer session.stop()
	args, _ := json.Marshal(object{"_0": uuid(), "_1": offer})
	response := session.signal(context.Background(), host, "https://127.0.0.1", map[string]json.RawMessage{"peerOffer": args})
	state := response["state"].(object)["_0"].(object)
	if state["switchesVideoWindow"] != true || state["backgroundHold"] != true {
		t.Fatal("missing capability")
	}
	if err = viewer.Accept(state["peerAnswer"].(string)); err != nil || !viewer.Ready(5000) {
		t.Fatal("connect", err)
	}
	last := ""
	for _, target := range []string{"A", "B", "A"} {
		token := uuid()
		selectWindow, _ := json.Marshal(mediaRequest{MediaWindow: target, Selection: token, LocalPointer: target == "B"})
		if err = viewer.Send(selectWindow); err != nil {
			t.Fatal(err)
		}
		deadline := time.Now().Add(3 * time.Second)
		for {
			if time.Now().After(deadline) {
				t.Fatal("no matching frame", target)
			}
			packet, err := viewer.ReadVideo(500)
			if err != nil {
				t.Fatal(err)
			}
			if len(packet) < 4 {
				continue
			}
			n := int(binary.BigEndian.Uint32(packet))
			if n > len(packet)-4 {
				t.Fatal("invalid frame")
			}
			var snap struct {
				VideoSelection string
				Frame          struct {
					ID, Target       string
					Pointer          object
					AVCParameterSets [][]byte
				}
			}
			if err = json.Unmarshal(packet[4:4+n], &snap); err != nil {
				t.Fatal(err)
			}
			if snap.VideoSelection != token {
				continue
			}
			if (target == "B") != (snap.Frame.Pointer != nil) || (target == "B" && snap.Frame.Pointer["x"] != 0.25) {
				t.Fatal("cursor negotiation leaked across selections")
			}
			if snap.Frame.Target != target || len(snap.Frame.AVCParameterSets) == 0 {
				t.Fatal("wrong window or missing keyframe")
			}
			if last != "" {
				action, _ := json.Marshal(object{"_0": object{"id": uuid(), "frame": last, "instance": host.instance, "gesture": object{"click": object{"_0": 0.5, "_1": 0.5}}}})
				if host.handle(map[string]json.RawMessage{"control": action})["rejected"] == nil {
					t.Fatal("old frame accepted click")
				}
			}
			if last == "" {
				session.Lock()
				id := session.id
				session.Unlock()
				ticket := uuid()
				pause, _ := json.Marshal(mediaRequest{MediaWindow: target, Selection: ticket, HoldSeconds: 300})
				if err := viewer.Send(pause); err != nil {
					t.Fatal(err)
				}
				var held bool
				for i := 0; i < 100; i++ {
					session.Lock()
					held = session.holdTicket == ticket && session.expires.IsZero()
					session.Unlock()
					if held {
						break
					}
					time.Sleep(10 * time.Millisecond)
				}
				if !held {
					t.Fatal("not held")
				}
				if err := viewer.Send([]byte(`{"rpc":{"windows":{}}}`)); err != nil {
					t.Fatal(err)
				}
				renew := func(id string) bool {
					a, _ := json.Marshal(object{"_0": id})
					return session.signal(context.Background(), host, "https://127.0.0.1", map[string]json.RawMessage{"peerLease": a})["state"] != nil
				}
				if renew(id) || renew(uuid()) {
					t.Fatal("old or unknown grant accepted")
				}
				for {
					b, err := viewer.ReadVideo(100)
					if err != nil {
						t.Fatal(err)
					}
					if len(b) < 4 {
						break
					}
					if time.Now().After(deadline) {
						t.Fatal("video continued")
					}
				}
				if !renew(ticket) || renew(ticket) {
					t.Fatal("invalid resume grant")
				}
			}
			last = snap.Frame.ID
			break
		}
	}
}

func TestPendingOfferDoesNotInterruptOwner(t *testing.T) {
	h := newHost(&testDesktop{})
	s := new(peerSession)
	defer s.stop()
	start := func() (*peer.Link, string, string) {
		v, e := peer.NewLink("", "")
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(v.Close)
		offer, e := v.Offer()
		if e != nil {
			t.Fatal(e)
		}
		id := uuid()
		raw, _ := json.Marshal(object{"_0": id, "_1": offer})
		r := s.signal(context.Background(), h, "https://127.0.0.1", map[string]json.RawMessage{"peerOffer": raw})
		if r["state"] == nil {
			t.Fatalf("offer failed: %v", r)
		}
		return v, id, r["state"].(object)["_0"].(object)["peerAnswer"].(string)
	}
	display := func(v *peer.Link) {
		if err := v.Send([]byte(`{"window":{"_0":"test"}}`)); err != nil {
			t.Fatal(err)
		}
		frame, err := v.Read(2000)
		if err != nil || !bytes.Contains(frame, []byte("c2NyZWVuLWJ5dGVz")) {
			t.Fatal("lost display", err)
		}
	}
	a, id, answer := start()
	if a.Accept(answer) != nil || !a.Ready(4000) {
		t.Fatal("first handshake")
	}
	display(a)
	_, _, _ = start() // no answer delivered to the viewer
	display(a)
	s.Lock()
	old, stale, owned := s.p, s.pending, s.id == id
	s.Unlock()
	if !owned || stale == nil || s.valid(stale) {
		t.Fatal("inactive link got control")
	}
	b, _, answer := start()
	if b.Accept(answer) != nil || !b.Ready(4000) {
		t.Fatal("second handshake")
	}
	display(b)
	if s.valid(old) || s.valid(stale) {
		t.Fatal("retired link can control")
	}
	_, _, _ = start()
	s.stop()
	s.Lock()
	defer s.Unlock()
	if s.pending != nil || s.p != nil || !s.stopped {
		t.Fatal("lease survived shutdown")
	}
}

func TestRecoveryGate(t *testing.T) {
	var r videoRecovery
	now := time.Now()
	if !r.allow(now, false, false) || r.allow(now, false, true) || r.allow(now.Add(100*time.Millisecond), false, true) {
		t.Fatal("delta forwarded after PLI")
	}
	if !r.allow(now.Add(125*time.Millisecond), true, false) || !r.allow(now.Add(130*time.Millisecond), false, true) {
		t.Fatal("PLI storm")
	}
	if r.allow(now.Add(time.Second), false, true) || !r.allow(now.Add(1400*time.Millisecond), false, false) {
		t.Fatal("unbounded suppression")
	}
}

func TestHeldTransportDeadline(t *testing.T) {
	h := newHost(&testDesktop{})
	for _, seconds := range []int{-1, 0, 1, 29, 30, 60, 61, 180, 300, 301, 3600} {
		p := new(peer.Link)
		id, ticket := uuid(), uuid()
		s := &peerSession{p: p, id: id, expires: time.Now().Add(15 * time.Second)}
		at := time.Now()
		accepted := s.park(p, mediaRequest{Selection: ticket, HoldSeconds: seconds})
		allowed := seconds == 30 || seconds == 60 || seconds == 180 || seconds == 300
		if accepted != allowed {
			t.Fatalf("hold %d accepted=%v", seconds, accepted)
		}
		if !accepted {
			continue
		}
		duration := time.Duration(seconds) * time.Second
		if s.holdUntil.Before(at.Add(duration)) || s.holdUntil.After(time.Now().Add(duration)) || s.valid(p) || !s.alive(p) {
			t.Fatal("grant or deadline")
		}
		if s.park(p, mediaRequest{Selection: uuid(), HoldSeconds: 300}) {
			t.Fatal("extended by duplicate pause")
		}
		s.holdUntil = time.Now().Add(-time.Millisecond)
		data, _ := json.Marshal(object{"_0": ticket})
		if s.alive(p) || s.signal(context.Background(), h, "https://127.0.0.1", map[string]json.RawMessage{"peerLease": data})["state"] != nil {
			t.Fatal("expired transport revived")
		}
	}
}
