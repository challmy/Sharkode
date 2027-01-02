package main

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestACPFixture(t *testing.T) {
	if os.Getenv("CANVAS_FIXTURE") != "1" {
		return
	}
	if os.Getenv("CANVAS_WAIT") == "1" {
		time.Sleep(10 * time.Second)
		return
	}
	s := bufio.NewScanner(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	for s.Scan() {
		var q object
		json.Unmarshal(s.Bytes(), &q)
		var r object
		switch q["method"] {
		case "initialize":
			r = object{"protocolVersion": 1, "agentCapabilities": object{"loadSession": true}}
		case "session/list":
			r = object{"sessions": []object{{"sessionId": "one", "cwd": os.TempDir(), "title": "foo"}, {"sessionId": "two", "cwd": "relative"}}}
			if os.Getenv("CANVAS_PARTIAL") == "1" {
				if co(q["params"])["cursor"] == "second" {
					return
				}
				r["nextCursor"] = "second"
			}
		case "session/load":
			if gate := os.Getenv("CANVAS_LOAD_GATE"); gate != "" {
				if os.WriteFile(gate+".started", []byte("1"), 0600) != nil {
					return
				}
				for {
					if _, e := os.Stat(gate); e == nil {
						break
					}
					time.Sleep(10 * time.Millisecond)
				}
			}
			for _, x := range [][3]string{{"two", "agent_message_chunk", "other"}, {"one", "agent_thought_chunk", "thought"}, {"one", "user_message_chunk", "question"}, {"one", "agent_message_chunk", "re"}, {"one", "agent_message_chunk", "ply"}} {
				out.Encode(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": x[0], "update": object{"sessionUpdate": x[1], "content": object{"type": "text", "text": x[2]}}}})
			}
			r = object{}
		case "session/prompt":
			out.Encode(object{"jsonrpc": "2.0", "id": 51, "method": "session/request_permission", "params": object{"sessionId": "one", "toolCall": object{"title": "test"}, "options": []object{{"kind": "allow_always", "optionId": "all"}, {"kind": "allow_once", "optionId": "once"}}}})
			if !s.Scan() {
				os.Exit(3)
			}
			var response object
			json.Unmarshal(s.Bytes(), &response)
			if co(co(response["result"])["outcome"])["optionId"] != "once" {
				os.Exit(4)
			}
			for _, part := range []string{"fixture ", "reply"} {
				out.Encode(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": "one", "update": object{"sessionUpdate": "agent_message_chunk", "content": object{"type": "text", "text": part}}}})
			}
			r = object{"stopReason": "end_turn"}
		default:
			os.Exit(2)
		}
		out.Encode(object{"jsonrpc": "2.0", "id": q["id"], "result": r})
	}
}
func TestACPBridge(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	t.Setenv("CANVAS_FIXTURE", "1")
	exe, _ := os.Executable()
	p := acpProgram{"Demo", exe, []string{"-test.run=^TestACPFixture$"}}
	ctx := context.Background()
	rooms, e := p.list(ctx)
	if e != nil || len(rooms) != 1 {
		t.Fatal(e, len(rooms))
	}
	h := newHost(&extraDesktop{})
	h.canvas.ensureEpoch(h.instance)
	for _, key := range []string{canvasACP, canvasACPWrite} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	h.canvas.acpRooms = rooms
	for k := range rooms {
		run := func(op string) object {
			raw, _ := json.Marshal(object{"_0": object{"op": op, "session": h.instance, "thread": k}})
			resp := h.canvasRPC(ctx, raw, nil)
			return co(co(co(resp["state"])["_0"])["agentPage"])
		}
		if run("read") != nil {
			t.Fatal("unexpected permission")
		}
		on := true
		panelSwitch(canvasACP, &on)
		lines := run("read")["lines"].([]object)
		if len(lines) != 2 || lines[0]["text"] != "question" || lines[1]["text"] != "reply" || run("send") != nil {
			t.Fatal(lines)
		}
		on = false
		panelSwitch(canvasACP, &on)
		if run("read") != nil {
			t.Fatal("cache after revoke")
		}
	}
	t.Setenv("CANVAS_WAIT", "1")
	timed, cancel := context.WithTimeout(ctx, 150*time.Millisecond)
	defer cancel()
	start := time.Now()
	if _, err := p.list(timed); err == nil || time.Since(start) > 3*time.Second {
		t.Fatal("timeout")
	}
}

func TestACPWithoutCodex(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell fixture")
	}
	dir := t.TempDir()
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME", "PATH"} {
		t.Setenv(key, dir)
	}
	exe, _ := os.Executable()
	t.Setenv("CANVAS_FIXTURE", "1")
	t.Setenv("MOCK_HOST", exe)
	script := []byte("#!/bin/sh\nexec \"$MOCK_HOST\" -test.run=^TestACPFixture$\n")
	for _, tool := range []string{"dsh.exe", "agy.exe", "gemini.exe", "qwen.exe"} {
		if err := os.WriteFile(filepath.Join(dir, tool), script, 0700); err != nil {
			t.Fatal(err)
		}
	}
	yes := true
	if _, err := panelSwitch(canvasACP, &yes); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{canvasExtra} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	h := newHost(&extraDesktop{})
	raw := []byte(`{"_0":{"op":"list","chatOptions":"includeWindows"}}`)
	r := h.canvasRPC(context.Background(), raw, nil)
	page := co(co(co(r["state"])["_0"])["agentPage"])
	rows, ok := page["threads"].([]object)
	if !ok || len(rows) != 4 || rows[0]["id"] == rows[1]["id"] || len(h.canvas.acpRooms) != 4 {
		t.Fatal(page)
	}
}

// Optional integration: the caller provides a temporary, pre-seeded DSH_HOME and a loopback model.
func TestCanvasOfficialDSH(t *testing.T) {
	path := os.Getenv("SHARK_TEST_DSH")
	if path == "" {
		t.Skip("no isolated DSH fixture")
	}
	if !strings.HasPrefix(os.Getenv("DEEPSEEK_BASE_URL"), "http://127.0.0.1:") || os.Getenv("DSH_HOME") != filepath.Join(os.Getenv("HOME"), ".dsh") || os.Getenv("DEEPSEEK_API_KEY") != "local-fixture" {
		t.Fatal("isolated fixture required")
	}
	prog := acpProgram{"DeepSeek Harness", path, []string{"--profile", "acp"}}
	rooms, e := prog.list(context.Background())
	if e != nil || len(rooms) != 1 {
		t.Fatal("list", e, len(rooms))
	}
	for id, r := range rooms {
		if r.summary["updated"] == int64(0) || r.summary["title"] == "DeepSeek Harness" {
			t.Fatal("missing dsh metadata")
		}
		if !r.resume {
			t.Fatal("no resume")
		}
		if rows := r.dshHistory(); len(rows) != 4 || rows[0].Text != "fixture" || rows[3].Text != "fixture reply" {
			t.Fatal("history", len(rows))
		}
		testACPTurn(t, id, r, false)
		if rows := r.dshHistory(); len(rows) != 6 || rows[5].Text != "fixture reply" {
			t.Fatal("persistence", len(rows))
		}
	}
}
func TestCanvasACPTurn(t *testing.T) {
	home := t.TempDir()
	for _, name := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(name, home)
	}
	t.Setenv("CANVAS_FIXTURE", "1")
	exe, _ := os.Executable()
	p := acpProgram{"Demo", exe, []string{"-test.run=^TestACPFixture$"}}
	rooms, e := p.list(context.Background())
	if e != nil || len(rooms) != 1 {
		t.Fatal(e)
	}
	for id, r := range rooms {
		testACPTurn(t, id, r, true)
	}
}
func testACPTurn(t *testing.T, id string, r acpRoom, approval bool) {
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.acpRooms = map[string]acpRoom{id: r}
	on := true
	for _, k := range []string{canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(k, &on); e != nil {
			t.Fatal(e)
		}
	}
	action := uuid()
	var phases []string
	rpc := func(op, text, prompt, revision string) object {
		raw, _ := json.Marshal(object{"_0": object{"thread": id, "id": action, "op": op, "session": h.instance, "text": text, "prompt": prompt, "revision": revision}})
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		resp := h.canvasRPC(ctx, raw, func(_, phase string) error { phases = append(phases, phase); return nil })
		return co(co(co(resp["state"])["_0"])["agentPage"])
	}
	rev := cs(rpc("read", "", "", "")["revision"])
	if rev == "" {
		t.Fatal("missing revision")
	}
	for _, op := range []string{"send", "send", "receipt"} {
		if rpc(op, "fixture", "", rev)["receipt"] != "accepted" {
			t.Fatal(op)
		}
	}
	if strings.Join(phases, ",") != "reserve,commit" {
		t.Fatal(phases)
	}
	if rpc("interrupt", "", "stale", "") != nil {
		t.Fatal("stale interrupt")
	}
	answered := false
	for end := time.Now().Add(18 * time.Second); time.Now().Before(end); {
		page := rpc("read", "", "", "")
		if q := co(page["question"]); q != nil {
			if answered || !approval {
				t.Fatal("unexpected approval")
			}
			if rpc("answer", "accept", "stale", "") != nil {
				t.Fatal("stale approval")
			}
			if rpc("answer", "accept", cs(q["id"]), "")["receipt"] != "accepted" {
				t.Fatal("approval")
			}
			answered = true
		}
		if co(page["thread"])["phase"] == "turn_finished" {
			rows := page["lines"].([]object)
			if answered != approval || len(rows) < 2 || rows[len(rows)-1]["text"] != "fixture reply" {
				t.Fatal("reply", len(rows), page["note"])
			}
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatal("timeout")
}

func TestCanvasDSHFilter(t *testing.T) {
	r := acpRoom{native: "example", cwd: "project"}
	log := `{"type":"session","version":4,"id":"example","cwd":"project"}
{"type":"user/message","seq":1,"surfaceOp":"append","data":{"role":"user","source":{"kind":"runtime-context"},"content":[{"type":"text","text":"hidden"}]}}
{"type":"user/message","seq":2,"surfaceOp":"append","data":{"role":"user","source":{"kind":"user"},"content":[{"type":"text","text":"hello"}]}}
{"type":"assistant/message","seq":3,"surfaceOp":"append","data":{"message":{"role":"assistant","source":{"kind":"model"},"content":[{"type":"thinking","text":"private"},{"type":"text","text":"hello back"}]}}}`
	rows := r.dshMessages(strings.NewReader(log))
	if len(rows) != 2 || rows[0].Text != "hello" || rows[1].Text != "hello back" {
		t.Fatal(rows)
	}
	r.cwd = "wrong"
	if r.dshMessages(strings.NewReader(log)) != nil {
		t.Fatal("wrong directory")
	}
}

func TestCanvasWaitReconnect(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(k, home)
	}
	on := true
	for _, k := range []string{canvasACP, canvasACPWrite} {
		if _, err := panelSwitch(k, &on); err != nil {
			t.Fatal(err)
		}
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	id := "acp/test"
	j := &acpTurn{turn: "test-turn", running: true, room: acpRoom{summary: object{"id": id}, resume: true}}
	c.acpRooms = map[string]acpRoom{id: j.room}
	c.acpJobs = map[string]*acpTurn{id: j}
	read := func(cursor string) object {
		raw, _ := json.Marshal(object{"_0": object{"op": "read", "thread": id, "session": h.instance, "eventCursor": cursor}})
		res := h.canvasRPC(context.Background(), raw, nil)
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	cursor := cs(read("")["eventCursor"])
	if cursor == "" {
		t.Fatal("missing cursor")
	}
	next := make(chan object, 1)
	go func() { next <- read(cursor) }()
	until := time.Now().Add(400 * time.Millisecond)
	for {
		j.mu.Lock()
		waiting := j.wake != nil
		j.mu.Unlock()
		if waiting {
			break
		}
		if time.Now().After(until) {
			t.Fatal("no wait")
		}
		time.Sleep(time.Millisecond)
	}
	if !c.mu.TryLock() {
		t.Fatal("blocked other operations")
	}
	c.mu.Unlock()
	j.mu.Lock()
	j.card = object{"id": "approval"}
	j.changed()
	j.mu.Unlock()
	select {
	case result := <-next:
		if co(result["question"])["id"] != "approval" {
			t.Fatal("lost approval")
		}
	case <-time.After(350 * time.Millisecond):
		t.Fatal("did not wake")
	}
	if co(read(cursor)["question"])["id"] != "approval" {
		t.Fatal("reconnect missed approval")
	}
}

func TestDSHAcrossRooms(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME", "DSH_HOME"} {
		t.Setenv(k, home)
	}
	on := true
	if _, err := panelSwitch(canvasACP, &on); err != nil {
		t.Fatal(err)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.acpRooms = map[string]acpRoom{}
	write := func(id, cwd string, texts ...string) {
		r := c.acpRooms[id]
		dir := filepath.Join(home, "sessions", "project", r.native)
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		file, err := os.Create(filepath.Join(dir, "session.v4.jsonl"))
		if err != nil {
			t.Fatal(err)
		}
		defer file.Close()
		enc := json.NewEncoder(file)
		enc.Encode(object{"type": "session", "version": 4, "id": r.native, "cwd": cwd})
		for i, text := range texts {
			role, source := "user", "user"
			if i%2 == 1 {
				role, source = "assistant", "model"
			}
			data := object{"role": role, "source": object{"kind": source}, "content": []object{{"type": "text", "text": text}}}
			if i%2 == 1 {
				data = object{"message": data}
			}
			enc.Encode(object{"type": role + "/message", "surfaceOp": "append", "seq": i, "data": data})
		}
	}
	read := func(id string) []object {
		raw, _ := json.Marshal(object{"_0": object{"op": "read", "thread": id, "session": h.instance}})
		res := h.canvasRPC(context.Background(), raw, nil)
		page := co(co(co(res["state"])["_0"])["agentPage"])
		if page == nil {
			t.Fatal("missing page", id)
		}
		return page["lines"].([]object)
	}
	for _, id := range []string{"acp/a", "acp/b", "acp/c", "acp/d", "acp/e"} {
		c.acpRooms[id] = acpRoom{native: "session-" + uuid(), cwd: home, program: acpProgram{name: "DeepSeek Harness"}, resume: true, summary: object{"id": id}}
		write(id, home, id, "initial")
		if lines := read(id); len(lines) != 2 || lines[0]["text"] != id {
			t.Fatal("bad room", id)
		}
	}
	// A bridge advertising load can still reject a session already open on desktop.
	r := c.acpRooms["acp/e"]
	r.load = true
	r.resume = false
	c.acpRooms["acp/e"] = r
	if lines := read("acp/e"); len(lines) != 2 || lines[0]["text"] != "acp/e" {
		t.Fatal("history unavailable with load capability")
	}
	if len(c.acpHistory) > 4 || read("acp/a")[0]["text"] != "acp/a" {
		t.Fatal("evicted thread")
	}
	id := "acp/a"
	write(id, home, "acp/a", "initial", "desktop", "reply")
	if lines := read(id); len(lines) != 4 || lines[3]["text"] != "reply" {
		t.Fatal("late desktop update")
	}
	write(id, "wrong", "private", "private")
	if len(read(id)) != 0 {
		t.Fatal("returned stale history")
	}
	c.acpJobs = map[string]*acpTurn{id: {room: c.acpRooms[id], turn: "t", rows: []canvasLocalLine{{"t-u", "user", "question"}}}}
	c.acpJobs[id].reply.WriteString("response")
	write(id, home, "question", "response", "desktop", "next")
	if rows := read(id); len(rows) != 4 || rows[1]["id"] != "t-a" || rows[3]["text"] != "next" {
		t.Fatal("phone handoff", rows)
	}
	write(id, home, "question", "response", "question", "response", "desktop", "next")
	if len(read(id)) != 2 {
		t.Fatal("ambiguous handoff")
	}
}

func TestDSHRevokeDuringRead(t *testing.T) {
	home := t.TempDir()
	for _, k := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME", "DSH_HOME"} {
		t.Setenv(k, home)
	}
	on := true
	if _, err := panelSwitch(canvasACP, &on); err != nil {
		t.Fatal(err)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	id := "acp/revoke"
	c.acpRooms = map[string]acpRoom{id: {native: "session-" + uuid(), cwd: home, program: acpProgram{name: "DeepSeek Harness"}, resume: true, summary: object{"id": id}}}
	raw, _ := json.Marshal(object{"_0": object{"op": "read", "thread": id, "session": h.instance}})
	for i := 0; i < cap(dshReaders); i++ {
		dshReaders <- struct{}{}
	}
	released := false
	release := func() {
		if !released {
			for i := 0; i < cap(dshReaders); i++ {
				<-dshReaders
			}
			released = true
		}
	}
	defer release()
	result := make(chan object, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	go func() { result <- h.canvasRPC(ctx, raw, nil) }()
	for {
		if ctx.Err() != nil {
			t.Fatal("reader held RPC lock")
		}
		if c.mu.TryLock() {
			started := c.acpHistory[id] != nil
			c.mu.Unlock()
			if started {
				break
			}
		}
		time.Sleep(time.Millisecond)
	}
	on = false
	if _, err := panelSwitch(canvasACP, &on); err != nil {
		t.Fatal(err)
	}
	release()
	select {
	case res := <-result:
		if co(co(res["state"])["_0"])["agentPage"] != nil {
			t.Fatal("page after revocation")
		}
	case <-ctx.Done():
		t.Fatal("read did not return")
	}
}

func TestACPNpmAdapters(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "local tools")
	t.Setenv("PATH", dir)
	t.Setenv("APPDATA", dir)
	install := func(path string) {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("fixture"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	node := filepath.Join(dir, "node.exe")
	install(node)
	want := map[string]string{"Qwen Code": "@qwen-code/qwen-code/cli-entry.js", "Gemini CLI": "@google/gemini-cli/bundle/gemini.js", "DeepSeek Harness": "@deepseek-ai/dsh/lib/bin.js"}
	for name, entry := range want {
		path := filepath.Join(dir, "npm", "node_modules", filepath.FromSlash(entry))
		install(path)
		want[name] = path
	}
	install(filepath.Join(dir, "opencode.cmd"))
	programs := acpPrograms()
	if len(programs) != 3 {
		t.Fatal(programs)
	}
	for _, p := range programs {
		if p.path != node || len(p.args) < 2 || p.args[0] != want[p.name] {
			t.Fatal(p)
		}
		if p.name != "DeepSeek Harness" && (len(p.args) != 2 || p.args[1] != "--acp") {
			t.Fatal(p)
		}
	}
	install(filepath.Join(dir, "qwen.exe"))
	programs = acpPrograms()
	if len(programs) != 3 || programs[2].path != filepath.Join(dir, "qwen.exe") || len(programs[2].args) != 1 {
		t.Fatal("native precedence", programs)
	}
}

func TestCanvasACPTime(t *testing.T) {
	for _, v := range []any{float64(1700000000), float64(1700000000123), "1700000000123", "2023-11-14T22:13:20.123Z"} {
		if acpTimestamp(object{"updatedAt": v}) != 1700000000 {
			t.Fatal(v)
		}
	}
	if acpTimestamp(object{"updatedAt": "bad", "createdAt": "1700000000"}) != 1700000000 || acpTimestamp(object{"updatedAt": 0}) != 0 {
		t.Fatal("timestamp fallback")
	}
}

func TestACPExtraPrograms(t *testing.T) {
	dir := t.TempDir()
	for _, k := range []string{"PATH", "APPDATA", "LOCALAPPDATA", "ProgramFiles"} {
		t.Setenv(k, dir)
	}
	install := func(rel string) {
		path := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("fixture"), 0700); err != nil {
			t.Fatal(err)
		}
	}
	install("node.exe")
	for _, rel := range []string{"@github/copilot/npm-loader.js", "opencode-ai/bin/opencode.exe", "@augmentcode/auggie/auggie-v2.mjs", "@qoder-ai/qodercli/bundle/qodercli.js"} {
		install("npm/node_modules/" + rel)
	}
	writeACPCatalogPE(t, filepath.Join(dir, "npm", "node_modules", "opencode-ai", "bin", "opencode.exe"))
	install("cursor-agent.cmd")
	if got := acpPrograms(); len(got) != 4 || got[0].name != "OpenCode" || got[1].name != "GitHub Copilot" || strings.Join(got[1].args[1:], " ") != "--acp --stdio" {
		t.Fatal(got)
	}
	for _, n := range strings.Fields("dsh agy opencode gemini qwen cursor-agent copilot codebuddy kimi kiro-cli cline auggie kilo goose vibe-acp junie qodercli devin muse droid") {
		install(n + ".exe")
	}
	seen := map[string]bool{}
	for _, a := range acpPrograms() {
		if seen[a.name] || filepath.Dir(a.path) != dir || filepath.Base(a.path) == "node.exe" {
			t.Fatal(a)
		}
		seen[a.name] = true
	}
	if len(seen) != 20 {
		t.Fatal(seen)
	}
}
func TestACPPartialPage(t *testing.T) {
	t.Setenv("CANVAS_FIXTURE", "1")
	t.Setenv("CANVAS_PARTIAL", "1")
	exe, _ := os.Executable()
	p := acpProgram{"Demo", exe, []string{"-test.run=^TestACPFixture$"}}
	home := t.TempDir()
	for _, key := range []string{"HOME", "APPDATA", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	var c canvasClient
	page := object{}
	rows := c.scanACP(context.Background(), page, []acpProgram{p})
	hints := page["detected"].([]string)
	if len(rows) != 1 || len(c.acpRooms) != 1 || len(hints) != 1 || !strings.Contains(hints[0], "部分会话") {
		t.Fatal(rows, hints)
	}
}
func TestExtraEditorNames(t *testing.T) {
	for _, name := range []string{"Code - Insiders", "VSCodium", "Trae-CN"} {
		if !canvasApp(name) {
			t.Fatal(name)
		}
	}
	if canvasApp("VSCodium Backup") {
		t.Fatal("unrelated tool")
	}
}

func TestACPReplayRevokeWhileLoading(t *testing.T) {
	home := isolateACPCatalogEnv(t)
	gate := filepath.Join(home, "gate")
	t.Setenv("CANVAS_LOAD_GATE", gate)
	t.Setenv("CANVAS_FIXTURE", "1")
	exe, _ := os.Executable()
	on := true
	for _, key := range []string{"canvas-allowed", canvasACP} {
		if _, e := panelSwitch(key, &on); e != nil {
			t.Fatal(e)
		}
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	id := "acp/slow"
	c.acpRooms = map[string]acpRoom{id: {program: acpProgram{"Demo", exe, []string{"-test.run=^TestACPFixture$"}}, native: "one", load: true, cwd: home, summary: object{"id": id}}}
	raw, _ := json.Marshal(object{"_0": canvasRequest{Op: "read", Thread: id, Session: h.instance}})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	result := make(chan object, 2)
	read := func() { result <- h.canvasRPC(ctx, raw, nil) }
	go read()
	for {
		if _, e := os.Stat(gate + ".started"); e == nil {
			break
		}
		if ctx.Err() != nil {
			t.Fatal("fixture not started")
		}
		time.Sleep(time.Millisecond)
	}
	if !c.mu.TryLock() {
		t.Fatal("slow replay held shared RPC lock")
	}
	entry := c.acpHistory[id]
	before := entry.used
	c.mu.Unlock()
	go read()
	for {
		c.mu.Lock()
		waiting := entry.used.After(before)
		c.mu.Unlock()
		if waiting {
			break
		}
		if ctx.Err() != nil {
			t.Fatal("second read blocked")
		}
		time.Sleep(time.Millisecond)
	}
	if len(acpReplaySlots) != 1 {
		t.Error("duplicate process")
	}
	on = false
	if _, e := panelSwitch(canvasACP, &on); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(gate, nil, 0600); e != nil {
		t.Fatal(e)
	}
	for i := 0; i < 2; i++ {
		select {
		case res := <-result:
			if co(co(res["state"])["_0"])["agentPage"] != nil {
				t.Error("revoked read leaked")
			}
		case <-ctx.Done():
			t.Fatal("timeout")
		}
	}
	if len(entry.rows) != 0 {
		t.Error("revoked data cached")
	}
}
