package main

import "testing"

func TestWindowWatch(t *testing.T) {
	w := watchProgress{}
	for i, p := range [][2]string{{"running", "running"}, {"running", ""}, {"approval", "approval"}, {"approval", ""}, {"input_required", "input_required"}, {"", ""}, {"idle", ""}, {"idle", "turn_finished"}, {"idle", ""}, {"running", "running"}, {"running", ""}, {"idle", ""}, {"idle", "turn_finished"}} {
		if w.observe(p[0]) != p[1] {
			t.Fatal(i)
		}
	}
	if watchKey("a", "Cursor", "b") == "" || watchKey("a", "Other", "b") != "" || watchKey("a", "Code", "b") == watchKey("a", "Code", "c") {
		t.Fatal("window identity")
	}
}

func TestAgentWindowIdentity(t *testing.T) {
	for app, want := range map[string]string{"Cursor": "Cursor", "Google Antigravity": "Antigravity", "DeepSeek-Harness": "DeepSeek Harness", "Cursor Settings Helper": ""} {
		if got := agentName(app); got != want || (watchKey("device", app, "window") != "") != (want != "") {
			t.Errorf("unexpected watch identity for %q: %q", app, got)
		}
	}
}

func TestCodexWatchSurvivesConversationChange(t *testing.T) {
	key := watchKey("17/a", "Codex", "工作会话")
	if key == "" || key != watchKey("17/a", "codex", "Sharkode演示会话") {
		t.Fatal("changing conversations dropped Codex watch")
	}
	for _, id := range []string{"17/b", "18/a"} {
		if watchKey(id, "Codex", "工作会话") == key {
			t.Fatal("watch followed a different process or window")
		}
	}
}

func TestChatGPTWatchAfterFirstReply(t *testing.T) {
	key := watchKey("12/ab", "ChatGPT", "New chat")
	if key == "" || key != watchKey("12/ab", "chatgpt", "New title") || key == watchKey("12/ac", "ChatGPT", "New title") || key == watchKey("12/ab", "Codex", "New title") {
		t.Fatal("watch must stay with the same ChatGPT window")
	}
	var w watchProgress
	for i, s := range []string{"idle", "running", "idle", "idle", "idle"} {
		if (w.observe(s) == "turn_finished") != (i == 3) {
			t.Fatal(i)
		}
	}
}

func TestMuseTaskIdentity(t *testing.T) {
	for _, name := range []string{"Muse", "Muse from Meta", "MetaMuse", "Meta Muse"} {
		key := watchKey("17/a", name, "New chat")
		if agentName(name) != "Muse" || key == "" || key != watchKey("17/a", name, "自动命名后的对话") || key == watchKey("17/b", name, "New chat") {
			t.Fatal(name)
		}
	}
	for _, name := range []string{"Muse Helper", "MuseScore", "Muse Hub", "Chrome"} {
		if watchKey("17/a", name, "Muse") != "" {
			t.Fatal(name)
		}
	}
}

func TestWatchFailureAndRecovery(t *testing.T) {
	var w watchProgress
	for i, p := range [][2]string{{"failed", ""}, {"running", "running"}, {"failed", "turn_failed"}, {"failed", ""}, {"idle", ""}, {"idle", ""}, {"approval", "approval"}, {"input_required", "input_required"}, {"idle", ""}, {"idle", "turn_finished"}} {
		if got := w.observe(p[0]); got != p[1] {
			t.Fatalf("step %d: %q", i, got)
		}
	}
}
func TestCanvasWatchRecovery(t *testing.T) {
	var c canvasClient
	c.ensureEpoch("first")
	id := "12345678-1234-1234-1234-123456789012"
	excluded := "12345678-1234-1234-1234-123456789013"
	c.call = func(op string, q object) (object, error) {
		if op != "thread/list" || q["currentAccountOnly"] != true {
			t.Fatal(op, q)
		}
		return object{"data": []any{object{"id": id, "source": "cli"}, object{"id": excluded, "source": "unknown"}}}, nil
	}
	if c.resolveWatch(canvasKey(id)) != id || c.resolveWatch(canvasKey(excluded)) != "" || len(c.catalog) != 0 {
		t.Fatal("watch isolation")
	}
	c.ensureEpoch("next")
	if len(c.watches) > 0 {
		t.Fatal("stale epoch")
	}
	d := &canvasDraft{turn: "a"}
	c.drafts = map[string]*canvasDraft{id: d}
	row := object{"status": object{"type": "idle"}}
	for _, p := range [][2]string{{"item/commandExecution/requestApproval", "approval"}, {"item/tool/requestUserInput", "input_required"}} {
		c.event(object{"method": p[0], "id": 1, "params": object{"threadId": id, "turnId": "a"}})
		if canvasWatchPhase(row, d) != p[1] {
			t.Fatal(p)
		}
		d.questions = nil
	}
	c.event(object{"method": "turn/completed", "params": object{"threadId": id, "turn": object{"id": "a", "status": "failed"}}})
	if canvasWatchPhase(row, d) != "failed" {
		t.Fatal("lost failure")
	}
}
