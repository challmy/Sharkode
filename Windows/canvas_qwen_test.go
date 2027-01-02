package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGeminiOfficialCanvas(t *testing.T) {
	if os.Getenv("SHARKODE_QA_GEMINI_JS") == "" {
		t.Skip("run Tests/agent_qwen.py with --gemini --go")
	}
	if os.Getenv("GEMINI_API_KEY") != "fixture" || !strings.HasPrefix(os.Getenv("GOOGLE_GEMINI_BASE_URL"), "http://127.0.0.1:") {
		t.Fatal("use the local Gemini fixture")
	}
	officialProjectCanvas(t, true)
}
func TestQwenOfficialCanvas(t *testing.T) { officialProjectCanvas(t, false) }
func officialProjectCanvas(t *testing.T, gemini bool) {
	cli := os.Getenv("SHARKODE_QA_QWEN_JS")
	if gemini {
		cli = os.Getenv("SHARKODE_QA_GEMINI_JS")
	}
	if cli == "" {
		t.Skip("set path to extracted Qwen Code cli-entry.js")
	}
	node, err := exec.LookPath("node")
	if err != nil {
		t.Fatal(err)
	}
	root := isolateACPCatalogEnv(t)
	home := filepath.Join(root, "home")
	t.Setenv("PATH", filepath.Dir(node)+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("TMPDIR", root)
	t.Setenv("OPENAI_BASE_URL", localChatEndpoint(t))
	t.Setenv("OPENAI_API_KEY", "local-fixture")
	t.Setenv("OPENAI_MODEL", "qa")
	t.Setenv("QWEN_CODE_NO_AUTO_UPDATE", "1")
	t.Setenv("NO_PROXY", "127.0.0.1,localhost")
	writeACPCatalogFile(t, filepath.Join(home, ".qwen", "settings.json"), `{"security":{"auth":{"selectedType":"openai"}},"model":{"name":"qa"},"general":{"enableAutoUpdate":false},"telemetry":{"enabled":false}}`)
	if gemini {
		t.Setenv("GEMINI_CLI_HOME", home)
		writeACPCatalogFile(t, filepath.Join(home, ".gemini", "settings.json"), `{"security":{"auth":{"selectedType":"gemini-api-key"}},"general":{"enableAutoUpdate":false},"telemetry":{"enabled":false}}`)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	defer c.ensureEpoch(uuid())
	proj := filepath.Join(home, "project-a")
	other := filepath.Join(home, "project-b")
	for _, path := range []string{proj, other} {
		if e := os.MkdirAll(path, 0700); e != nil {
			t.Fatal(e)
		}
		c.registerWorkspace(object{"cwd": path}, object{})
	}
	on := true
	for _, flag := range []string{"canvas-allowed", canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(flag, &on); e != nil {
			t.Fatal(e)
		}
	}
	p := acpProgram{"Qwen Code", node, []string{cli, "--acp"}}
	if gemini {
		p = acpProgram{"Gemini CLI", node, []string{cli, "-m", "gemini-2.5-flash", "--acp"}}
	}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		r := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		page := co(co(co(r["state"])["_0"])["agentPage"])
		if page == nil {
			t.Fatalf("rejected %s %v", q.Op, r["rejected"])
		}
		return page
	}
	refresh := func() object {
		b := startACPListing(context.Background(), true, func() []acpProgram { return []acpProgram{p} })
		b.codex = true
		c.pendingACP = b
		return run(canvasRequest{Op: "list", Cursor: b.token})
	}
	page := refresh()
	if c.acpProviders[p.name].name == "" {
		t.Fatal("unavailable", page["detected"])
	}
	create := canvasRequest{Op: "create", Workspace: canvasKey("project/" + proj), Provider: p.name}
	a := cs(co(run(create)["thread"])["id"])
	run(canvasRequest{Op: "read", Thread: a})
	create.Workspace = canvasKey("project/" + other)
	b := cs(co(run(create)["thread"])["id"])
	if a == "" || b == "" || a == b {
		t.Fatal("session identity")
	}
	if rows := refresh()["threads"].([]object); len(rows) != 2 {
		t.Fatal("lost pending rooms", len(rows))
	}
	verifyAlternatingACP(t, run, a, b, c)
	if gemini {
		c.mu.Lock()
		c.acpCreated = nil
		c.acpHistory = nil
		c.acpRooms = nil
		c.mu.Unlock()
	}
	if rows := refresh()["threads"].([]object); len(rows) != 2 {
		t.Fatal("missing stored rooms", len(rows))
	}
	for _, id := range []string{a, b} {
		if _, ok := c.acpRooms[id]; !ok {
			t.Fatal("changed identity")
		}
	}
	if gemini {
		for _, id := range []string{a, b} {
			page := run(canvasRequest{Op: "read", Thread: id})
			if strings.Contains(fmt.Sprint(page["lines"]), "<session_context>") {
				t.Fatal("leaked startup context")
			}
		}
		before := run(canvasRequest{Op: "read", Thread: b})
		if run(canvasRequest{Op: "send", Thread: b, Text: "ask-delta", ID: uuid(), Revision: cs(before["revision"])})["receipt"] != "accepted" {
			t.Fatal("resume rejected")
		}
		until := time.Now().Add(15 * time.Second)
		for time.Now().Before(until) {
			page := run(canvasRequest{Op: "read", Thread: b})
			if cs(co(page["thread"])["phase"]) == "turn_finished" {
				text := fmt.Sprint(page["lines"])
				if !strings.Contains(text, "reply-delta") || !strings.Contains(text, "reply-beta") || strings.Contains(text, "reply-alpha") {
					t.Fatal("incorrect resumed thread")
				}
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
		t.Fatal("resume timeout")
	}
	empty := cs(co(run(create)["thread"])["id"])
	s := c.unsent[empty]
	if s == nil {
		t.Fatal("missing pending session")
	}
	off := false
	if _, e := panelSwitch(canvasACPWrite, &off); e != nil {
		t.Fatal(e)
	}
	select {
	case <-s.done:
	case <-time.After(5 * time.Second):
		t.Fatal("pending process outlived permission")
	}
}
