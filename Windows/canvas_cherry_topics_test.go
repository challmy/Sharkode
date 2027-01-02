package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"testing"
)

func TestCherryTopicsHost(t *testing.T) {
	rootPath, chrome := os.Getenv("CANVAS_TEST_DB_ROOT"), os.Getenv("CANVAS_TEST_BROWSER")
	if rootPath == "" || chrome == "" {
		t.Skip("run Tests/cherry_host.py with Chrome")
	}
	root, err := os.OpenRoot(rootPath)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	ctx := context.Background()
	snapshot, err := collectCherryTopics(ctx, root, chrome)
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.rows) != 32 {
		t.Fatal(len(snapshot.rows))
	}
	// Collect both disposable snapshots in the same environment. Replacing
	// HOME and PATH for the fake host can hang the reader during teardown.
	var updated *cherrySnapshot
	if next := os.Getenv("CANVAS_TEST_NEXT_ROOT"); next != "" {
		root2, err := os.OpenRoot(next)
		if err != nil {
			t.Fatal(err)
		}
		defer root2.Close()
		updated, err = collectCherryTopics(ctx, root2, chrome)
		if err != nil {
			t.Fatal(err)
		}
	}
	isolateACPCatalogEnv(t)
	h := newHost(&extraDesktop{})
	h.topics = snapshot
	h.canvas.call = func(string, object) (object, error) { return nil, errors.New("offline") }
	on := true
	if _, err = panelSwitch("canvas-allowed", &on); err != nil {
		t.Fatal(err)
	}
	rpc := func(op, id string, before ...string) object {
		q := canvasRequest{Op: op, Thread: id, ID: uuid(), Session: h.instance}
		if len(before) > 0 {
			q.Before = before[0]
		}
		if op == "list" {
			q.ChatOptions = "includeWindows"
		}
		if op == "send" {
			q.Text = "test"
		}
		raw, _ := json.Marshal(object{"_0": q})
		reply := h.canvasRPC(ctx, raw, nil)
		return co(co(co(reply["state"])["_0"])["agentPage"])
	}
	page := rpc("list", "")
	rows, ok := page["threads"].([]object)
	if !ok || len(rows) != 32 || rows[0]["title"] != "问题34" {
		t.Fatal("catalog unavailable", len(rows))
	}
	id := cs(rows[0]["id"])
	read := rpc("read", id)
	if read["note"] != "普通助手快照 · 仅显示部分消息，完整记录请在电脑查看。" {
		t.Fatal("missing partial notice")
	}
	lines, ok := read["lines"].([]object)
	if !ok || len(lines) != 2 || lines[1]["text"] != "答复34\n| x | y |" {
		t.Fatal("wrong transcript")
	}
	if rpc("send", id) != nil {
		t.Fatal("snapshot writable")
	}
	if updated != nil {
		h.Lock()
		h.topics = updated
		h.Unlock()
		latest := rpc("read", id)
		current, ok := latest["lines"].([]object)
		if !ok || latest["more"] != true || len(current) != 20 || cs(current[19]["text"]) != "changed" || current[19]["id"] == lines[1]["id"] {
			t.Fatal("stale refresh")
		}
		if rpc("read", id, cs(lines[1]["id"])) != nil || rpc("read", cs(rows[1]["id"])) != nil {
			t.Fatal("stale page or deleted topic")
		}
		older := rpc("read", id, cs(current[0]["id"]))
		if head, ok := older["lines"].([]object); !ok || len(head) != 6 || cs(head[0]["text"]) != "new 0" {
			t.Fatal("new cursor")
		}
	}
	if err = h.setTopics(ctx, false); err != nil || rpc("read", id) != nil {
		t.Fatal("not revoked")
	}
	h.topics = snapshot
	h.setAllowed(false)
	if h.topicCount() != 0 {
		t.Fatal("persisted after disconnect")
	}
}
