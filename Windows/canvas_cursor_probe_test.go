package main

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

// Explicitly opt in with a profile root. This test opens only Cursor's DB,
// never sets sharing preferences and logs no names, messages, IDs, or paths.
func TestCursorProfileProbe(t *testing.T) {
	base := os.Getenv("SHARKODE_QA_CURSOR_APPDATA")
	if base == "" {
		t.Skip("set SHARKODE_QA_CURSOR_APPDATA to a local app-data root")
	}
	if !localClaudePath(base) {
		t.Fatal("expected local absolute app-data root")
	}
	root, err := os.OpenRoot(base)
	if err != nil {
		t.Fatal("profile unavailable")
	}
	defer root.Close()
	path := historyDB(root, filepath.Join("Cursor", "User", "globalStorage", "state.vscdb"))
	if path == "" {
		t.Fatal("no readable Cursor database")
	}
	start := time.Now()
	c := canvasClient{}
	rows := c.databaseSessions(root, false)
	sortACPRows(rows)
	elapsed := time.Since(start)
	if len(rows) == 0 {
		t.Fatal("no Cursor conversations available")
	}
	sample := rows[:min(5, len(rows))]
	readable, partial, empty, lines := 0, 0, 0, 0
	for _, row := range sample {
		id := cs(row["id"])
		entry, ok := c.editors[id]
		if !ok || entry.provider != "Cursor" || cs(row["access"]) != "只读" {
			t.Fatal("unexpected catalog binding")
		}
		body, clipped := entry.databaseMessages(root)
		if clipped {
			partial++
		}
		if len(body) == 0 {
			empty++
			continue
		}
		for _, line := range body {
			if line.Role != "assistant" && line.Role != "user" {
				t.Fatal("unexpected message role")
			}
		}
		page := object{}
		fillLocalPage(body, canvasRequest{Op: "read", Thread: id}, page)
		visible, _ := page["lines"].([]object)
		if len(visible) == 0 {
			t.Fatal("empty first page for readable conversation")
		}
		readable++
		lines += len(visible)
	}
	t.Logf("os=%s catalog=%d catalog_time=%s sampled=%d readable=%d empty=%d partial=%d first_page_lines=%d", runtime.GOOS, len(rows), elapsed, len(sample), readable, empty, partial, lines)
	if readable == 0 {
		t.Fatal("no readable conversation in sample")
	}
}
