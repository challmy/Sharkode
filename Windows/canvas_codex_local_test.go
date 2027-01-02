package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	codexTestIDActive   = "11111111-1111-4111-8111-111111111111"
	codexTestIDArchived = "22222222-2222-4222-8222-222222222222"
	codexTestIDSub      = "33333333-3333-4333-8333-333333333333"
	codexTestIDGuardian = "44444444-4444-4444-8444-444444444444"
	codexTestIDPath     = "55555555-5555-4555-8555-555555555555"
	codexTestIDOutside  = "66666666-6666-4666-8666-666666666666"
)

func codexJSONLine(v any) string {
	b, e := json.Marshal(v)
	if e != nil {
		panic(e)
	}
	return string(b)
}

func codexTestMeta(id string, extra object) string {
	p := object{
		"id": id, "timestamp": "2026-12-25T01:00:00.000Z", "cwd": `C:\work\alpha`,
		"originator": "Codex Desktop", "source": "vscode", "thread_source": "user", "history_mode": "paginated",
	}
	for k, v := range extra {
		p[k] = v
	}
	return codexJSONLine(object{"timestamp": "2026-12-25T01:00:00Z", "type": "session_meta", "payload": p})
}

func codexTestEventItem(id, typ string, content []any) string {
	item := object{"type": typ, "content": content}
	if id != "" {
		item["id"] = id
	}
	return codexJSONLine(object{"type": "event_msg", "payload": object{"type": "item_completed", "item": item}})
}

func codexTestUser(id, text string) string {
	return codexTestEventItem(id, "UserMessage", []any{object{"type": "Text", "text": text, "text_elements": []any{}}})
}

func codexTestAgent(id, text string) string {
	return codexTestEventItem(id, "AgentMessage", []any{object{"type": "Text", "text": text}})
}

func codexTestRespMsg(id, role, ctype, text string) string {
	return codexJSONLine(object{"type": "response_item", "payload": object{
		"id": id, "type": "message", "role": role,
		"content": []any{object{"type": ctype, "text": text}},
	}})
}

func writeCodexTestFile(t *testing.T, root, rel string, lines []string, mod time.Time) string {
	t.Helper()
	full := filepath.Join(root, rel)
	if e := os.MkdirAll(filepath.Dir(full), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(full, []byte(strings.Join(lines, "\n")+"\n"), 0600); e != nil {
		t.Fatal(e)
	}
	if !mod.IsZero() {
		if e := os.Chtimes(full, mod, mod); e != nil {
			t.Fatal(e)
		}
	}
	return full
}

func codexObjList(v any) []object {
	switch x := v.(type) {
	case []object:
		return x
	case []any:
		out := make([]object, 0, len(x))
		for _, e := range x {
			out = append(out, co(e))
		}
		return out
	}
	return nil
}

func TestCodexLocalRolloutParsing(t *testing.T) {
	lines := []string{
		codexTestRespMsg("legacy-u", "user", "input_text", "旧格式用户消息不应重复出现"),
		codexTestRespMsg("legacy-a", "assistant", "output_text", "旧格式助手消息不应重复出现"),
		codexTestUser("u1", "<system-reminder>internal rules</system-reminder><environment_context>cwd=/tmp</environment_context>帮我看下登录报错"),
		codexJSONLine(object{"type": "event_msg", "payload": object{"type": "item_completed", "item": object{
			"id": "cmd1", "type": "CommandExecution", "command": "secret-cmd", "aggregated_output": "token-output-should-never-leak",
		}}}),
		codexJSONLine(object{"type": "event_msg", "payload": object{"type": "item_completed", "item": object{
			"id": "r1", "type": "Reasoning", "summary": []string{"private chain of thought"},
		}}}),
		codexTestAgent("a1", "我先看一下报错位置"),
		codexTestUser("u1", "帮我看下登录报错 password=hunter2secret"),
		codexTestAgent("a2", "已修好，凭据是 Bearer sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ"),
	}
	got := codexRolloutLines([]byte(strings.Join(lines, "\n")+"\n"), 0)
	if len(got) != 3 {
		t.Fatalf("canonical bucket size = %d, want 3: %+v", len(got), got)
	}
	if got[0].Role != "user" || got[0].Text != "帮我看下登录报错 password=[REDACTED]" {
		t.Fatalf("user line wrong: %+v", got[0])
	}
	if strings.Contains(got[1].Text, "internal rules") || got[1].Text != "我先看一下报错位置" {
		t.Fatalf("assistant order wrong: %+v", got[1])
	}
	for _, r := range got {
		for _, leak := range []string{"hunter2secret", "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ", "secret-cmd", "token-output", "chain of thought", "旧格式", "internal rules", "<environment_context>"} {
			if strings.Contains(r.Text, leak) {
				t.Fatalf("leaked %q in %+v", leak, r)
			}
		}
	}

	// Legacy fallback: only response_item present; developer/context/image filtered.
	legacy := []string{
		codexTestRespMsg("d0", "developer", "input_text", "developer prompt"),
		codexTestRespMsg("ctx", "user", "input_text", "<environment_context><cwd>C:\\x</cwd></environment_context>"),
		codexTestRespMsg("u-legacy", "user", "input_text", "<environment_context><cwd>C:\\x</cwd></environment_context><user_instructions>be brief</user_instructions>真正的旧版问题"),
		codexJSONLine(object{"type": "response_item", "payload": object{"id": "img1", "type": "message", "role": "user", "content": []any{object{"type": "input_image", "image_url": "data:image/png;base64,AAAA"}}}}),
		codexTestRespMsg("a-legacy", "assistant", "output_text", "旧版回复"),
	}
	legacyRows := codexRolloutLines([]byte(strings.Join(legacy, "\n")+"\n"), 0)
	if len(legacyRows) != 2 || legacyRows[0].Text != "真正的旧版问题" || legacyRows[1].Text != "旧版回复" || legacyRows[1].Role != "assistant" {
		t.Fatalf("legacy fallback mismatch: %+v", legacyRows)
	}

	// Tail slice starting mid-line must drop partial first line and keep offsets stable.
	full := []byte(codexTestUser("", "第一条") + "\n" + codexTestUser("", "第二条") + "\n")
	nl := bytes.IndexByte(full, '\n')
	cut := nl / 2
	sliced := codexRolloutLines(full[cut:], int64(cut))
	if len(sliced) != 1 || sliced[0].Text != "第二条" {
		t.Fatalf("tail partial drop failed: %+v", sliced)
	}
}

func TestCodexLocalUserMetaFilters(t *testing.T) {
	cases := []struct {
		name   string
		parent string
		ts     string
		nick   string
		role   string
		apath  string
		source string
		wantOK bool
	}{
		{"plain user", "", "user", "", "", "", `"vscode"`, true},
		{"legacy missing thread_source", "", "", "", "", "", `"cli"`, true},
		{"parent id", codexTestIDActive, "user", "", "", "", `"vscode"`, false},
		{"guardian", "", "guardian_review", "", "", "", `"app"`, false},
		{"nickname", "", "user", "worker", "", "", `"vscode"`, false},
		{"role", "", "user", "", "explorer", "", `"vscode"`, false},
		{"agent path", "", "user", "", "", "/root/worker", `"vscode"`, false},
		{"subagent object", "", "user", "", "", "", `{"subagent":{"thread_spawn":{}}}`, false},
		{"null source", "", "user", "", "", "", `null`, true},
	}
	for _, tc := range cases {
		if got := codexUserMeta(tc.parent, tc.ts, tc.nick, tc.role, tc.apath, json.RawMessage(tc.source)); got != tc.wantOK {
			t.Fatalf("%s: got %v, want %v", tc.name, got, tc.wantOK)
		}
	}
}

func TestCanvasCodexLocalEndToEnd(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	codexHome := filepath.Join(home, "codex-custom")
	t.Setenv("CODEX_HOME", codexHome)

	now := time.Now()
	activeLines := []string{codexTestMeta(codexTestIDActive, nil)}
	for i := 0; i < 45; i++ {
		activeLines = append(activeLines, codexTestUser(fmt.Sprintf("u-%d", i), fmt.Sprintf("第%d条问题 关键字A", i)))
		activeLines = append(activeLines, codexTestAgent(fmt.Sprintf("a-%d", i), fmt.Sprintf("第%d条回答", i)))
	}
	activeLines = append(activeLines, codexTestUser("secret-u", "我的口令是 ghp_SUPERSECRETPERSONALTOKEN123456"))
	writeCodexTestFile(t, codexHome, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T10-00-00-"+codexTestIDActive+".jsonl"), activeLines, now.Add(-2*time.Minute))

	archLines := []string{
		codexTestMeta(codexTestIDArchived, nil),
		codexTestUser("arch-u1", "归档会话的历史问题"),
		codexTestAgent("arch-a1", "归档会话的回答"),
	}
	writeCodexTestFile(t, codexHome, filepath.Join("archived_sessions", "rollout-2026-12-20T10-00-00-"+codexTestIDArchived+".jsonl"), archLines, now.Add(-30*time.Minute))

	// Subagent variants and guardian reviews must never be listed.
	writeCodexTestFile(t, codexHome, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T11-00-00-"+codexTestIDSub+".jsonl"), []string{
		codexTestMeta(codexTestIDSub, object{"parent_thread_id": codexTestIDActive, "source": object{"subagent": object{"thread_spawn": object{}}}, "agent_nickname": "worker", "agent_role": "explorer", "agent_path": "/root/worker"}),
		codexTestUser("sub-u", "子代理任务"),
	}, now.Add(-time.Minute))
	writeCodexTestFile(t, codexHome, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T11-05-00-"+codexTestIDGuardian+".jsonl"), []string{
		codexTestMeta(codexTestIDGuardian, object{"thread_source": "guardian_review"}),
		codexTestUser("g-u", "守护审查内部提示"),
	}, now.Add(-time.Minute))
	writeCodexTestFile(t, codexHome, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T11-06-00-"+codexTestIDPath+".jsonl"), []string{
		codexTestMeta(codexTestIDPath, object{"agent_path": "/root/nested", "thread_source": "user"}),
		codexTestUser("p-u", "嵌套代理任务"),
	}, now.Add(-time.Minute))

	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	rpcCalls := 0
	c.call = func(string, object) (object, error) { rpcCalls++; return nil, errors.New("codex offline") }

	run := func(q object) (object, string) {
		q["session"] = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		resp := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		if r := co(resp["rejected"]); r != nil {
			return nil, cs(r["_0"])
		}
		return co(co(co(resp["state"])["_0"])["agentPage"]), ""
	}
	localRows := func(p object) []object {
		out := []object{}
		if p == nil {
			return out
		}
		for _, v := range codexObjList(p["threads"]) {
			row := co(v)
			if strings.HasPrefix(cs(row["id"]), codexLocalPrefix) {
				out = append(out, row)
			}
		}
		return out
	}

	for _, key := range []string{canvasExtra, canvasHistory} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	// 1. Both switches explicitly OFF: neither list nor read touches local Codex history.
	if sharingPreference(canvasExtra) || sharingPreference(canvasHistory) {
		t.Fatal("local history switches must respect opt-out")
	}
	if p, _ := run(object{"op": "list", "chatOptions": "includeWindows"}); len(localRows(p)) != 0 || c.codexLocal.rooms != nil {
		t.Fatalf("default consent leaked local Codex rows: %v", localRows(p))
	}
	guessKey := codexLocalPrefix + canvasKey("local-codex/"+codexTestIDActive)
	if p, why := run(object{"op": "read", "thread": guessKey}); p != nil || why == "" {
		t.Fatalf("unauthorized read succeeded: %v %v", p, why)
	}

	yes, no := true, false
	if _, e := panelSwitch(canvasExtra, &yes); e != nil {
		t.Fatal(e)
	}
	if p, _ := run(object{"op": "list", "chatOptions": "includeWindows"}); len(localRows(p)) != 0 {
		t.Fatal("canvasExtra alone must not expose Codex local transcripts")
	}
	if _, e := panelSwitch(canvasHistory, &yes); e != nil {
		t.Fatal(e)
	}

	// 2. Offline list (noCodex branch) lists active + archived user threads only.
	p, why := run(object{"op": "list", "chatOptions": "includeWindows"})
	rows := localRows(p)
	if len(rows) != 2 {
		t.Fatalf("want 2 user threads (active + archived), got %d (pNil=%v): %v (why=%q)", len(rows), p == nil, rows, why)
	}
	firstID := cs(rows[0]["id"])
	archID := cs(rows[1]["id"])
	if !strings.HasPrefix(firstID, codexLocalPrefix) || firstID == codexTestIDActive || cs(rows[0]["provider"]) != "Codex" {
		t.Fatalf("unexpected row shape: %v", rows[0])
	}
	for _, r := range rows {
		if r["desktopTextOnly"] != true || r["owned"] != false || r["canSearch"] != true || cs(r["access"]) == "" || cs(r["phase"]) != "idle" {
			t.Fatalf("read-only contract missing: %v", r)
		}
	}
	roomFirst := c.codexLocal.rooms[firstID]
	roomArch := c.codexLocal.rooms[archID]
	if roomFirst.native != codexTestIDActive || roomArch.native != codexTestIDArchived {
		t.Fatalf("thread native ids mismatch: %+v %+v", roomFirst, roomArch)
	}

	// 3. Read: paging, incremental offsets, timeline search, redaction.
	p1, why := run(object{"op": "read", "thread": firstID})
	if p1 == nil || why != "" {
		t.Fatalf("read failed: %s", why)
	}
	l1 := codexObjList(p1["lines"])
	if len(l1) == 0 || p1["more"] != true {
		t.Fatalf("expected non-empty paged result with more=true: %v", p1)
	}
	for _, v := range l1 {
		txt := cs(co(v)["text"])
		if strings.Contains(txt, "SUPERSECRETPERSONALTOKEN") {
			t.Fatalf("secret token was not redacted: %q", txt)
		}
	}
	if p1["thread"] == nil {
		t.Fatal("missing thread metadata in read page")
	}
	p2, why := run(object{"op": "read", "thread": firstID, "before": cs(co(l1[0])["id"])})
	if p2 == nil || len(codexObjList(p2["lines"])) == 0 {
		t.Fatalf("before paging failed: %s", why)
	}
	l2 := codexObjList(p2["lines"])
	if cs(co(l2[len(l2)-1])["id"]) == cs(co(l1[0])["id"]) {
		t.Fatal("before page must exclude the cursor line itself")
	}

	// Incremental suffix delivery with valid position digest.
	// Read parsed room lines from disk to compute the exact last-line digest.
	linesRaw := codexTestReadLinesForTest(t, roomFirst.rel, codexHome)
	lastLine := linesRaw[len(linesRaw)-1]
	pos := canvasPositionMatchesForTest(lastLine.Text)
	inc, why := run(object{"op": "read", "thread": firstID, "offsets": map[string]canvasPosition{lastLine.ID: pos}})
	if inc == nil || why != "" {
		t.Fatalf("incremental read rejected: %s", why)
	}
	foundOffset := false
	for _, v := range codexObjList(inc["lines"]) {
		row := co(v)
		if cs(row["id"]) == lastLine.ID {
			foundOffset = true
			if cs(row["text"]) != "" || row["offset"] != len(lastLine.Text) {
				t.Fatalf("unexpected incremental suffix for delivered line: %+v", row)
			}
		}
	}
	if !foundOffset {
		t.Fatal("incremental response omitted tracked line")
	}

	tl, why := run(object{"op": "read", "thread": firstID, "timeline": true, "searchText": "关键字A"})
	if tl == nil || why != "" || len(codexObjList(tl["lines"])) == 0 {
		t.Fatalf("timeline search failed: %v why=%s", tl, why)
	}

	archPage, why := run(object{"op": "read", "thread": archID})
	if archPage == nil || why != "" || len(codexObjList(archPage["lines"])) != 2 {
		t.Fatalf("archived session read failed: %v why=%s", archPage, why)
	}

	// 4. All write / model / attachment / follow operations rejected with zero online RPCs.
	rpcCalls = 0
	for _, q := range []object{
		{"op": "send", "thread": firstID, "id": "99999999-9999-4999-8999-999999999999", "text": "不应发送"},
		{"op": "interrupt", "thread": firstID},
		{"op": "answer", "thread": firstID},
		{"op": "follow", "thread": firstID, "text": "on"},
		{"op": "create", "thread": firstID, "workspace": `C:\work\alpha`},
		{"op": "read", "thread": firstID, "chatOptions": "models"},
		{"op": "read", "thread": firstID, "fileIDs": []string{"f1"}},
		{"op": "receipt", "thread": firstID, "id": "99999999-9999-4999-8999-999999999999"},
	} {
		if rp, rwhy := run(q); rp != nil || rwhy == "" {
			t.Fatalf("op %v was not rejected: %v %v", q["op"], rp, rwhy)
		}
	}
	if rpcCalls != 0 {
		t.Fatalf("local Codex ops triggered %d online RPC calls", rpcCalls)
	}

	// 5. Online list deduplication: active UUID returned online -> local active hidden, archived stays.
	c.call = func(method string, _ object) (object, error) {
		if method == "thread/list" {
			return object{"data": []any{object{
				"id": codexTestIDActive, "name": "在线会话A", "preview": "在线预览",
				"source": "vscode", "cwd": `C:\work\alpha`, "updatedAt": float64(now.Unix()),
			}}}, nil
		}
		return nil, errors.New("unexpected method " + method)
	}
	// Force cache refresh window expiry.
	c.codexLocal.at = time.Now().Add(-time.Minute)
	p, _ = run(object{"op": "list", "chatOptions": "includeWindows"})
	rows = localRows(p)
	onlineSeen := false
	for _, v := range codexObjList(p["threads"]) {
		if cs(co(v)["id"]) == codexTestIDActive {
			onlineSeen = true
		}
	}
	if !onlineSeen || len(rows) != 1 || cs(rows[0]["id"]) != archID {
		t.Fatalf("online dedup failed: onlineSeen=%v local=%v", onlineSeen, rows)
	}
	// Cached path (within TTL) must also respect online dedup.
	p, _ = run(object{"op": "list", "chatOptions": "includeWindows"})
	if rows = localRows(p); len(rows) != 1 || cs(rows[0]["id"]) != archID {
		t.Fatalf("cached online dedup failed: %v", rows)
	}

	// 6. Revoking either switch immediately cuts off list, cached read and disk reads.
	c.call = func(string, object) (object, error) { return nil, errors.New("codex offline") }
	if _, e := panelSwitch(canvasHistory, &no); e != nil {
		t.Fatal(e)
	}
	if rp, _ := run(object{"op": "read", "thread": firstID}); rp != nil {
		t.Fatal("read succeeded after revoking canvasHistory")
	}
	if p, _ := run(object{"op": "list", "chatOptions": "includeWindows"}); len(localRows(p)) != 0 || c.codexLocal.rooms != nil {
		t.Fatal("revoked canvasHistory still listed local rows or cached rooms")
	}
	if _, e := panelSwitch(canvasHistory, &yes); e != nil {
		t.Fatal(e)
	}
	// Refresh after re-enabling, then revoke canvasExtra.
	run(object{"op": "list", "chatOptions": "includeWindows"})
	if _, e := panelSwitch(canvasExtra, &no); e != nil {
		t.Fatal(e)
	}
	if rp, _ := run(object{"op": "read", "thread": firstID}); rp != nil {
		t.Fatal("read succeeded after revoking canvasExtra")
	}
	if _, e := panelSwitch(canvasExtra, &yes); e != nil {
		t.Fatal(e)
	}
}

func TestCanvasCodexLocalSessionSurvivesToolOutput(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	codexHome := filepath.Join(home, "codex-custom")
	t.Setenv("CODEX_HOME", codexHome)
	yes := true
	for _, setting := range []string{"canvas-allowed", canvasExtra, canvasHistory} {
		if _, err := panelSwitch(setting, &yes); err != nil {
			t.Fatal(err)
		}
	}
	path := writeCodexTestFile(t, codexHome, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T10-00-00-"+codexTestIDActive+".jsonl"), []string{
		codexTestMeta(codexTestIDActive, nil),
		codexTestUser("u", "Read the build log"),
		codexTestAgent("a", "I will check it"),
	}, time.Time{})
	writeCodexTestFile(t, codexHome, filepath.Join("archived_sessions", "rollout-2026-12-25T10-00-00-"+codexTestIDArchived+".jsonl"), []string{
		codexTestMeta(codexTestIDArchived, nil),
	}, time.Time{})

	h := newHost(&testDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer func() {
		if c.timer != nil {
			c.timer.Stop()
		}
	}()
	run := func(op, threadID string) object {
		t.Helper()
		q := object{"op": op, "session": h.instance, "thread": threadID}
		if op == "list" {
			c.call = func(string, object) (object, error) { return nil, errors.New("codex offline") }
			q["chatOptions"] = "includeWindows"
		}
		raw, err := json.Marshal(object{"_0": q})
		if err != nil {
			t.Fatal(err)
		}
		response := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		if rejected := co(response["rejected"]); rejected != nil {
			t.Fatalf("%s rejected: %s", op, cs(rejected["_0"]))
		}
		return co(co(co(response["state"])["_0"])["agentPage"])
	}

	before := codexObjList(run("list", "")["threads"])
	if len(before) != 1 || cs(before[0]["title"]) != "Read the build log" || cs(before[0]["preview"]) != "I will check it" {
		t.Fatalf("expected one session with its chat preview, got %v", before)
	}
	id := cs(before[0]["id"])
	log, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	toolOutput := codexJSONLine(object{"type": "response_item", "payload": object{
		"type": "function_call_output", "call_id": "build", "output": strings.Repeat("x", 129<<10),
	}})
	_, writeErr := log.WriteString(toolOutput + "\n")
	if err := errors.Join(writeErr, log.Close()); err != nil {
		t.Fatal(err)
	}
	c.codexLocal.at = time.Time{} // Expire the cached list without sleeping.

	after := codexObjList(run("list", "")["threads"])
	if len(after) != 1 || cs(after[0]["id"]) != id {
		t.Fatalf("expected the same session after the tool output, got %v", after)
	}
	if cs(after[0]["title"]) == "" || cs(after[0]["preview"]) != "" {
		t.Fatalf("expected a title without a tool-output preview, got %v", after[0])
	}
	lines := codexObjList(run("read", id)["lines"])
	if len(lines) != 2 || cs(lines[0]["text"]) != "Read the build log" || cs(lines[1]["text"]) != "I will check it" {
		t.Fatalf("expected the original conversation, got %v", lines)
	}
}

func codexTestReadLinesForTest(t *testing.T, rel, rootDir string) []canvasLocalLine {
	t.Helper()
	f, e := os.Open(filepath.Join(rootDir, rel))
	if e != nil {
		t.Fatal(e)
	}
	defer f.Close()
	buf, e := io.ReadAll(f)
	if e != nil {
		t.Fatal(e)
	}
	return codexRolloutLines(buf, 0)
}

func canvasPositionMatchesForTest(s string) canvasPosition {
	sum := sha256.Sum256([]byte(s))
	return canvasPosition{Count: len(s), Digest: append([]byte(nil), sum[:12]...)}
}

func TestCodexLocalSubagentFloodAndArchiveSlots(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	codexHome := filepath.Join(home, ".codex")
	t.Setenv("CODEX_HOME", codexHome)

	// A user thread older than a burst of 150 subagent threads must still be found.
	dayDir := filepath.Join("sessions", "2026", "12", "25")
	writeCodexTestFile(t, codexHome, filepath.Join(dayDir, "rollout-2026-12-25T09-00-00-"+codexTestIDActive+".jsonl"), []string{
		codexTestMeta(codexTestIDActive, nil), codexTestUser("u-human", "真人会话不能被后面的子代理洪水挤掉"),
	}, time.Now().Add(-2*time.Hour))

	for i := 0; i < 150; i++ {
		id := fmt.Sprintf("aaaaaaaa-0000-4000-8000-%012d", i)
		ts := time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC).Add(time.Duration(i) * time.Second)
		name := fmt.Sprintf("rollout-2026-12-25T10-%02d-%02d-%s.jsonl", (i/60)+1, i%60, id)
		writeCodexTestFile(t, codexHome, filepath.Join(dayDir, name), []string{
			codexTestMeta(id, object{"parent_thread_id": codexTestIDActive, "source": object{"subagent": object{}}}),
			codexTestUser("sub-u", "子代理内部任务"),
		}, ts)
	}
	// Fill more than codexLocalMaxArchived archived threads with newer ones to verify cap + real user archived included.
	for i := 0; i < codexLocalMaxArchived+4; i++ {
		id := fmt.Sprintf("bbbbbbbb-0000-4000-8000-%012d", i)
		name := fmt.Sprintf("rollout-2026-12-20T08-%02d-00-%s.jsonl", i, id)
		writeCodexTestFile(t, codexHome, filepath.Join("archived_sessions", name), []string{
			codexTestMeta(id, nil), codexTestUser("arch-u", "归档历史"),
		}, time.Now().Add(-time.Duration(i+1)*time.Minute))
	}

	start := time.Now()
	rooms := scanCodexLocalRooms()
	t.Logf("scanned 154 files -> %d rooms in %v", len(rooms), time.Since(start))
	actCount, archCount := 0, 0
	humanFound := false
	for _, r := range rooms {
		if strings.HasPrefix(r.rel, "archived_sessions"+string(filepath.Separator)) {
			archCount++
		} else {
			actCount++
		}
		if r.native == codexTestIDActive {
			humanFound = true
		}
	}
	if !humanFound || actCount != 1 {
		t.Fatalf("human session lost under subagent flood: human=%v act=%d", humanFound, actCount)
	}
	if archCount != codexLocalMaxArchived {
		t.Fatalf("archive slots = %d, want %d", archCount, codexLocalMaxArchived)
	}
}

func TestCodexLocalRootAndSymlinkSafety(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "USERPROFILE", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	for _, bad := range []string{"relative/codex", `\\server\share\codex`} {
		t.Setenv("CODEX_HOME", bad)
		if codexLocalRoot() != "" {
			t.Fatalf("accepted unsafe CODEX_HOME %q", bad)
		}
	}
	// Unset CODEX_HOME uses ~/.codex.
	t.Setenv("CODEX_HOME", "")
	defRoot := filepath.Join(home, ".codex")
	writeCodexTestFile(t, defRoot, filepath.Join("sessions", "2026", "12", "25", "rollout-2026-12-25T10-00-00-"+codexTestIDActive+".jsonl"), []string{
		codexTestMeta(codexTestIDActive, nil), codexTestUser("u1", "默认目录会话"),
	}, time.Now())
	rooms := scanCodexLocalRooms()
	if len(rooms) != 1 {
		t.Fatalf("default ~/.codex discovery found %d rooms, want 1", len(rooms))
	}

	// historyOpen must refuse escaping relative paths.
	root, e := os.OpenRoot(defRoot)
	if e != nil {
		t.Fatal(e)
	}
	defer root.Close()
	if f := historyOpen(root, ".."+string(filepath.Separator)+"outside.jsonl"); f != nil {
		f.Close()
		t.Fatal("historyOpen allowed parent escape")
	}

	// External symlinked rollout must be rejected (skip cleanly if host disallows symlinks).
	outside := t.TempDir()
	outFile := writeCodexTestFile(t, outside, "rollout-external-"+codexTestIDOutside+".jsonl", []string{
		codexTestMeta(codexTestIDOutside, nil), codexTestUser("ext-u", "外部逃逸会话"),
	}, time.Now())
	linkPath := filepath.Join(defRoot, "archived_sessions", "rollout-link-"+codexTestIDOutside+".jsonl")
	if e := os.MkdirAll(filepath.Dir(linkPath), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.Symlink(outFile, linkPath); e != nil {
		t.Logf("symlink creation unavailable on this machine, skipping symlink assertion: %v", e)
		return
	}
	for _, r := range scanCodexLocalRooms() {
		if r.native == codexTestIDOutside {
			t.Fatal("symlinked external rollout was listed")
		}
	}
}
