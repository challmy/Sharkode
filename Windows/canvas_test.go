package main

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"testing"
)

func TestCanvasSharedQueue(t *testing.T) {
	h := newHost(nil)
	c := &h.canvas
	c.epoch = h.instance
	c.catalog = map[string]object{}
	c.receipts = map[string]string{}
	sent := 0
	c.call = func(method string, p object) (object, error) {
		switch method {
		case "thread/list":
			return object{"data": []any{object{"id": "a", "name": "Test"}}}, nil
		case "thread/read":
			return object{"thread": object{"id": "a", "turns": []any{object{"items": []any{object{"type": "reasoning", "text": "hidden", "id": "0"}, object{"type": "agentMessage", "id": "1", "text": "hello"}}}}}}, nil
		case "thread/queue/add":
			sent++
			return object{"queuedSubmission": object{"id": "1", "clientUserMessageId": p["clientUserMessageId"]}}, nil
		default:
			t.Fatal(method)
			return nil, nil
		}
	}
	run := func(op, id, session string) object {
		raw, _ := json.Marshal(object{"_0": object{"op": op, "id": "12345678-1234-1234-1234-123456789012", "session": session, "thread": id, "text": "hello"}})
		return h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
	}
	run("list", "", "")
	defer c.timer.Stop()
	body, _ := json.Marshal(run("read", "a", h.instance))
	if strings.Contains(string(body), "hidden") || !strings.Contains(string(body), "hello") {
		t.Fatal(string(body))
	}
	for _, id := range []string{"bad", "a", "a"} {
		run("send", id, h.instance)
	}
	if sent != 1 || run("send", "a", "old")["rejected"] == nil {
		t.Fatal(sent)
	}
}
func TestCanvasPagination(t *testing.T) {
	var items []any
	for i := 0; i < 90; i++ {
		items = append(items, object{"type": "userMessage", "id": string(rune(100 + i)), "content": []any{object{"type": "text", "text": "ok"}}})
	}
	row := object{"turns": []any{object{"items": items}}}
	latest, more := canvasLines(row, canvasRequest{})
	if !more || len(latest) != 80 {
		t.Fatal()
	}
	prev, more := canvasLines(row, canvasRequest{Before: cs(latest[0]["id"])})
	if more || len(prev) != 10 {
		t.Fatal()
	}
}

func TestCanvasIsolatedCLI(t *testing.T) {
	if testing.Short() {
		t.Skip()
	}
	if _, err := exec.LookPath("codex"); err != nil {
		t.Skip()
	}
	t.Setenv("CODEX_HOME", t.TempDir())
	c := &canvasClient{}
	defer c.disconnect()
	if e := c.connect(); e != nil {
		t.Fatal(e)
	}
	r, e := c.call("thread/list", canvasListParams(""))
	if e != nil || r["data"] == nil || len(ca(r["data"])) != 0 {
		t.Fatal("expected isolated empty catalog", e)
	}
}

func TestCanvasOwnedTurn(t *testing.T) {
	h := newHost(nil)
	c := &h.canvas
	c.epoch = h.instance
	c.catalog = map[string]object{}
	c.receipts = map[string]string{}
	c.folders = map[string]string{"allowed": t.TempDir()}
	calls := 0
	c.call = func(method string, p object) (object, error) {
		calls++
		switch method {
		case "thread/start":
			if p["cwd"] != c.folders["allowed"] {
				t.Fatal("invalid project")
			}
			return object{"thread": object{"id": "new", "cwd": p["cwd"]}}, nil
		case "model/list":
			return object{"data": []any{object{"model": "test", "supportedReasoningEfforts": []any{object{"reasoningEffort": "high"}}}}}, nil
		case "turn/start":
			if p["model"] != "test" || p["effort"] != "high" {
				t.Fatal("model options lost")
			}
			return object{"turn": object{"id": "turn"}}, nil
		default:
			t.Fatal(method)
			return nil, nil
		}
	}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		q.ID = uuid()
		raw, _ := json.Marshal(object{"_0": q})
		return h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
	}
	if run(canvasRequest{Op: "create", Workspace: "unlisted"})["rejected"] == nil || calls != 0 {
		t.Fatal("foreign project")
	}
	defer c.timer.Stop()
	if run(canvasRequest{Op: "create", Workspace: "allowed"})["rejected"] != nil {
		t.Fatal("create")
	}
	run(canvasRequest{Op: "read", Thread: "new", ChatOptions: "models"})
	if run(canvasRequest{Op: "send", Thread: "new", ModelID: "test", Effort: "high", Text: "test"})["rejected"] != nil {
		t.Fatal("send")
	}
	c.event(object{"id": 1, "method": "item/commandExecution/requestApproval", "params": object{"threadId": "new", "turnId": "old", "command": "echo test"}})
	d := c.drafts["new"]
	if len(d.questions) != 0 {
		t.Fatal("other turn")
	}
	c.event(object{"id": 2, "method": "item/commandExecution/requestApproval", "params": object{"threadId": "new", "turnId": "turn", "command": "echo test"}})
	if len(d.questions) != 1 {
		t.Fatal("missing question")
	}
	replies := 0
	c.respond = func(value any) error {
		replies++
		if co(value)["id"] != 2 {
			t.Fatal("wrong request")
		}
		return nil
	}
	q := canvasRequest{Op: "answer", Thread: "new", Prompt: "stale", Text: "accept"}
	if run(q)["rejected"] == nil || replies != 0 {
		t.Fatal("stale reply")
	}
	q.Prompt = cs(d.questions[0].card["id"])
	run(q)
	run(q)
	if replies != 1 {
		t.Fatal(replies)
	}
}

func TestCanvasDesktopSource(t *testing.T) {
	for _, tt := range []struct {
		row  object
		want bool
	}{
		{object{"source": "vscode"}, true},
		{object{"source": "unknown", "threadSource": "user"}, true},
		{object{"source": "unknown", "threadSource": "subagent"}, false},
		{object{"source": "unknown", "threadSource": "user", "parentThreadId": "parent"}, false},
		{object{"source": "unknown"}, false},
	} {
		if canvasUserThread(tt.row) != tt.want {
			t.Fatalf("source filter: %v", tt.row)
		}
	}
}
