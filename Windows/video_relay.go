package main

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/json"
	"errors"
	"github.com/gorilla/websocket"
	"howett.net/plist"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Called under the session mutex. Older viewers never send seen.
type relayWindow struct {
	pending    []float64
	last, seen float64
	waitingKey bool
	budget     relayBudget
}

func (w *relayWindow) ack(t float64) {
	if !(t > w.seen && t <= w.last) {
		return
	}
	for i, v := range w.pending {
		if v == t {
			w.budget.observe(time.Since(sampleClock).Seconds(), t)
			w.seen = t
			w.pending = w.pending[i+1:]
			return
		}
	}
}
func (w *relayWindow) allow(t float64, key bool) bool {
	if w.seen > 0 && len(w.pending) >= 16 {
		w.waitingKey = true
		return false
	}
	if w.waitingKey && !key {
		return false
	}
	w.waitingKey = false
	if len(w.pending) >= 128 {
		w.pending = w.pending[1:]
	}
	w.pending = append(w.pending, t)
	w.last = t
	return true
}

type relayPacket struct {
	ID   string `plist:"id"`
	Data []byte `plist:"data"`
}

type relayCaptureKey struct{}

// Filter before encoding so every AVC reference still reaches the viewer.
// Keep a periodic frame for input token renewal, even with a static desktop.
func relayFilter(fps int) string {
	return "format=yuv420p,mpdecimate=hi=0:lo=0:frac=0:max=" + strconv.Itoa(fps-1) + ",format=nv12"
}

func (p profile) relayVideo(parent context.Context, h *host, s *peerSession, req json.RawMessage) object {
	var args struct {
		Quality      string `json:"quality"`
		LocalPointer bool   `json:"localPointer"`
		Target       string `json:"_0"`
		Session      string `json:"_1"`
	}
	if json.Unmarshal(req, &args) != nil || len(args.Session) != 36 || strings.ContainsAny(args.Session, "/?#") {
		return reject("无效请求。")
	}
	status := h.handle(map[string]json.RawMessage{"status": json.RawMessage("{}")})
	if status["state"] == nil {
		return status
	}
	d, ok := h.desktop.(videoDesktop)
	if !ok || !d.videoReady() {
		return reject("视频连接未就绪。")
	}
	block, e := aes.NewCipher(p.Key)
	if e != nil {
		return reject("无效请求。")
	}
	box, e := cipher.NewGCM(block)
	if e != nil {
		return reject("无效请求。")
	}
	u, e := url.Parse(p.endpoint())
	if e != nil || u.Scheme != "https" {
		return reject("无效请求。")
	}
	u.Scheme = "wss"
	u.Path = "/v1/preview/" + strings.ToLower(p.Device) + "/" + strings.ToLower(args.Session) + "/host"
	ctx, cancel := context.WithCancel(parent)
	s.Lock()
	if s.relayCancel != nil {
		s.relayCancel()
	}
	s.relayCancel = cancel
	s.Unlock()
	go func() {
		defer cancel()
		conn, handshake, e := websocket.DefaultDialer.DialContext(ctx, u.String(), http.Header{"Authorization": {"Bearer " + p.Token}, "X-Sharkode-Meter": {"1"}, "X-Sharkode-Client": {"Windows/" + releaseVersion + "/" + releaseBuild}, "X-Sharkode-Peer": {"yes"}, "X-Sharkode-Encoder": {localEncoder.status()}})
		if e != nil {
			return
		}
		defer conn.Close()
		conn.SetReadLimit(32768)
		go func() { <-ctx.Done(); conn.Close() }()
		var mu sync.Mutex
		var window relayWindow
		var writeMu sync.Mutex
		ids := map[string]time.Time{}
		aad := func(id, role string) []byte {
			return []byte(strings.ToLower(p.Device) + "/" + strings.ToLower(id) + "/preview/" + strings.ToUpper(args.Session) + "/" + role)
		}
		send := func(message object) error {
			plain, e := plist.Marshal(message, plist.BinaryFormat)
			if e != nil {
				return e
			}
			id := uuid()
			iv := make([]byte, box.NonceSize())
			if _, e = rand.Read(iv); e != nil {
				return e
			}
			raw, e := plist.Marshal(relayPacket{id, box.Seal(iv, iv, plain, aad(id, "host"))}, plist.BinaryFormat)
			if e != nil {
				return e
			}
			writeMu.Lock()
			defer writeMu.Unlock()
			conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
			return conn.WriteMessage(websocket.BinaryMessage, raw)
		}
		go func() {
			defer cancel()
			for {
				conn.SetReadDeadline(time.Now().Add(15 * time.Second))
				_, raw, e := conn.ReadMessage()
				if e != nil {
					return
				}
				var env relayPacket
				if _, e = plist.Unmarshal(raw, &env); e != nil || len(env.Data) < box.NonceSize()+box.Overhead() {
					return
				}
				plain, e := box.Open(nil, env.Data[:box.NonceSize()], env.Data[box.NonceSize():], aad(env.ID, "viewer"))
				if e != nil {
					return
				}
				var msg map[string]map[string]any
				if _, e = plist.Unmarshal(plain, &msg); e != nil {
					return
				}
				if t, ok := msg["seen"]["_0"].(float64); ok {
					mu.Lock()
					window.ack(t)
					mu.Unlock()
					continue
				}
				v, ok := msg["input"]
				if !ok {
					continue
				}
				data, _ := json.Marshal(v)
				var ac struct {
					Action struct {
						ID, Frame string
						Gesture   map[string]json.RawMessage
					} `json:"_0"`
				}
				if json.Unmarshal(data, &ac) != nil {
					return
				}
				a := ac.Action
				mu.Lock()
				at, found := ids[strings.ToLower(a.Frame)]
				mu.Unlock()
				ack := object{"_0": a.ID}
				projected := args.LocalPointer && (a.Gesture["secondaryClick"] != nil || a.Gesture["padDouble"] != nil || a.Gesture["padWheel"] != nil)
				if found && time.Since(at) < 5*time.Second && len(a.Gesture) == 1 && (projected || a.Gesture["padRelative"] != nil || a.Gesture["pointerMove"] != nil || a.Gesture["click"] != nil || a.Gesture["scrollPixels"] != nil) {
					out := h.handle(map[string]json.RawMessage{"control": data})
					if r, ok := out["rejected"].(object); ok {
						ack["_1"] = r["_0"]
					}
				} else {
					ack["_1"] = "请在新画面上操作。"
				}
				if send(object{"receipt": ack}) != nil {
					return
				}
			}
		}()
		auto := args.Quality == "" || args.Quality == "auto"
		for ctx.Err() == nil {
			mu.Lock()
			economy := auto && handshake.Header.Get("X-Sharkode-Relay-Profile") == "economy"
			low := economy || (auto && window.budget.low)
			mu.Unlock()
			video := (mediaRequest{LocalPointer: args.LocalPointer, Quality: args.Quality, CompactVideo: true, PaceVideo: true}).videoContext(context.WithValue(ctx, relayCaptureKey{}, true))
			if auto {
				video = context.WithValue(video, qualityKey{}, "relay-auto")
			}
			if low {
				video = context.WithValue(video, qualityKey{}, "relay-low")
			}
			reconfigure := false
			_ = h.streamVideo(video, args.Target, func() bool { return ctx.Err() == nil }, func(snap object, b []byte, sets [][]byte, t float64) error {
				frame, ok := snap["frame"].(object)
				if !ok {
					return errors.New("missing frame")
				}
				frame["avcPayload"] = b
				mu.Lock()
				if auto && !economy && low != window.budget.low {
					mu.Unlock()
					reconfigure = true
					return context.Canceled
				}
				if !window.allow(t, len(sets) > 0) {
					stalled := t-window.last > 5
					mu.Unlock()
					if stalled {
						return errors.New("relay acknowledgement timeout")
					}
					return nil
				}
				for k, at := range ids {
					if time.Since(at) > 5*time.Second {
						delete(ids, k)
					}
				}
				ids[strings.ToLower(frame["id"].(string))] = time.Now()
				mu.Unlock()
				err := send(object{"frames": object{"_0": snap}})
				if err == nil {
					h.recordVideoPath("服务器中继")
				}
				return err
			})
			if !reconfigure {
				return
			}
		}
	}()
	return status
}

// Require persistent congestion before switching. Ignore isolated spikes
// and keep a longer recovery interval to avoid cycling the encoder.
type relayBudget struct {
	low            bool
	since, changed float64
}

func (b *relayBudget) observe(now, stamp float64) {
	delay := now - stamp
	if now-b.changed < 5 && b.changed > 0 || !b.low && delay < 0.25 || b.low && delay > 0.14 {
		b.since = 0
		return
	}
	if b.since == 0 {
		b.since = now
		return
	}
	if now-b.since < 1 || b.low && now-b.since < 8 {
		return
	}
	b.low = !b.low
	b.changed = now
	b.since = 0
}
