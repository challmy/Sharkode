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
		if len(old) != 5 || old[0]["text"] != "你好" || run("send", id, "") != nil {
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
