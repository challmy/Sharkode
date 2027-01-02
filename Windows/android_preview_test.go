package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/jpeg"
	"net"
	"os"
	"testing"
	"time"
)

// No panel window is exposed. Exercise the real session and capture dispatcher
// with an unavailable video encoder and a synthetic Windows desktop.
type androidDesktop struct{ testDesktop }

func (*androidDesktop) windows(windowListMode) []windowTarget {
	return []windowTarget{{ID: "1/a", Title: "Editor", App: "Editor", Minimized: true}, {ID: "2/b", App: "UntitledApp", Title: "UntitledApp"}}
}
func (*androidDesktop) reveal(id string) error {
	if id != "1/a" {
		return errors.New("wrong restore target")
	}
	return nil
}
func (*androidDesktop) captureWindow(string) ([]byte, screenContext, string, error) {
	return nil, screenContext{}, "", errors.New("目标窗口已关闭或最小化。请恢复窗口或重新选择。")
}
func (*androidDesktop) capture() ([]byte, screenContext, string, error) {
	var jpg bytes.Buffer
	err := jpeg.Encode(&jpg, image.NewRGBA(image.Rect(0, 0, 320, 180)), nil)
	return jpg.Bytes(), screenContext{width: 320, height: 180, at: time.Now()}, "QA", err
}

func TestAndroidPreviewRequests(t *testing.T) {
	h := newHost(&androidDesktop{})
	p := profile{}
	for _, tc := range []struct {
		request string
		ok      bool
	}{
		{`{"status":{}}`, true},
		{`{"videoWindow":{"_0":"$main-display","_1":0}}`, false},
		{`{"window":{"_0":"old-window"}}`, false},
		{`{"screen":{}}`, true},
	} {
		var req map[string]json.RawMessage
		if err := json.Unmarshal([]byte(tc.request), &req); err != nil {
			t.Fatal(err)
		}
		got, err := p.execute(context.Background(), h, new(peerSession), req)
		if err != nil || (got["state"] != nil) != tc.ok {
			t.Fatal(tc.request, err, got)
		}
	}
	h.setAllowed(false)
	if h.handle(map[string]json.RawMessage{"screen": json.RawMessage("{}")})["rejected"] == nil {
		t.Fatal("paused capture")
	}
}

type unavailableVideoDesktop struct{ androidDesktop }

func (*unavailableVideoDesktop) videoReady() bool { return true }
func (*unavailableVideoDesktop) runVideo(context.Context, string, func(screenContext, []byte, [][]byte) error) error {
	return errors.New("simulated encoder failure")
}

// Optional loopback signalling bridge, used only by Tests/AndroidPeer/windows.sh.
func TestAndroidEmulatorBridge(t *testing.T) {
	if os.Getenv("SHARKODE_WINDOWS_PREVIEW_QA") != "1" {
		t.Skip("requires Android emulator")
	}
	l, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 27959})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	l.SetDeadline(time.Now().Add(55 * time.Second))
	h := newHost(&androidDesktop{})
	if os.Getenv("SHARKODE_ENCODER_FAILURE") == "1" {
		h = newHost(&unavailableVideoDesktop{})
	}
	roaming := os.Getenv("SHARKODE_ENCODER_FAILURE") == "3"
	if roaming {
		movie, e := os.ReadFile("avc.flv")
		if e != nil {
			t.Fatal(e)
		}
		h = newHost(&switchTestDesktop{video: movie})
	}
	updates := 0
	offers := 0
	restores := 0
	session := new(peerSession)
	defer session.stop()
	t.Log("bridge ready")
	for {
		c, err := l.Accept()
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(10 * time.Second))
		var req map[string]json.RawMessage
		if err = json.NewDecoder(c).Decode(&req); err != nil {
			c.Close()
			t.Fatal(err)
		}
		if req["revealWindow"] != nil {
			restores++
		}
		if req["done"] != nil {
			if roaming && (offers != 2 || updates < 2) {
				t.Fatalf("handoff offers=%d candidate updates=%d", offers, updates)
			}
			if !roaming && restores != 1 {
				t.Fatalf("expected one restore, got %d", restores)
			}
			if os.Getenv("SHARKODE_ENCODER_FAILURE") == "1" && offers != 2 {
				t.Fatalf("expected push and still peers, got %d", offers)
			}
			if err := json.NewEncoder(c).Encode(object{"done": true}); err != nil {
				t.Fatal(err)
			}
			c.Close()
			return
		}
		if req["peerOffer"] != nil {
			offers++
		}
		if req["peerCandidates"] != nil {
			updates++
		}
		var response object
		if req["peerOffer"] != nil || req["peerLease"] != nil || req["peerCandidates"] != nil {
			response = session.signal(context.Background(), h, "https://127.0.0.1", req)
		} else {
			response = h.handle(req)
		}
		err = json.NewEncoder(c).Encode(response)
		c.Close()
		if err != nil {
			t.Fatal(err)
		}
	}
}
