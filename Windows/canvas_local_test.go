package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func setupLocalHome(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("SHARKODE_LOCAL_HOME", home)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	return home
}

func writeTestFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
}

const claudeTestSession = "11111111-2222-4333-8444-555555555555"

func claudeTranscriptFixture() string {
	lines := []string{
		`{"type":"mode","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"user","isMeta":true,"message":{"role":"user","content":"meta noise"},"sessionId":"` + claudeTestSession + `"}`,
		`{"type":"user","isSidechain":true,"message":{"role":"user","content":"sidechain"},"uuid":"sc1","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"compact summary"},"uuid":"cs1","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"user","message":{"role":"user","content":"请帮忙修复登录。 Authorization: Bearer sk-live-secret-1234567890abcdef"},"uuid":"u1","timestamp":"2026-12-22T10:00:00.000Z","sessionId":"` + claudeTestSession + `","cwd":"D:\\demo"}`,
		`{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"thinking","thinking":"hidden thought"},{"type":"text","text":"正在处理"},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"cat secret"}}]},"uuid":"a1","timestamp":"2026-12-22T10:00:05.000Z","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"leaked tool output"}]},"uuid":"tr1","timestamp":"2026-12-22T10:00:06.000Z","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"已修复。password=hunter2secret"}]},"uuid":"a2","timestamp":"2026-12-22T10:00:07.000Z","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"system","subtype":"turn_duration","timestamp":"2026-12-22T10:00:08.000Z","sessionId":"` + claudeTestSession + `"}`,
		`{"type":"ai-title","aiTitle":"登录修复","sessionId":"` + claudeTestSession + `"}`,
	}
	return strings.Join(lines, "\n") + "\n"
}

func TestCanvasLocalListAndReadClaude(t *testing.T) {
	home := setupLocalHome(t)
	proj := filepath.Join(home, ".claude", "projects", "D--demo")
	writeTestFile(t, filepath.Join(proj, claudeTestSession+".jsonl"), claudeTranscriptFixture())
	// A subagent sidecar transcript must not appear as a user session.
	writeTestFile(t, filepath.Join(proj, "agent-ffffffff-2222-4333-8444-555555555555.jsonl"),
		`{"type":"user","message":{"role":"user","content":"subagent"},"uuid":"x","sessionId":"ffffffff-2222-4333-8444-555555555555"}`+"\n")

	c := &canvasClient{local: newCanvasLocalCache()}
	page, err := json.Marshal(c.listLocalForTest())
	if err != nil {
		t.Fatal(err)
	}
	body := string(page)
	if !strings.Contains(body, `"id":"claude:`+claudeTestSession+`"`) {
		t.Fatalf("claude session missing: %s", body)
	}
	if !strings.Contains(body, `"access":"只读"`) {
		t.Fatalf("session not marked read-only: %s", body)
	}
	if strings.Contains(body, "agent-ffffffff") || strings.Contains(body, "subagent") {
		t.Fatalf("subagent leaked into list: %s", body)
	}
	if !strings.Contains(body, `"provider":"Claude Code"`) {
		t.Fatalf("provider missing: %s", body)
	}
	if strings.Contains(body, "sk-live-secret") || strings.Contains(body, "hunter2secret") {
		t.Fatalf("secret leaked in list: %s", body)
	}
	if !strings.Contains(body, "登录修复") {
		t.Fatalf("ai-title not used: %s", body)
	}

	rec := c.local.find("claude:" + claudeTestSession)
	if rec == nil || rec.Project != "demo" || rec.Phase != "idle" {
		t.Fatalf("unexpected record: %+v", rec)
	}
	rows := c.local.rows(rec)
	roles := []string{}
	for _, r := range rows {
		roles = append(roles, r.Role)
	}
	if got := strings.Join(roles, ","); got != "user,assistant,assistant" {
		t.Fatalf("unexpected rows: %s (%+v)", got, rows)
	}
	for _, r := range rows {
		if strings.Contains(r.Text, "hidden thought") || strings.Contains(r.Text, "leaked tool output") || strings.Contains(r.Text, "meta noise") || strings.Contains(r.Text, "sidechain") || strings.Contains(r.Text, "compact summary") {
			t.Fatalf("filtered content leaked: %+v", r)
		}
		if strings.Contains(r.Text, "sk-live-secret") || strings.Contains(r.Text, "hunter2secret") {
			t.Fatalf("credential not redacted: %+v", r)
		}
	}
	if !strings.Contains(rows[0].Text, "[REDACTED]") || !strings.Contains(rows[2].Text, "[REDACTED]") {
		t.Fatalf("expected redaction markers: %+v", rows)
	}
	lines, more := canvasLocalPage(rec, rows, canvasRequest{})
	if more || len(lines) != 3 || cs(lines[0]["role"]) != "user" {
		t.Fatalf("page mismatch: %v more=%v", lines, more)
	}
}

func TestCanvasLocalIncrementalOffset(t *testing.T) {
	full := "hello world, 这是一个较长的回答"
	prefix := full[:len("hello world, ")]
	sum := sha256.Sum256([]byte(prefix))
	pos := canvasPosition{Count: len(prefix), Digest: sum[:12]}
	rows := []canvasLocalLine{{ID: "a", Role: "assistant", Text: full}}
	lines, more := canvasLocalPage(&canvasLocalRecord{}, rows, canvasRequest{Offsets: map[string]canvasPosition{"a": pos}})
	if more || len(lines) != 1 {
		t.Fatalf("unexpected page: %v", lines)
	}
	if cs(lines[0]["text"]) != full[len(prefix):] || lines[0]["offset"] != len(prefix) {
		t.Fatalf("incremental suffix mismatch: %v", lines[0])
	}
	// Stale/mismatched digest falls back to the full text.
	bad := canvasPosition{Count: len(prefix), Digest: make([]byte, 12)}
	lines, _ = canvasLocalPage(&canvasLocalRecord{}, rows, canvasRequest{Offsets: map[string]canvasPosition{"a": bad}})
	if cs(lines[0]["text"]) != full || lines[0]["offset"] != nil {
		t.Fatalf("stale digest should return full text: %v", lines[0])
	}
}

func TestCanvasLocalPaginationBefore(t *testing.T) {
	rows := make([]canvasLocalLine, 0, 30)
	for i := 0; i < 30; i++ {
		rows = append(rows, canvasLocalLine{ID: "r" + itoa(i), Role: "user", Text: "msg " + itoa(i)})
	}
	first, more := canvasLocalPage(&canvasLocalRecord{}, rows, canvasRequest{})
	if !more || len(first) != canvasLocalPageLines {
		t.Fatalf("expected first page of %d, got %d more=%v", canvasLocalPageLines, len(first), more)
	}
	if cs(first[len(first)-1]["id"]) != "r29" || cs(first[0]["id"]) != "r10" {
		t.Fatalf("unexpected first page bounds: %v .. %v", first[0]["id"], first[len(first)-1]["id"])
	}
	older, more := canvasLocalPage(&canvasLocalRecord{}, rows, canvasRequest{Before: cs(first[0]["id"])})
	if more || len(older) != 10 || cs(older[len(older)-1]["id"]) != "r9" || cs(older[0]["id"]) != "r0" {
		t.Fatalf("unexpected older page: %d more=%v", len(older), more)
	}
}

func TestCanvasLocalAntigravityAndSafety(t *testing.T) {
	home := setupLocalHome(t)
	sid := "aaaaaaaa-1111-4222-8333-444444444444"
	tr := filepath.Join(home, ".gemini", "antigravity", "brain", sid, ".system_generated", "logs", "transcript.jsonl")
	writeTestFile(t, tr, strings.Join([]string{
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-22T04:15:28Z","content":"<USER_REQUEST>\n查看构建日志 token=abcdef123456\n</USER_REQUEST>"}`,
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-22T04:15:29Z","content":"已查看日志"}`,
	}, "\n")+"\n")
	// A symlinked transcript outside the brain root must be ignored.
	outside := filepath.Join(home, "outside.jsonl")
	writeTestFile(t, outside, `{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>outside</USER_REQUEST>"}`+"\n")
	linkDir := filepath.Join(home, ".gemini", "antigravity", "brain", "bbbbbbbb-1111-4222-8333-444444444444", ".system_generated", "logs")
	if err := os.MkdirAll(linkDir, 0o755); err == nil {
		_ = os.Symlink(outside, filepath.Join(linkDir, "transcript.jsonl"))
	}
	c := &canvasClient{local: newCanvasLocalCache()}
	body, _ := json.Marshal(c.listLocalForTest())
	s := string(body)
	if !strings.Contains(s, "antigravity:"+sid) {
		t.Fatalf("antigravity session missing: %s", s)
	}
	if strings.Contains(s, "outside") || strings.Contains(s, "bbbbbbbb-1111-4222-8333-444444444444") {
		t.Fatalf("symlink escape leaked: %s", s)
	}
	if strings.Contains(s, "abcdef123456") {
		t.Fatalf("token leaked in preview: %s", s)
	}
	rec := c.local.find("antigravity:" + sid)
	if rec == nil || rec.Provider != "Antigravity" {
		t.Fatalf("record missing: %+v", rec)
	}
	rows := c.local.rows(rec)
	if len(rows) != 2 || rows[0].Role != "user" || rows[1].Text != "已查看日志" {
		t.Fatalf("unexpected ag rows: %+v", rows)
	}
	if strings.Contains(rows[0].Text, "abcdef123456") || !strings.Contains(rows[0].Text, "[REDACTED]") {
		t.Fatalf("token not redacted: %+v", rows[0])
	}
}

func TestCanvasRPCLocalReadOnly(t *testing.T) {
	home := setupLocalHome(t)
	proj := filepath.Join(home, ".claude", "projects", "D--demo")
	writeTestFile(t, filepath.Join(proj, claudeTestSession+".jsonl"), claudeTranscriptFixture())
	// Isolate preferences like the other settings tests.
	cfg := t.TempDir()
	t.Setenv("APPDATA", cfg)
	t.Setenv("HOME", cfg)
	t.Setenv("XDG_CONFIG_HOME", cfg)
	on := true
	if _, err := panelSwitch("canvas-allowed", &on); err != nil {
		t.Fatal(err)
	}

	h := newHost(nil)
	c := &h.canvas
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	// Force the "Codex unavailable" path: c.call stays nil so connect() fails offline.
	run := func(q canvasRequest) object {
		q.Session = h.instance
		if q.ID == "" {
			q.ID = uuid()
		}
		raw, _ := json.Marshal(object{"_0": q})
		return h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
	}
	if sharingPreference("canvas-local-history") || run(canvasRequest{Op: "read", Thread: "claude:" + claudeTestSession})["rejected"] == nil {
		t.Fatal("local history must require separate consent")
	}
	if _, err := panelSwitch("canvas-local-history", &on); err != nil {
		t.Fatal(err)
	}
	// list without Codex still returns local sessions
	res := run(canvasRequest{Op: "list"})
	if res["rejected"] != nil {
		t.Fatalf("list rejected: %v", res)
	}
	page := res["state"].(object)["_0"].(object)["agentPage"].(object)
	threads, _ := json.Marshal(page["threads"])
	if !strings.Contains(string(threads), "claude:"+claudeTestSession) {
		t.Fatalf("local session missing from list: %s", threads)
	}
	// read works without Codex
	res = run(canvasRequest{Op: "read", Thread: "claude:" + claudeTestSession})
	if res["rejected"] != nil {
		t.Fatalf("read rejected: %v", res)
	}
	page = res["state"].(object)["_0"].(object)["agentPage"].(object)
	lines, _ := json.Marshal(page["lines"])
	if !strings.Contains(string(lines), "user") || !strings.Contains(string(lines), "assistant") {
		t.Fatalf("lines missing: %s", lines)
	}
	// write and other ops are rejected for local read-only threads
	for _, op := range []string{"send", "create", "interrupt", "answer"} {
		r := run(canvasRequest{Op: op, Thread: "claude:" + claudeTestSession, Text: "hi"})
		if r["rejected"] == nil {
			t.Fatalf("%s allowed on local thread: %v", op, r)
		}
	}
	// Path traversal-like ids are not local threads and stay rejected.
	r := run(canvasRequest{Op: "read", Thread: "claude:../../etc"})
	if r["rejected"] == nil {
		t.Fatalf("traversal thread accepted: %v", r)
	}
	// A symlinked project directory escaping the projects root must not be listed.
	esc := t.TempDir()
	writeTestFile(t, filepath.Join(esc, "22222222-2222-4333-8444-555555555555.jsonl"),
		`{"type":"user","message":{"role":"user","content":"escape"},"uuid":"e1","sessionId":"22222222-2222-4333-8444-555555555555"}`+"\n")
	link := filepath.Join(home, ".claude", "projects", "linkproj")
	if err := os.Symlink(esc, link); err == nil {
		c.local.reset()
		body, _ := json.Marshal(c.listLocalForTest())
		if strings.Contains(string(body), "22222222-2222-4333-8444-555555555555") {
			t.Fatalf("symlinked project escaped: %s", body)
		}
	}
}
