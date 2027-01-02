package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestCanvasClaude(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME", "CLAUDE_CONFIG_DIR"} {
		t.Setenv(k, home)
	}
	bin := filepath.Join(home, ".local", "bin")
	project := filepath.Join(home, "projects", "fixture")
	sessions := filepath.Join(home, "sessions")
	for _, dir := range []string{bin, project, sessions} {
		if e := os.MkdirAll(dir, 0700); e != nil {
			t.Fatal(e)
		}
	}
	write := func(name string, data []byte) {
		if e := os.WriteFile(name, data, 0700); e != nil {
			t.Fatal(e)
		}
	}
	write(filepath.Join(bin, "claude.exe"), []byte("#!/bin/sh\nprintf '%s' \"$3\" > session\n/bin/cat > prompt\n"))
	id := uuid()
	var log []byte
	line := func(session, role string, text any) {
		b, _ := json.Marshal(object{"uuid": uuid(), "sessionId": session, "cwd": home, "type": role, "message": object{"role": role, "content": text}})
		log = append(append(log, b...), '\n')
	}
	summary, _ := json.Marshal(object{"uuid": uuid(), "sessionId": id, "cwd": home, "type": "user", "isCompactSummary": true, "message": object{"role": "user", "content": "internal summary"}})
	log = append(summary, '\n')
	line(id, "user", "hello")
	line(uuid(), "assistant", "foreign")
	line(id, "user", []object{{"type": "tool_result", "text": "private"}})
	line(id, "assistant", []object{{"type": "text", "text": "reply"}})
	file := filepath.Join(project, id+".jsonl")
	write(file, log)
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	phases := ""
	rpc := func(q canvasRequest) object {
		q.Session = h.instance
		if q.Op == "list" {
			c.call = func(string, object) (object, error) { return nil, errors.New("offline") }
		}
		raw, _ := json.Marshal(object{"_0": q})
		response := h.canvasRPC(context.Background(), raw, func(_, phase string) error { phases += phase; return nil })
		return co(co(co(response["state"])["_0"])["agentPage"])
	}
	for _, key := range []string{canvasExtra} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	list := canvasRequest{Op: "list", ChatOptions: "includeWindows"}
	for _, key := range []string{canvasClaude} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	if len(rpc(list)["threads"].([]object)) != 0 {
		t.Fatal("shared despite opt-out")
	}
	enable := func(v bool) {
		if _, e := panelSwitch(canvasClaude, &v); e != nil {
			t.Fatal(e)
		}
	}
	enable(true)
	rows := rpc(list)["threads"].([]object)
	if len(rows) != 1 || rows[0]["desktopTextOnly"] != true || rows[0]["access"] != nil {
		t.Fatal(rows)
	}
	read := canvasRequest{Op: "read", Thread: cs(rows[0]["id"])}
	p := rpc(read)
	lines := p["lines"].([]object)
	if len(lines) != 2 || lines[1]["text"] != "reply" {
		t.Fatal(lines)
	}
	send := canvasRequest{Op: "send", ID: uuid(), Thread: read.Thread, Text: "test $()\n你好", Revision: cs(p["revision"])}
	active := filepath.Join(sessions, "fixture.json")
	write(active, []byte(`{"sessionId":"`+id+`"}`))
	if rpc(send) != nil {
		t.Fatal("active session")
	}
	if e := os.Remove(active); e != nil {
		t.Fatal(e)
	}
	line(id, "user", "change")
	write(file, log)
	if rpc(send) != nil || phases != "" {
		t.Fatal("stale message")
	}
	send.Revision = cs(rpc(read)["revision"])
	enable(false)
	if rpc(send) != nil || rpc(read) != nil {
		t.Fatal("revoked")
	}
	if runtime.GOOS == "windows" {
		return
	} // the fake CLI is a POSIX fixture
	enable(true)
	if rpc(send)["receipt"] != "accepted" || rpc(send)["receipt"] != "accepted" || phases != "reservecommit" {
		t.Fatal(phases)
	}
	for i := 0; i < 200; i++ {
		c.mu.Lock()
		busy := c.claudeJobs[read.Thread].running
		c.mu.Unlock()
		if !busy {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	for name, want := range map[string]string{"prompt": send.Text, "session": id} {
		b, e := os.ReadFile(filepath.Join(home, name))
		if e != nil || string(b) != want {
			t.Fatal(name, e)
		}
	}
}
