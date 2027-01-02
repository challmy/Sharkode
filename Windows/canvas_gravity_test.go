package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGravityHistory(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"APPDATA", "HOME", "USERPROFILE", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	for i, src := range []string{"antigravity", "antigravity-cli"} {
		dir := filepath.Join(home, ".gemini", src, "brain", strings.Repeat(fmt.Sprint(i), 32), ".system_generated", "logs")
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		data := `{"type":"USER_INPUT","content":"<USER_REQUEST>你好</USER_REQUEST><SYSTEM_MESSAGE>hidden</SYSTEM_MESSAGE>","step_index":0}
{"type":"TOOL_RESULT","content":"hidden"}
{"type":"ERROR_MESSAGE","error":"secret123","step_index":-1}
`
		for k := 1; k <= 24; k++ {
			data += fmt.Sprintf("{\"type\":\"PLANNER_RESPONSE\",\"content\":\"答复 %d token=secret123\",\"step_index\":%d}\n", k, k)
		}
		if e := os.WriteFile(filepath.Join(dir, "transcript.jsonl"), []byte(data), 0600); e != nil {
			t.Fatal(e)
		}
	}
	h := newHost(&extraDesktop{})
	h.canvas.ensureEpoch(h.instance)
	defer func() {
		if h.canvas.timer != nil {
			h.canvas.timer.Stop()
		}
	}()
	run := func(op, id, before string) object {
		h.canvas.call = func(string, object) (object, error) { return nil, errors.New("offline") }
		a := object{"op": op, "thread": id, "session": h.instance, "before": before}
		if op == "list" {
			a["chatOptions"] = "includeWindows"
		}
		raw, _ := json.Marshal(object{"_0": a})
		res := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	set := func(k string, v bool) {
		if _, err := panelSwitch(k, &v); err != nil {
			t.Fatal(err)
		}
	}
	for _, key := range []string{canvasHistory} {
		disabled := false
		if _, err := panelSwitch(key, &disabled); err != nil {
			t.Fatal(err)
		}
	}
	set(canvasExtra, true)
	if len(run("list", "", "")["threads"].([]object)) != 1 {
		t.Fatal("old summary consent")
	}
	set(canvasHistory, true)
	rows := run("list", "", "")["threads"].([]object)
	if len(rows) != 3 {
		t.Fatal(rows)
	}
	for _, r := range rows[:2] {
		id := cs(r["id"])
		if r["access"] != "只读" || r["title"] != "你好" || strings.Contains(cs(r["preview"]), "secret") {
			t.Fatal(r)
		}
		p := run("read", id, "")
		items := p["lines"].([]object)
		if len(items) != 20 || p["more"] != true || strings.Contains(fmt.Sprint(items), "secret123") {
			t.Fatal(p)
		}
		old := run("read", id, cs(items[0]["id"]))["lines"].([]object)
		if len(old) != 6 || old[1]["role"] != "tool" || strings.Contains(fmt.Sprint(old), "secret123") || old[0]["text"] != "你好" || run("send", id, "") != nil {
			t.Fatal(old)
		}
	}
	id := cs(rows[0]["id"])
	set(canvasHistory, false)
	if run("read", id, "") != nil {
		t.Fatal("revoked")
	}
	set(canvasHistory, true)
	set(canvasExtra, false)
	if run("read", id, "") != nil {
		t.Fatal("revoked extra")
	}
	sum := sha256.Sum256([]byte("你好"))
	lines, _, _ := canvasLocalPage([]canvasLocalLine{{"1", "user", "你好啊"}}, canvasRequest{Offsets: map[string]canvasPosition{"1": {6, sum[:12]}}})
	if lines[0]["text"] != "啊" || lines[0]["offset"] != 6 {
		t.Fatal(lines)
	}
}

func TestGravityLongLocalLine(t *testing.T) {
	text := strings.Repeat("中文🙂abc", 4100)
	rows := []canvasLocalLine{{"a", "assistant", text}, {"b", "user", "next"}}
	q := canvasRequest{Thread: "local", Before: "b", Offsets: map[string]canvasPosition{}}
	var joined string
	for i := 0; i < 8; i++ {
		page := object{"eventCursor": "old"}
		fillLocalPage(rows, q, page)
		line := page["lines"].([]object)[0]
		offset, _ := line["offset"].(int)
		if offset != len(joined) {
			t.Fatal("invalid offset")
		}
		joined += cs(line["text"])
		if page["partialLine"] != true {
			if joined != text || cs(page["revision"]) == "" {
				t.Fatal("incomplete history")
			}
			return
		}
		if page["revision"] != nil || page["eventCursor"] != nil || !strings.HasPrefix(text, joined) {
			t.Fatal("invalid prefix")
		}
		sum := sha256.Sum256([]byte(joined))
		q.Offsets["a"] = canvasPosition{len(joined), sum[:12]}
	}
	t.Fatal("unbounded read")
}

func TestGravityDesktopIndexScope(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "USERPROFILE"} {
		t.Setenv(key, home)
	}
	active, hidden, cli := strings.Repeat("a", 32), strings.Repeat("b", 32), strings.Repeat("c", 32)
	for _, native := range []string{active, hidden, cli} {
		src := "antigravity"
		if native == cli {
			src = "antigravity-cli"
		}
		dir := filepath.Join(home, ".gemini", src, "brain", native, ".system_generated", "logs")
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "transcript.jsonl"), []byte(`{"type":"USER_INPUT","content":"<USER_REQUEST>test</USER_REQUEST>","step_index":0}`+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		index []string
		want  int
	}{
		{nil, 3}, {[]string{}, 1}, {[]string{active, active, active + "/../" + hidden}, 2},
	} {
		c := canvasClient{sources: map[string]canvasSource{}}
		rows := c.gravityHistory(nil, tc.index)
		if len(rows) != tc.want {
			t.Fatalf("got %d want %d", len(rows), tc.want)
		}
		for _, s := range c.sources {
			if tc.index != nil && s.history.session == hidden {
				t.Fatal("unindexed transcript exposed")
			}
		}
	}
}

func TestGravityMatchedACP(t *testing.T) {
	root := isolateACPCatalogEnv(t)
	home := filepath.Join(root, "home")
	native := uuid()
	path := filepath.Join(".gemini", "antigravity", "brain", native, ".system_generated", "logs", "transcript.jsonl")
	writeACPCatalogFile(t, filepath.Join(home, path), `{"type":"USER_INPUT","content":"<USER_REQUEST>local answer</USER_REQUEST>"}`+"\n")
	for _, key := range []string{"canvas-allowed", canvasACP, canvasACPWrite, canvasExtra, canvasHistory} {
		yes := true
		if _, e := panelSwitch(key, &yes); e != nil {
			t.Fatal(e)
		}
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.sources = map[string]canvasSource{}
	local := cs(c.gravityHistory(nil, []string{native})[0]["id"])
	id := "acp/matched"
	r := acpRoom{native: native, program: acpProgram{name: "Antigravity ACP", path: filepath.Join(home, "missing")}, cwd: home, load: true, summary: object{"id": id, "access": "只读", "provider": "Antigravity ACP"}}
	if exe := os.Getenv("SHARKODE_QA_AGY_NATIVE"); exe != "" {
		t.Setenv("TMPDIR", root)
		r.program = acpProgram{"Antigravity ACP", exe, []string{"acp", "--process-per-session", "--disable-telemetry"}}
	}
	batch := &acpListing{rows: []object{r.view(true)}, page: object{"detected": []string{}}}
	batch.scan.acpRooms = map[string]acpRoom{id: r}
	if rows := c.applyListing(batch, object{}); rows[0]["replacesLocalID"] != local || r.summary["replacesLocalID"] != nil {
		t.Fatal(rows)
	}
	// Conversely, a late local scan must not append another copy after ACP arrived.
	delayed := &localCatalog{permission: canvasExtra, history: true, rows: []object{c.sources[local].summary}}
	delayed.scan.sources = c.sources
	c.sources = map[string]canvasSource{}
	batch.published = map[string]bool{id: true}
	if got := c.applyLocalCatalog(batch, delayed, object{}); len(got) != 0 || c.sources[local].history.path == "" {
		t.Fatal("late history duplicate or lost fallback", got)
	}
	c.acpRooms["other"] = r
	if key, _ := c.gravityMatch(id); key != "" {
		t.Fatal("ambiguous UUID")
	}
	delete(c.acpRooms, "other")
	run := func(op string) object {
		raw, _ := json.Marshal(object{"_0": canvasRequest{Op: op, ID: uuid(), Thread: id, Session: h.instance, Text: map[string]string{"send": "test"}[op]}})
		res := h.canvasRPC(context.Background(), raw, nil)
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	check := func(page object, readonly bool) {
		lines, _ := page["lines"].([]object)
		if len(lines) != 1 || lines[0]["text"] != "local answer" || (co(page["thread"])["access"] == "只读") != readonly || page["_gravityLocal"] != nil {
			t.Fatal(page)
		}
	}
	check(run("read"), true)
	if run("send") != nil || c.acpJobs[id] != nil {
		t.Fatal("send during failed restore")
	}
	cache := c.acpHistory[id]
	cache.until = time.Now().Add(time.Minute)
	check(run("read"), false)
	if len(cache.rows) != 0 {
		t.Fatal("local transcript cached in ACP")
	}
	off := false
	if _, e := panelSwitch(canvasHistory, &off); e != nil {
		t.Fatal(e)
	}
	if p := run("read"); len(ca(p["lines"])) > 0 || p["note"] != nil {
		t.Fatal("revoked", p)
	}
}

func TestGravitySeparateCatalogs(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"HOME", "USERPROFILE"} {
		t.Setenv(key, home)
	}
	id := "aa111111-2222-3333-4444-555555555555"
	write := func(src string) {
		dir := filepath.Join(home, ".gemini", src, "brain", id, ".system_generated", "logs")
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(dir, "transcript.jsonl")
		if err := os.WriteFile(path, []byte(fmt.Sprintf("{\"type\":\"USER_INPUT\",\"content\":%q}\n", src)), 0600); err != nil {
			t.Fatal(err)
		}
		if src == "antigravity-cli" {
			stamp := time.Now().Add(time.Hour)
			if err := os.Chtimes(path, stamp, stamp); err != nil {
				t.Fatal(err)
			}
		}
	}
	write("antigravity-cli")
	for _, desktop := range []bool{false, true} {
		if desktop {
			write("antigravity")
		}
		c := canvasClient{sources: map[string]canvasSource{}}
		rows := c.gravityHistory([]object{gravityRow(id, "summary", "", 0)}, []string{id})
		if len(rows) != 1 {
			t.Fatalf("unexpected duplicate: %d", len(rows))
		}
		if !desktop && !strings.HasPrefix(cs(rows[0]["id"]), "summary/") {
			t.Error("CLI replaced desktop summary")
		}
		if desktop && cs(rows[0]["preview"]) != "antigravity" {
			t.Error("CLI replaced desktop transcript")
		}
	}
}

// Opt-in only. The driver passes the active desktop index via a private,
// temporary file. Never print conversation identifiers or contents.
func TestGravityInstalledCorpus(t *testing.T) {
	manifest := os.Getenv("SHARKODE_QA_GRAVITY_INDEX")
	if manifest == "" {
		t.Skip("run Tests/agent_gravity_catalog.py --live")
	}
	raw, e := os.ReadFile(manifest)
	var meta struct {
		Home string
		IDs  []string
	}
	if e != nil || json.Unmarshal(raw, &meta) != nil || !filepath.IsAbs(meta.Home) || len(meta.IDs) == 0 {
		t.Fatal("missing corpus")
	}
	root, e := os.OpenRoot(meta.Home)
	if e != nil {
		t.Fatal("missing home")
	}
	defer root.Close()
	counts := map[string]int{}
	readable := 0
	for _, native := range meta.IDs {
		if !filepath.IsLocal(native) || filepath.Base(native) != native {
			t.Fatal("bad metadata")
		}
		f := gravityFile{session: native, path: filepath.Join(".gemini", "antigravity", "brain", native, ".system_generated", "logs", "transcript.jsonl")}
		lines := gravityLines(root, f, 8<<20)
		if len(lines) > 0 {
			readable++
		}
		for _, line := range lines {
			counts[line.Role]++
		}
	}
	t.Log("Go desktop indexed", len(meta.IDs), "readable", readable, "roles", counts)
}

func TestGravityLargeTail(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	id := "aa111111-2222-3333-4444-555555555555"
	dir := filepath.Join(home, ".gemini", "antigravity", "brain", id, ".system_generated", "logs")
	if e := os.MkdirAll(dir, 0700); e != nil {
		t.Fatal(e)
	}
	path := filepath.Join(dir, "transcript.jsonl")
	answer := strings.Repeat("答复", 30000)
	data := fmt.Sprintf("{\"type\":\"PLANNER_RESPONSE\",\"content\":%q}", answer)
	if e := os.WriteFile(path, []byte(data), 0600); e != nil {
		t.Fatal(e)
	}
	c := canvasClient{sources: map[string]canvasSource{}}
	rows := c.gravityHistory([]object{gravityRow(id, "summary", "", 0)}, []string{id})
	if len(rows) != 1 || !strings.HasPrefix(cs(rows[0]["id"]), "history/") {
		t.Fatal("long answer downgraded to summary")
	}
	root := historyRoot()
	defer root.Close()
	file := c.sources[cs(rows[0]["id"])].history
	before := gravityLines(root, file, 8<<20)
	if err := os.WriteFile(path, []byte(data+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	after := gravityLines(root, file, 8<<20)
	if len(before) != 1 || len(after) != 1 || before[0].Text != answer || after[0].ID != before[0].ID {
		t.Fatal("unstable message identity after newline")
	}
}

func TestGravitySidecar(t *testing.T) {
	home := t.TempDir()
	for _, key := range []string{"APPDATA", "HOME", "USERPROFILE", "XDG_CONFIG_HOME"} {
		t.Setenv(key, home)
	}
	for _, key := range []string{"canvas-allowed", canvasExtra, canvasHistory, canvasACP, canvasACPWrite} {
		enabled := true
		if _, err := panelSwitch(key, &enabled); err != nil {
			t.Fatal(err)
		}
	}
	root := historyRoot()
	defer root.Close()
	session := uuid()
	path := filepath.Join(".gemini", "antigravity", "brain", session, ".system_generated", "logs", "transcript.jsonl")
	f := gravityFile{session: session, path: path}
	if gravityWritable(root, f) {
		t.Fatal("offline")
	}
	if err := root.MkdirAll(gravityInbox, 0700); err != nil {
		t.Fatal(err)
	}
	ready := filepath.Join(gravityInbox, "ready")
	if err := root.WriteFile(ready, []byte("1"), 0600); err != nil {
		t.Fatal(err)
	}
	if !gravityWritable(root, f) {
		t.Fatal("not detected")
	}
	cli := f
	cli.path = strings.Replace(path, "antigravity", "antigravity-cli", 1)
	if gravityWritable(root, cli) {
		t.Fatal("crossed CLI")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	done := make(chan string, 1)
	go func() { done <- gravityDeliver(ctx, root, f, "测试消息") }()
	for ctx.Err() == nil {
		files, _ := filepath.Glob(filepath.Join(home, gravityInbox, "*.request"))
		if len(files) == 0 {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		data, e := os.ReadFile(files[0])
		var q map[string]string
		if e != nil || json.Unmarshal(data, &q) != nil || q["session"] != session || q["text"] != "测试消息" {
			t.Fatal("bad envelope")
		}
		if err := os.WriteFile(strings.TrimSuffix(files[0], ".request")+".result", []byte("accepted"), 0600); err != nil {
			t.Fatal(err)
		}
		break
	}
	if <-done != "accepted" {
		t.Fatal("receipt missing")
	}
	disabled := false
	if _, err := panelSwitch(canvasACPWrite, &disabled); err != nil || gravityWritable(root, f) {
		t.Fatal("revoked")
	}
}
