//go:build !windows

package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestColdCatalog(t *testing.T) {
	for _, mode := range []string{"gate", "official"} {
		t.Run(mode, func(t *testing.T) {
			original := os.Getenv("PATH")
			root := isolateACPCatalogEnv(t)
			t.Setenv("CODEX_HOME", filepath.Join(root, "home"))
			gate := filepath.Join(root, "release")
			if mode == "gate" {
				t.Setenv("QA_GATE", gate)
				writeACPCatalogFile(t, filepath.Join(root, "bin", "codex"), `#!/bin/sh
read -r request
echo '{"id":1,"result":{}}'
read -r notice
read -r request
i=0
while [ ! -f "$QA_GATE" ] && [ "$i" -lt 80 ];do /bin/sleep .02;i=$((i+1));done
echo '{"id":2,"result":{"data":[{"id":"room","name":"demo","source":"cli"}],"nextCursor":"more-codex"}}'
read -r request
echo '{"id":3,"result":{"data":[{"id":"two","source":"cli"}]}}'
`)
			} else {
				if os.Getenv("SHARKODE_TEST_CLI") != "1" {
					t.Skip("optional local Codex")
				}
				t.Setenv("PATH", original)
				if _, e := exec.LookPath("codex"); e != nil {
					t.Fatal(e)
				}
			}
			h := newHost(&extraDesktop{})
			c := &h.canvas
			c.ensureEpoch(h.instance)
			defer func() {
				c.stopListing()
				if c.timer != nil {
					c.timer.Stop()
				}
				c.disconnect()
			}()
			on := true
			for _, flag := range []string{"canvas-allowed", canvasExtra} {
				if _, e := panelSwitch(flag, &on); e != nil {
					t.Fatal(e)
				}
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
			if elapsed > time.Second || len(first["liveWindows"].([]object)) != 1 {
				t.Fatal("blocked first page", elapsed)
			}
			seen := map[string]bool{}
			cursor := cs(first["cursor"])
			for n := 0; n < 8 && cursor != ""; n++ {
				page := run(canvasRequest{Op: "list", Cursor: cursor})
				if page == nil {
					t.Fatal("missing list")
				}
				for _, r := range page["threads"].([]object) {
					id := cs(r["id"])
					if seen[id] {
						t.Fatal("duplicate")
					}
					seen[id] = true
					if r["provider"] == "Antigravity" && mode == "gate" {
						if time.Since(start) > time.Second {
							t.Fatal("cold startup stalled other page")
						}
						if err := os.WriteFile(gate, nil, 0600); err != nil {
							t.Fatal(err)
						}
					}
				}
				cursor = cs(page["cursor"])
			}
			if cursor != "" || c.call == nil || mode == "gate" && (!seen["room"] || !seen["two"]) {
				t.Fatal("connection or pagination missing")
			}
			t.Log("first", elapsed, "complete", time.Since(start))
			if mode == "official" {
				if _, err := c.call("thread/list", canvasListParams("")); err != nil {
					t.Fatal("transferred connection", err)
				}
			}
		})
	}
}
