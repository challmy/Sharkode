package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNoListFixture(t *testing.T) {
	mode := os.Getenv("SHARKODE_QA_NO_LIST")
	if mode == "slow" {
		time.Sleep(acpDiscoveryLimit + 200*time.Millisecond)
	}
	if mode == "" {
		return
	}
	in := bufio.NewScanner(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	for in.Scan() {
		var q object
		if json.Unmarshal(in.Bytes(), &q) != nil {
			return
		}
		p := co(q["params"])
		res := object{}
		switch q["method"] {
		case "initialize":
			res = object{"protocolVersion": 1, "agentCapabilities": object{"loadSession": mode != "no-restore"}}
		case "session/list":
			code := -32601
			msg := "Method not found"
			if mode == "denied" {
				msg = "authentication required"
			}
			if mode == "failed" {
				code = -32603
			}
			out.Encode(object{"jsonrpc": "2.0", "id": q["id"], "error": object{"code": code, "message": msg}})
			continue
		case "session/new":
			if !filepath.IsAbs(cs(p["cwd"])) {
				return
			}
			res["sessionId"] = "room"
		case "session/load":
			if p["sessionId"] != "room" {
				return
			}
			data, _ := os.ReadFile("record")
			for _, s := range strings.Fields(string(data)) {
				for _, r := range []string{"user", "agent"} {
					text := s
					if r == "agent" {
						text = "agent-" + s
					}
					out.Encode(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": "room", "update": object{"sessionUpdate": r + "_message_chunk", "content": object{"type": "text", "text": text}}}})
				}
			}
		case "session/prompt":
			if p["sessionId"] != "room" {
				return
			}
			text := cs(co(ca(p["prompt"])[0])["text"])
			f, e := os.OpenFile("record", os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
			if e != nil {
				return
			}
			fmt.Fprintln(f, text)
			f.Close()
			out.Encode(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": "room", "update": object{"sessionUpdate": "agent_message_chunk", "content": object{"type": "text", "text": "agent-" + text}}}})
			res["stopReason"] = "end_turn"
		default:
			return
		}
		out.Encode(object{"jsonrpc": "2.0", "id": q["id"], "result": res})
	}
}
func TestACPWithoutListing(t *testing.T) {
	root := isolateACPCatalogEnv(t)
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	exe, e := os.Executable()
	if e != nil {
		t.Fatal(e)
	}
	program := acpProgram{"NoList", exe, []string{"-test.run=^TestNoListFixture$"}}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)

	on := true
	for _, key := range []string{"canvas-allowed", canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(key, &on); e != nil {
			t.Fatal(e)
		}
	}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		res := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	refresh := func(mode string) object {
		t.Setenv("SHARKODE_QA_NO_LIST", mode)
		b := startACPListing(context.Background(), true, func() []acpProgram { return []acpProgram{program} })
		c.pendingACP = b
		return run(canvasRequest{Op: "list", Cursor: b.token})
	}
	for _, mode := range []string{"denied", "failed", "no-restore"} {
		page := refresh(mode)
		if page == nil || len(c.acpProviders) != 0 {
			t.Fatal(mode, page)
		}
	}
	page := refresh("ok")
	if !strings.Contains(fmt.Sprint(page["detected"]), "不支持导入历史") || len(c.acpProviders) != 1 {
		t.Fatal(page)
	}
	projects, _ := page["workspaces"].([]object)
	if len(projects) != 1 || projects[0]["name"] != "Sharkode Canvas" {
		t.Fatal("no starting workspace", page)
	}
	folder := defaultACPProject(false)
	if _, e := os.Stat(folder); !os.IsNotExist(e) {
		t.Fatal("created on discovery")
	}
	create := canvasRequest{Op: "create", Provider: program.name, Workspace: cs(projects[0]["id"])}
	invalid := create
	invalid.Workspace = root
	if run(invalid) != nil {
		t.Fatal("raw path accepted")
	}
	id := cs(co(run(create)["thread"])["id"])
	if st, e := os.Stat(folder); e != nil || !st.IsDir() {
		t.Fatal("missing folder", e)
	}
	if id == "" {
		t.Fatal("creation unavailable")
	}
	for _, tag := range []string{"first", "second"} {
		listed := refresh("ok")
		next, _ := listed["workspaces"].([]object)
		if len(next) != 1 || next[0]["id"] != create.Workspace {
			t.Fatal("workspace changed", next)
		}
		threads, _ := listed["threads"].([]object)
		if len(threads) != 1 || threads[0]["id"] != id {
			t.Fatal("lost after refresh", threads)
		}
		view := canvasRequest{Op: "read", Thread: id}
		before := run(view)
		if before == nil {
			t.Fatal("no read")
		}
		if tag == "second" {
			path := filepath.Join(root, "home", "record")
			if e := os.WriteFile(path, []byte("first\nexternal\n"), 0600); e != nil {
				t.Fatal(e)
			}
			if run(canvasRequest{Op: "send", ID: uuid(), Thread: id, Text: "stale", Revision: cs(before["revision"])}) != nil {
				t.Fatal("stale send accepted")
			}
			before = run(view)
			if !strings.Contains(fmt.Sprint(before["lines"]), "agent-external") {
				t.Fatal("stale replay after refresh", before)
			}
		}
		if run(canvasRequest{Op: "send", ID: uuid(), Thread: id, Text: tag, Revision: cs(before["revision"])})["receipt"] != "accepted" {
			t.Fatal("failed send", tag)
		}
		for deadline := time.Now().Add(5 * time.Second); ; {
			result := run(view)
			if co(result["thread"])["phase"] == "turn_finished" {
				if !strings.Contains(fmt.Sprint(result["lines"]), "agent-"+tag) {
					t.Fatal("missing reply")
				}
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("timeout", result)
			}
			time.Sleep(30 * time.Millisecond)
		}
	}
	c.acpJobs = nil
	program.args = append(program.args, "-test.count=1")
	if threads, _ := refresh("ok")["threads"].([]object); len(threads) != 0 {
		t.Fatal("different program")
	}
	program.args = program.args[:1]
	on = false
	panelSwitch(canvasACPWrite, &on)
	if run(create) != nil {
		t.Fatal("write revoked")
	}
	c.ensureEpoch(uuid())
	if len(c.acpCreated) != 0 {
		t.Fatal("old connection retained")
	}
}

func TestACPColdStartup(t *testing.T) {
	if testing.Short() {
		t.Skip("delayed CLI fixture")
	}
	root := isolateACPCatalogEnv(t)
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	t.Setenv("SHARKODE_QA_NO_LIST", "slow")
	exe, e := os.Executable()
	if e != nil {
		t.Fatal(e)
	}
	program := acpProgram{"Slow", exe, []string{"-test.run=^TestNoListFixture$"}}
	ctx := context.Background()
	listing := startACPListing(ctx, true, func() []acpProgram { return []acpProgram{program} })
	defer listing.cancel()
	started := time.Now()
	err := program.read(ctx, func(pipe *acpReadPipe, load bool) error {
		room, e := pipe.call("session/new", object{"cwd": root, "mcpServers": []any{}}, nil)
		if e == nil && cs(room["sessionId"]) != "room" {
			return badACP
		}
		return e
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Log("foreground create", time.Since(started))
	<-listing.done
	if !strings.Contains(fmt.Sprint(listing.page["detected"]), "超时") {
		t.Fatal(listing.page)
	}
}
