package main

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHarnessBundle(t *testing.T) {
	root := t.TempDir()
	file := filepath.Join(root, "index.js")
	keep := filepath.Join(root, "other")
	if err := os.WriteFile(keep, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := os.WriteFile(file, nil, 0600); err != nil {
			t.Fatal(err)
		}
		if err := syncCanvasBundle(root, false); err != nil {
			t.Fatal(err)
		}
		if b, _ := os.ReadFile(file); !strings.Contains(string(b), "sessionController.prompt") {
			t.Fatal("missing plugin")
		}
	}
	if err := syncCanvasBundle(root, true); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Fatal("not removed")
	}
	if _, err := os.Stat(keep); err != nil {
		t.Fatal(err)
	}
}
func TestHarnessBackground(t *testing.T) {
	a, b := "session-"+uuid(), uuid()
	for _, id := range []string{a, b, a} {
		client, server := net.Pipe()
		req := uuid()
		go func() {
			defer server.Close()
			var q map[string]string
			if json.NewDecoder(server).Decode(&q) == nil && q["op"] == "send" && q["requestId"] == req && q["sessionId"] == id && q["text"] == "hello" {
				server.Write([]byte("accepted\n"))
			}
		}()
		if !sendHarness(context.Background(), client, id, req, "hello") {
			t.Fatal("delivery failed")
		}
	}
}
func TestHarnessDesktopDiscovered(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("LOCALAPPDATA", dir)
	exe := filepath.Join(dir, "Programs", "DeepSeek Harness", "DeepSeek Harness.exe")
	asar := filepath.Join(filepath.Dir(exe), "resources", "app.asar")
	if err := os.MkdirAll(filepath.Dir(asar), 0700); err != nil {
		t.Fatal(err)
	}
	for _, file := range []string{exe, asar} {
		if err := os.WriteFile(file, nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if harnessExe() != exe {
		t.Fatal("desktop not found")
	}
	p := harnessCommand(exe, "--profile", "acp")
	if !strings.HasSuffix(p.args[1], "cli.js") || p.args[3] != "acp" {
		t.Fatal(p)
	}
}
