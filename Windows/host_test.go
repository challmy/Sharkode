package main

import (
	"encoding/json"
	"errors"
	"os"
	"testing"
	"time"
)

type testDesktop struct{ calls int }

func (d *testDesktop) windows(windowListMode) []windowTarget {
	return []windowTarget{{ID: "test", App: "Test", Title: "Test window"}}
}
func (d *testDesktop) captureWindow(id string) ([]byte, screenContext, string, error) {
	if id != "test" {
		return nil, screenContext{}, "", errors.New("closed window")
	}
	data, ctx, title, err := d.capture()
	ctx.pinned = id
	return data, ctx, title, err
}
func (d *testDesktop) capture() ([]byte, screenContext, string, error) {
	return []byte("screen-bytes"), screenContext{width: 640, height: 480, window: 1, at: time.Now()}, "Test window", nil
}
func (d *testDesktop) control(g map[string]json.RawMessage, c screenContext) error {
	if raw := g["click"]; raw != nil {
		x, y, _, err := coordinates(raw, c, 10)
		if err != nil || x != 319 || y != 239 {
			return errors.New("bad click")
		}
	} else if raw := g["type"]; raw != nil {
		var v struct {
			Text  string `json:"_0"`
			Enter bool   `json:"_1"`
		}
		if json.Unmarshal(raw, &v) != nil || v.Text != "中文 🚀" || !v.Enter {
			return errors.New("bad text")
		}
	} else {
		return errors.New("unexpected gesture")
	}
	d.calls++
	return nil
}
func TestInputBounds(t *testing.T) {
	_, _, _, err := coordinates([]byte(`{"_0":1.1,"_1":0}`), screenContext{width: 100, height: 100}, 10)
	if err == nil {
		t.Fatal("click outside shared display accepted")
	}
}

// Export only synthetic QR fixtures when the cross-platform decoder test requests them.
func TestBindingCode(t *testing.T) {
	payload := "sharkode://example.test:443?device=cd045617-fae2-4080-a045-fdcb99982106&claim=abcdefghijklmnopqrstuvwxyz0123456789ABCDE#bW9jayBrZXkgdXNlZCBmb3IgdmlzdWFsIHRlc3RzISE="
	raw, err := bindingCode(payload)
	if err != nil {
		t.Fatal(err)
	}
	if len(raw) < 100 {
		t.Fatal("empty QR image")
	}
	if path := os.Getenv("PULSE_TEST_QR"); path != "" {
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWindowClickAndRepeatedSend(t *testing.T) {
	d := &testDesktop{}
	h := newHost(d)
	window := h.handle(map[string]json.RawMessage{"window": json.RawMessage(`{"_0":"test"}`)})
	snapshot := window["state"].(object)["_0"].(object)
	frame := snapshot["frame"].(object)["id"].(string)
	click := uuid()
	control := func(id, focus string, gesture object) object {
		payload, err := json.Marshal(object{"_0": object{"id": id, "frame": frame, "instance": h.instance, "gesture": gesture, "focus": focus}})
		if err != nil {
			t.Fatal(err)
		}
		return h.handle(map[string]json.RawMessage{"control": payload})
	}
	if r := control(click, "", object{"click": object{"_0": 0.5, "_1": 0.5}}); r["state"] == nil {
		t.Fatal(r)
	}
	id := uuid()
	for range 2 {
		r := control(id, click, object{"type": object{"_0": "中文 🚀", "_1": true}})
		if r["state"] == nil {
			t.Fatal(r)
		}
	}
	if d.calls != 2 {
		t.Fatalf("expected one click and one insertion, got %d", d.calls)
	}
}

func TestProductionEndpointMigration(t *testing.T) {
	for _, host := range []string{"192.0.2.45", "preview.example.invalid", "gateway.example.invalid", "legacy.example.invalid"} {
		for _, suffix := range []string{"", ":443"} {
			p := profile{Server: "https://" + host + suffix}
			link := p.link()
			if p.endpoint() != "https://gateway.example.invalid" || link.Hostname() != "gateway.example.invalid" {
				t.Fatal(host, suffix)
			}
		}
	}
	for _, other := range []string{"https://example.test", "https://192.0.2.45:8443"} {
		if (profile{Server: other}).endpoint() != other {
			t.Fatal(other)
		}
	}
}

type slowDesktop struct {
	testDesktop
	entered, finish chan struct{}
}

func (d *slowDesktop) capture() ([]byte, screenContext, string, error) {
	close(d.entered)
	<-d.finish
	return d.testDesktop.capture()
}
func TestSlowCaptureDoesNotBlockInputOrSurviveRevocation(t *testing.T) {
	d := &slowDesktop{entered: make(chan struct{}), finish: make(chan struct{})}
	h := newHost(d)
	frame := uuid()
	h.frames[frame] = screenContext{width: 640, height: 480, at: time.Now()}
	result := make(chan object, 1)
	go func() { result <- h.handle(map[string]json.RawMessage{"screen": []byte("{}")}) }()
	<-d.entered
	payload, _ := json.Marshal(object{"_0": object{"instance": h.instance, "id": uuid(), "frame": frame, "gesture": object{"click": object{"_0": 0.5, "_1": 0.5}}}})
	done := make(chan bool, 1)
	go func() {
		ok := h.handle(map[string]json.RawMessage{"control": payload})["state"] != nil
		h.setAllowed(false)
		done <- ok
	}()
	select {
	case ok := <-done:
		if !ok {
			t.Fatal("input rejected")
		}
	case <-time.After(time.Second):
		close(d.finish)
		t.Fatal("input blocked by capture")
	}
	close(d.finish)
	if (<-result)["rejected"] == nil {
		t.Fatal("stale capture published")
	}
}
