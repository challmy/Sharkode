package main

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
)

type extraDesktop struct {
	testDesktop
	scans, reads int
}

func (d *extraDesktop) windows() []windowTarget {
	d.scans++
	return []windowTarget{{ID: "10/a", Title: "Chat", App: "Antigravity IDE"}, {ID: "11/b", Title: "private", App: "notepad"}}
}
func (d *extraDesktop) gravitySummaries() []object {
	return []object{gravityRow("private-id", "Example", "摘要", 1)}
}
func (d *extraDesktop) canvasVisible(ctx context.Context, w windowTarget) (string, error) {
	d.reads++
	if w.ID != "10/a" {
		return "", errors.New("unexpected window")
	}
	return "visible reply", nil
}

func TestExtraCanvasSources(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	d := &extraDesktop{}
	h := newHost(d)
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	run := func(op, id, options string) object {
		raw, _ := json.Marshal(object{"_0": object{"op": op, "thread": id, "session": h.instance, "chatOptions": options}})
		resp := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(resp["state"])["_0"])["agentPage"])
	}
	offline := func(string, object) (object, error) { return nil, errors.New("offline") }
	c.call = offline
	if p := run("list", "", "includeWindows"); p == nil || d.scans != 0 {
		t.Fatal("default access", p)
	}
	if !canvasConsentPending() || sharingPreference(canvasExtra) {
		t.Fatal("permission required before first read")
	}
	yes := true
	if _, err := panelSwitch(canvasExtra, &yes); err != nil {
		t.Fatal(err)
	}
	c.call = offline
	p := run("list", "", "includeWindows")
	live := p["liveWindows"].([]object)
	rows := p["threads"].([]object)
	if len(live) != 1 || len(rows) != 1 || live[0]["liveID"] != "10/a" || rows[0]["access"] != "仅摘要" {
		t.Fatal(p)
	}
	for id, want := range map[string]string{cs(live[0]["id"]): "visible reply", cs(rows[0]["id"]): "摘要"} {
		page := run("read", id, "")
		if page["lines"].([]object)[0]["text"] != want || run("send", id, "") != nil || run("read", id, "models") != nil {
			t.Fatal(page)
		}
	}
	c.call = func(string, object) (object, error) {
		return object{"data": []any{object{"id": "codex1", "name": "example"}}}, nil
	}
	if mixed := run("list", "", "includeWindows"); len(mixed["threads"].([]object)) != 2 {
		t.Fatal(mixed)
	}
	no := false
	if _, err := panelSwitch(canvasExtra, &no); err != nil {
		t.Fatal(err)
	}
	if canvasConsentPending() {
		t.Fatal("must remember explicit denial")
	}
	if run("read", cs(live[0]["id"]), "") != nil || d.reads != 1 {
		t.Fatal("revoked")
	}
}
