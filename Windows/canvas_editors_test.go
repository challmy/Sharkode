package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestEditorJournal(t *testing.T) {
	journal := `{"kind":0,"v":{"requests":[{"message":{"text":"obsolete"}}]}}
{"kind":2,"k":["requests"],"i":0,"v":[{"message":{"text":"hello"},"response":[{"kind":"toolInvocation","value":"private"}]}]}
{"kind":2,"k":["requests",0,"response"],"v":[{"kind":"markdownContent","content":{"value":"**answer**"}}]}
{"kind":1,"k":["customTitle"],"v":"review"}`
	title, lines := editorMessages([]byte(journal), true)
	if title != "review" || len(lines) != 2 || lines[0].Text != "hello" || lines[1].Text != "**answer**" {
		t.Fatal(title, lines)
	}
	_, lines = editorMessages([]byte(journal+"\n"+`{"kind":3,"k":["requests"]}`), true)
	if len(lines) != 0 {
		t.Fatal(lines)
	}
}
func TestEditorCanvas(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	dir := filepath.Join(home, "Code", "User", "workspaceStorage", "demo", "chatSessions")
	if e := os.MkdirAll(dir, 0700); e != nil {
		t.Fatal(e)
	}
	req := object{"message": object{"text": "hello"}, "response": []object{{"value": "answer"}}}
	list := make([]object, 15)
	for i := range list {
		list[i] = req
	}
	data, _ := json.Marshal(object{"requests": list, "customTitle": "Bearer abcdefghijklmnop"})
	path := filepath.Join(dir, "test.json")
	if e := os.WriteFile(path, data, 0600); e != nil {
		t.Fatal(e)
	}
	if e := os.Symlink(path, filepath.Join(dir, "link.json")); e != nil {
		t.Log(e)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	run := func(op, id, options, before string) object {
		c.call = func(string, object) (object, error) { return nil, errors.New("offline") }
		raw, _ := json.Marshal(object{"_0": object{"op": op, "thread": id, "session": h.instance, "chatOptions": options, "before": before}})
		r := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(r["state"])["_0"])["agentPage"])
	}
	for _, key := range []string{canvasEditors} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	if sharingPreference(canvasEditors) {
		t.Fatal("ignored opt-out")
	}
	run("list", "", "includeWindows", "")
	if len(c.editors) != 0 {
		t.Fatal("before consent")
	}
	on := true
	if _, err := panelSwitch(canvasEditors, &on); err != nil {
		t.Fatal(err)
	}
	page := run("list", "", "includeWindows", "")
	if len(c.editors) != 1 || page == nil {
		t.Fatal(c.editors, page)
	}
	for id, r := range c.editors {
		if strings.Contains(cs(r.summary["title"]), "abcdefghijklmnop") || strings.Contains(id, "demo") {
			t.Fatal(r)
		}
		p := run("read", id, "", "")
		if p["more"] != true || p["thread"] == nil {
			t.Fatal(p)
		}
		p = run("read", id, "", "q-5")
		if p["more"] != false || p["thread"] == nil {
			t.Fatal(p)
		}
		if run("send", id, "", "") != nil {
			t.Fatal("write accepted")
		}
		on = false
		panelSwitch(canvasEditors, &on)
		if run("read", id, "", "") != nil {
			t.Fatal("after revoke")
		}
	}
	c.ensureEpoch("new-session")
	if len(c.editors) != 0 {
		t.Fatal("stale catalog")
	}
}
