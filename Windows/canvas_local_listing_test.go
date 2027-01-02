package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

type slowGravityDesktop struct {
	extraDesktop
	gate    chan struct{}
	started chan struct{}
}

func (d *slowGravityDesktop) gravitySummaries() ([]object, []string) {
	close(d.started)
	select {
	case <-d.gate:
	case <-time.After(2 * time.Second):
	}
	return d.extraDesktop.gravitySummaries()
}

func TestLocalListingProgress(t *testing.T) {
	for _, mode := range []string{"read", "revoke", "disconnect"} {
		t.Run(mode, func(t *testing.T) {
			path := os.Getenv("PATH")
			isolateACPCatalogEnv(t)
			if mode == "read" {
				t.Setenv("PATH", path)
				base, err := filepath.EvalSymlinks(os.Getenv("APPDATA"))
				if err != nil {
					t.Fatal(err)
				}
				t.Setenv("APPDATA", base)
				for rel, sql := range map[string]string{
					"Cursor/User/globalStorage/state.vscdb": `CREATE TABLE cursorDiskKV(key TEXT PRIMARY KEY,value BLOB);
              INSERT INTO cursorDiskKV VALUES('composerData:one','{"composerId":"one","conversation":[{"type":2,"text":"preview"}]}');`,
					"CherryStudio/Data/agents.db": `CREATE TABLE sessions(id,name,updated_at);CREATE TABLE session_messages(id,session_id,role,content,created_at);
              INSERT INTO sessions VALUES('one','demo',1780000000000);
              INSERT INTO session_messages VALUES('1','one','assistant','{"blocks":[{"type":"main_text","content":"preview"}]}','1');`,
				} {
					file := filepath.Join(os.Getenv("APPDATA"), filepath.FromSlash(rel))
					if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
						t.Fatal(err)
					}
					seedCanvasSQL(t, file, sql)
				}
			}
			d := &slowGravityDesktop{gate: make(chan struct{}), started: make(chan struct{})}
			h := newHost(d)
			c := &h.canvas
			c.ensureEpoch(h.instance)
			defer func() {
				c.stopListing()
				if c.timer != nil {
					c.timer.Stop()
				}
			}()
			on := true
			for _, key := range []string{canvasHistory, canvasACP, canvasClaude} {
				disabled := false
				if _, err := panelSwitch(key, &disabled); err != nil {
					t.Fatal(err)
				}
			}
			for _, name := range []string{"canvas-allowed", canvasExtra, canvasEditors, canvasCherry} {
				if _, e := panelSwitch(name, &on); e != nil {
					t.Fatal(e)
				}
			}
			c.call = func(method string, args object) (object, error) {
				return object{"data": []any{}, "nextCursor": "codex-next"}, nil
			}
			run := func(q canvasRequest) object {
				q.Session = h.instance
				raw, _ := json.Marshal(object{"_0": q})
				r := h.canvasRPC(context.Background(), raw, func(string, string) error { return nil })
				return co(co(co(r["state"])["_0"])["agentPage"])
			}
			start := time.Now()
			first := run(canvasRequest{Op: "list", ChatOptions: "includeWindows", ProgressiveList: true})
			elapsed := time.Since(start)
			t.Log("initial page", elapsed)
			select {
			case <-d.started:
			case <-time.After(time.Second):
				t.Fatal("no gravity scan")
			}
			if elapsed > time.Second || len(first["liveWindows"].([]object)) != 1 {
				close(d.gate)
				t.Fatal("history held up live window")
			}
			id := cs(first["liveWindows"].([]object)[0]["id"])
			if page := run(canvasRequest{Op: "read", Thread: id}); page == nil || page["lines"].([]object)[0]["text"] != "visible reply" {
				t.Fatal("live read failed")
			}
			token := cs(first["cursor"])
			if token == "" || token == "codex-next" {
				t.Fatal("premature pagination")
			}
			if mode == "read" {
				received := map[string]string{}
				for n := 0; n < 2 && len(received) < 2; n++ {
					page := run(canvasRequest{Op: "list", Cursor: token})
					for _, row := range page["threads"].([]object) {
						received[cs(row["provider"])] = cs(row["id"])
					}
					token = cs(page["cursor"])
				}
				for _, provider := range []string{"Cursor", "Cherry Studio"} {
					page := run(canvasRequest{Op: "read", Thread: received[provider]})
					if len(received[provider]) == 0 || page == nil || page["lines"].([]object)[0]["text"] != "preview" {
						t.Fatal("missing early database", provider, received, page)
					}
				}
				if time.Since(start) > time.Second {
					t.Fatal("slow history blocked databases")
				}
				t.Log("both databases opened", time.Since(start))
			}
			if mode == "revoke" {
				on = false
				panelSwitch(canvasExtra, &on)
			}
			if mode == "disconnect" {
				c.ensureEpoch(uuid())
			}
			close(d.gate)
			seen := 0
			for n := 0; n < 5 && token != "codex-next"; n++ {
				page := run(canvasRequest{Op: "list", Cursor: token})
				if mode == "disconnect" {
					if page != nil {
						t.Fatal("stale connection")
					}
					return
				}
				if page == nil {
					t.Fatal("continuation failed")
				}
				for _, row := range page["threads"].([]object) {
					if row["provider"] == "Antigravity" {
						seen++
					}
				}
				if run(canvasRequest{Op: "list", Cursor: token}) != nil {
					t.Fatal("cursor reused")
				}
				token = cs(page["cursor"])
			}
			if token != "codex-next" || mode == "read" && seen != 1 || mode == "revoke" && seen != 0 {
				t.Fatal(token, seen)
			}
		})
	}
}
