package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCherryAgentCanvas(t *testing.T) {
	old := os.Getenv("PATH")
	home, e := filepath.EvalSymlinks(isolateACPCatalogEnv(t))
	if e != nil {
		t.Fatal(e)
	}
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", home)
	t.Setenv("APPDATA", home)
	t.Setenv("PATH", old)
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	root, e := os.UserConfigDir()
	if e != nil {
		t.Fatal(e)
	}
	db := filepath.Join(root, "CherryStudio", "Data", "agents.db")
	config := filepath.Join(root, "Sharkode", "cherry-agent.json")
	for _, p := range []string{db, config} {
		if e := os.MkdirAll(filepath.Dir(p), 0700); e != nil {
			t.Fatal(e)
		}
	}
	paths, _ := json.Marshal([]string{root})
	seedCanvasSQL(t, db, `create table sessions(id,agent_id,name,updated_at,accessible_paths);
 create table session_messages(session_id,role,content);
 insert into sessions values ('A','agentA','A','2026-12-01T12:00:00Z',`+dbText(string(paths))+`),('B','agentB','B','2026-12-01T12:00:00Z',`+dbText(string(paths))+`);
 insert into session_messages select id,'assistant','{"blocks":[{"type":"main_text","content":"original"}]}' from sessions;`)
	var posts atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload struct{ Content string }
		if r.Header.Get("Authorization") != "Bearer local-test-token" || json.NewDecoder(r.Body).Decode(&payload) != nil {
			http.Error(w, "auth", 401)
			return
		}
		tag := strings.TrimPrefix(payload.Content, "ask-")
		id := "A"
		if tag == "beta" {
			id = "B"
		}
		if r.URL.Path != "/v1/agents/agent"+id+"/sessions/"+id+"/messages" || !(tag == "alpha" || tag == "beta" || tag == "gamma" || tag == "live1" || tag == "live2") {
			http.Error(w, "session", 400)
			return
		}
		posts.Add(1)
		if strings.HasPrefix(tag, "live") {
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprintf(w, `data: {"type":"text-start"}

data: {"type":"text-delta","text":"%s"}

data: {"type":"text-end"}

data: {"type":"finish","finishReason":"stop"}

data: [DONE]

`, tag)
			return
		}
		seedCanvasSQL(t, db, fmt.Sprintf(`insert into session_messages values('%s','user','{"blocks":[{"type":"main_text","content":"ask-%s"}]}'),('%s','assistant','{"blocks":[{"type":"main_text","content":"reply-%s"}]}');`, id, tag, id, tag))
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()
	_, port, _ := net.SplitHostPort(server.Listener.Addr().String())
	n, _ := strconv.Atoi(port)
	data, _ := json.Marshal(cherryConfig{n, "local-test-token", map[string]string{"A": "agentA", "B": "agentB"}})
	if e := os.WriteFile(config, data, 0600); e != nil {
		t.Fatal(e)
	}
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	on := true
	for _, flag := range []string{"canvas-allowed", canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(flag, &on); e != nil {
			t.Fatal(e)
		}
	}
	run := func(q canvasRequest) object {
		q.Session = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		res := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	p, count := findCatalogProgram(acpPrograms(), cherryBridgeName)
	if count != 1 {
		t.Fatal("missing adapter")
	}
	page := object{}
	rows := c.scanACP(context.Background(), page, []acpProgram{p})
	if len(rows) != 2 || len(c.acpProviders) != 0 {
		t.Fatal("wrong catalog", page)
	}
	ids := map[string]string{}
	for _, r := range rows {
		ids[cs(r["title"])] = cs(r["id"])
	}
	verifyAlternatingACP(t, run, ids["A"], ids["B"], c)
	view := canvasRequest{Op: "read", Thread: ids["A"]}
	for _, tag := range []string{"live1", "live2"} {
		before := run(view)
		if run(canvasRequest{Op: "send", Thread: ids["A"], Text: "ask-" + tag, ID: uuid(), Revision: cs(before["revision"])})["receipt"] != "accepted" {
			t.Fatal("transient resumption failed")
		}
		for deadline := time.Now().Add(8 * time.Second); ; {
			result := run(view)
			if time.Now().After(deadline) || co(result["thread"])["phase"] == "failed" {
				t.Fatal("stream failed", result["note"])
			}
			if co(result["thread"])["phase"] == "turn_finished" {
				if !strings.Contains(cs(result["note"]), "未在 Cherry Studio") || !strings.Contains(fmt.Sprint(result["lines"]), "live1") {
					t.Fatal("transient turn lost", result)
				}
				break
			}
			time.Sleep(40 * time.Millisecond)
		}
		job := c.acpJobs[ids["A"]]
		job.mu.Lock()
		job.ended = time.Now().Add(-time.Minute)
		job.mu.Unlock()
	}
	seedCanvasSQL(t, db, `insert into session_messages values('A','user','{"blocks":[{"type":"main_text","content":"desktop changed"}]}');`)
	if run(canvasRequest{Op: "send", Thread: ids["A"], Text: "ask-live2", ID: uuid(), Revision: cs(run(view)["revision"])}) != nil {
		t.Fatal("stale request accepted")
	}
	if !strings.Contains(fmt.Sprint(run(view)["lines"]), "desktop changed") {
		t.Fatal("stale cache retained")
	}
	if posts.Load() != 5 {
		t.Fatal("unexpected sends", posts.Load())
	}
	if e := os.Remove(config); e != nil {
		t.Fatal(e)
	}
	if run(canvasRequest{Op: "read", Thread: ids["A"]}) != nil {
		t.Fatal("revoked history still readable")
	}
	if _, n := findCatalogProgram(acpPrograms(), cherryBridgeName); n != 0 {
		t.Fatal("still listed")
	}
}
