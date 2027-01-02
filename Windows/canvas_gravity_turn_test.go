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

func TestGravityTurnFixture(t *testing.T) {
	sid := os.Getenv("SHARKODE_AGY_TURN_FIXTURE")
	if sid == "" {
		return
	}
	in := bufio.NewScanner(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	for in.Scan() {
		var q object
		if json.Unmarshal(in.Bytes(), &q) != nil {
			return
		}
		params := co(q["params"])
		res := object{}
		switch q["method"] {
		case "initialize":
			res = object{"protocolVersion": 1, "agentCapabilities": object{"loadSession": true}}
		case "session/load":
			if cs(params["sessionId"]) != sid {
				return
			}
		case "session/prompt":
			if cs(params["sessionId"]) != sid || len(ca(params["prompt"])) != 1 {
				return
			}
			text := cs(co(ca(params["prompt"])[0])["text"])
			f, err := os.OpenFile("sent", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
			if err != nil {
				return
			}
			fmt.Fprintln(f, text)
			f.Close()
			out.Encode(object{"jsonrpc": "2.0", "method": "session/update", "params": object{"sessionId": sid, "update": object{"sessionUpdate": "agent_message_chunk", "content": object{"type": "text", "text": "reply-" + text}}}})
			res["stopReason"] = "end_turn"
		default:
			return
		}
		out.Encode(object{"jsonrpc": "2.0", "id": q["id"], "result": res})
	}
}

func TestGravityTurnFromLocalHistory(t *testing.T) {
	root := isolateACPCatalogEnv(t)
	home := filepath.Join(root, "home")
	native := uuid()
	t.Setenv("SHARKODE_AGY_TURN_FIXTURE", native)
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	path := filepath.Join(home, ".gemini", "antigravity", "brain", native, ".system_generated", "logs", "transcript.jsonl")
	history := "{\"type\":\"USER_INPUT\",\"step_index\":0,\"content\":\"local only\"}\n"
	writeACPCatalogFile(t, path, history)
	set := func(flag string, on bool) {
		if _, e := panelSwitch(flag, &on); e != nil {
			t.Fatal(e)
		}
	}
	for _, key := range []string{"canvas-allowed", canvasACP, canvasACPWrite, canvasExtra, canvasHistory} {
		set(key, true)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.sources = map[string]canvasSource{}
	if len(c.gravityHistory(nil, []string{native})) != 1 {
		t.Fatal("missing local history")
	}
	exe, e := os.Executable()
	if e != nil {
		t.Fatal(e)
	}
	id := "acp/test"
	c.acpRooms = map[string]acpRoom{id: {native: native, cwd: home, load: true, program: acpProgram{"Antigravity ACP", exe, []string{"-test.run=^TestGravityTurnFixture$"}}, summary: object{"id": id, "provider": "Antigravity ACP", "access": "只读"}}}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		q.Thread = id
		raw, _ := json.Marshal(object{"_0": q})
		res := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	read := func() object { return run(canvasRequest{Op: "read"}) }
	page := read()
	if !strings.Contains(fmt.Sprint(page["lines"]), "local only") || co(page["thread"])["access"] != nil || cs(page["revision"]) == "" {
		t.Fatal("fallback", page)
	}
	for _, tag := range []string{"one", "two"} {
		send := canvasRequest{Op: "send", ID: uuid(), Text: tag, Revision: cs(page["revision"])}
		if run(send)["receipt"] != "accepted" {
			t.Fatal("rejected empty ACP replay", tag)
		}
		if run(send)["receipt"] != "accepted" {
			t.Fatal("duplicate lost receipt")
		}
		for deadline := time.Now().Add(4 * time.Second); ; {
			page = read()
			if co(page["thread"])["phase"] == "turn_finished" {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal("not finished", page)
			}
			time.Sleep(20 * time.Millisecond)
		}
		text := fmt.Sprint(page["lines"])
		if strings.Count(text, "local only") != 1 || strings.Count(text, "reply-one") != 1 || !strings.Contains(text, "reply-"+tag) {
			t.Fatal("missing/duplicate", page)
		}
		if tag == "one" {
			history += "{\"type\":\"USER_INPUT\",\"step_index\":1,\"content\":\"one\"}\n{\"type\":\"PLANNER_RESPONSE\",\"step_index\":2,\"content\":\"reply-one\"}\n"
			if e := os.WriteFile(path, []byte(history), 0600); e != nil {
				t.Fatal(e)
			}
		}
	}
	set(canvasHistory, false)
	if strings.Contains(fmt.Sprint(read()["lines"]), "local only") {
		t.Fatal("revoked local history visible")
	}
	set(canvasHistory, true)
	if e := os.WriteFile(path, []byte(strings.ReplaceAll(history, "local only", "desktop changed")), 0600); e != nil {
		t.Fatal(e)
	}
	if run(canvasRequest{Op: "send", ID: uuid(), Text: "stale", Revision: cs(page["revision"])}) != nil {
		t.Fatal("sent stale")
	}
	data, e := os.ReadFile(filepath.Join(home, "sent"))
	if e != nil || string(data) != "one\ntwo\n" {
		t.Fatal("unexpected delivery", string(data), e)
	}
}
