package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

type extraDesktop struct {
	testDesktop
	scans, reads int
}

func (d *extraDesktop) windows(windowListMode) []windowTarget {
	d.scans++
	return []windowTarget{{ID: "10/a", Title: "Chat", App: "Antigravity IDE"}, {ID: "11/b", Title: "private", App: "notepad"}, {ID: "12/c", Title: "Sidebar", App: "DeepSeek Harness"}}
}
func (d *extraDesktop) gravitySummaries() ([]object, []string) {
	return []object{gravityRow("private-id", "Example", "摘要", 1)}, nil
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
	for _, key := range []string{canvasExtra, canvasChatWrite, canvasHistory} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	if p := run("list", "", "includeWindows"); p == nil || d.scans != 0 {
		t.Fatal("default access", p)
	}
	if sharingPreference(canvasExtra) {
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
	if sharingPreference(canvasExtra) {
		t.Fatal("must remember explicit denial")
	}
	if run("read", cs(live[0]["id"]), "") != nil || d.reads != 1 {
		t.Fatal("revoked")
	}
}

func TestCanvasChatDesktopNames(t *testing.T) {
	for _, name := range []string{"Qwen", "Qwen Desktop", "qwen-desktop", "千问", "通义千问", "QwenWorkCN", "Doubao", "豆包工作"} {
		if !canvasChatApp(name) || !canvasApp(name) {
			t.Errorf("missing %q", name)
		}
	}
	for _, name := range []string{"Qwen Code", "Qwen Browser", "Doubao Browser", "Chrome", "NotQwen"} {
		if canvasChatApp(name) || canvasApp(name) {
			t.Errorf("unexpected %q", name)
		}
	}
}

type chatDesktop struct {
	during func()
	extraDesktop
	actions int
	revoke  bool
}

func (d *chatDesktop) windows(windowListMode) []windowTarget {
	return []windowTarget{{ID: "10/a", Title: "Conversation", App: "Qwen"}, {ID: "12/c", Title: "Other", App: "ChatGPT"}}
}
func (d *chatDesktop) canvasChatSend(_ context.Context, w windowTarget, revision, text string, allowed func() bool) string {
	if w.ID != "10/a" || revision != canvasKey("visible reply") {
		return "changed"
	}
	if d.during != nil {
		d.during()
	}
	if d.revoke {
		off := false
		panelSwitch(canvasChatWrite, &off)
	}
	if !allowed() {
		return "draft"
	}
	d.actions++
	return "accepted"
}

func TestChatWindowSend(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	d := &chatDesktop{}
	h := newHost(d)
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	on := true
	for _, k := range []string{"canvas-allowed", canvasExtra} {
		if _, err := panelSwitch(k, &on); err != nil {
			t.Fatal(err)
		}
	}
	for _, key := range []string{canvasChatWrite} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	list := func() []object { page := object{}; c.discoverExtra(d, page); return page["liveWindows"].([]object) }
	rows := list()
	if rows[0]["access"] != "只读" || canvasChatEnabled() {
		t.Fatal("opt-in required")
	}
	thread := cs(rows[0]["id"])
	var phases []string
	run := func(op, id, rev, text string) object {
		raw, _ := json.Marshal(object{"_0": object{"session": h.instance, "thread": thread, "op": op, "id": id, "revision": rev, "text": text}})
		return h.canvasRPC(context.Background(), raw, func(_ string, phase string) error { phases = append(phases, phase); return nil })
	}
	page := func(r object) object { return co(co(co(r["state"])["_0"])["agentPage"]) }
	rev := cs(page(run("read", "", "", ""))["revision"])
	if rev == "" || run("send", uuid(), rev, "hi")["rejected"] == nil || len(phases) != 0 {
		t.Fatal("read-only")
	}
	panelSwitch(canvasChatWrite, &on)
	rows = list()
	if rows[0]["access"] != nil || rows[1]["access"] != "只读" {
		t.Fatal(rows)
	}
	id := uuid()
	d.during = func() {
		if !c.mu.TryLock() {
			t.Fatal("chat blocks other tools")
		}
		c.mu.Unlock()
		if page(run("send", id, rev, "hi"))["receipt"] != "pending" {
			t.Fatal("missing in-flight receipt")
		}
	}
	for i := 0; i < 2; i++ {
		if page(run("send", id, rev, "hi"))["receipt"] != "accepted" {
			t.Fatal("not delivered")
		}
	}
	if page(run("receipt", id, "", ""))["receipt"] != "accepted" || d.actions != 1 || len(phases) != 2 || phases[1] != "commit" {
		t.Fatal(d.actions, phases)
	}
	if run("send", id, rev, "other")["rejected"] == nil || run("send", uuid(), "stale", "hi")["rejected"] == nil {
		t.Fatal("changed")
	}
	d.during = nil
	d.revoke = true
	if run("send", uuid(), rev, "hi")["rejected"] == nil || d.actions != 1 || len(phases) != 6 || phases[3] != "release" || phases[5] != "release" {
		t.Fatal("revoke", d.actions, phases)
	}
}

type longChatDesktop struct {
	chatDesktop
	body string
}

func (d *longChatDesktop) canvasVisible(context.Context, windowTarget) (string, error) {
	return d.body, nil
}
func TestChatLongWindow(t *testing.T) {
	home := t.TempDir()
	for _, name := range []string{"HOME", "XDG_CONFIG_HOME", "APPDATA"} {
		t.Setenv(name, home)
	}
	on := true
	if _, err := panelSwitch(canvasExtra, &on); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"Doubao", "Qwen"} {
		d := &longChatDesktop{body: "header" + strings.Repeat("🦈", 15000) + "结束"}
		c := canvasClient{sources: map[string]canvasSource{"chat": {target: windowTarget{App: name}}}}
		read := func() object {
			page := object{}
			if msg := c.readExtra(context.Background(), d, canvasRequest{Op: "read", Thread: "chat"}, page); msg != "" {
				t.Fatal(msg)
			}
			return page
		}
		page := read()
		lines := page["lines"].([]object)
		if len(lines) != 1 || lines[0]["text"] != strings.Repeat("🦈", 11998)+"结束" || page["revision"] != canvasKey(d.body) || cs(page["note"]) == "" {
			t.Fatal("long window", name)
		}
		d.body = "different" + d.body
		if read()["revision"] == page["revision"] {
			t.Fatal("stale revision")
		}
		d.body = "short"
		if cs(read()["note"]) != "" {
			t.Fatal("unnecessary warning")
		}
	}
}
