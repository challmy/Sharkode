package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

func TestDelayedACPFixture(t *testing.T) {
	gate := os.Getenv("SHARKODE_QA_ACP_GATE")
	if gate == "" {
		return
	}
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		if _, e := os.Stat(gate); e == nil {
			TestACPFixture(t)
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestACPProgressiveTools(t *testing.T) {
	exe, e := os.Executable()
	if e != nil {
		t.Fatal(e)
	}
	home := isolateACPCatalogEnv(t)
	gate := filepath.Join(home, "gate")
	t.Setenv("TMPDIR", home)
	t.Setenv("GORACE", "atexit_sleep_ms=0")
	t.Setenv("SHARKODE_QA_ACP_GATE", gate)
	t.Setenv("CANVAS_FIXTURE", "1")
	h := newHost(&extraDesktop{})
	c := &h.canvas
	c.ensureEpoch(h.instance)
	c.registerWorkspace(object{"cwd": home}, object{})
	on := true
	for _, flag := range []string{"canvas-allowed", canvasACP, canvasACPWrite} {
		if _, e := panelSwitch(flag, &on); e != nil {
			t.Fatal(e)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	run := func(q canvasRequest) object {
		q.Session = h.instance
		raw, _ := json.Marshal(object{"_0": q})
		res := h.canvasRPC(ctx, raw, func(string, string) error { return nil })
		return co(co(co(res["state"])["_0"])["agentPage"])
	}
	started := time.Now()
	b := startACPListing(ctx, true, func() []acpProgram {
		return []acpProgram{{"Slow", exe, []string{"-test.run=^TestDelayedACPFixture$"}}, {"Fast", exe, []string{"-test.run=^TestACPFixture$"}}}
	})
	defer b.cancel()
	c.pendingACP = b
	b.codex = true
	b.next = "next-codex"
	first := canvasRequest{Op: "list", Cursor: b.token}
	page := run(first)
	rows, _ := page["threads"].([]object)
	if len(rows) != 1 || rows[0]["provider"] != "Fast" || page["more"] != true || cs(page["cursor"]) == first.Cursor {
		t.Fatal("early", page)
	}
	if run(first) != nil {
		t.Fatal("stale cursor accepted")
	}
	id := cs(rows[0]["id"])
	read := canvasRequest{Op: "read", Thread: id}
	if run(read)["thread"] == nil {
		t.Fatal("fast read blocked")
	}
	t.Log("read before slow tool released", time.Since(started))
	if e := os.WriteFile(gate, []byte("1"), 0600); e != nil {
		t.Fatal(e)
	}
	page = run(canvasRequest{Op: "list", Cursor: cs(page["cursor"])})
	rows, _ = page["threads"].([]object)
	if len(rows) != 1 || rows[0]["provider"] != "Slow" || page["cursor"] != b.next || !reflect.DeepEqual(page["providers"], []string{"Codex", "Fast", "Slow"}) || len(c.acpRooms) != 2 || run(read)["thread"] == nil {
		t.Fatal("final", page)
	}
}
