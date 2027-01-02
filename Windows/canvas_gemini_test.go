package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

func TestGeminiIndexScope(t *testing.T) {
	home := filepath.Join(isolateACPCatalogEnv(t), "home")
	cwd := filepath.Join(home, "project")
	dir := filepath.Join(home, ".gemini", "tmp", "project")
	db, _ := json.Marshal(object{"projects": object{cwd: "project"}})
	writeACPCatalogFile(t, filepath.Join(home, ".gemini", "projects.json"), string(db))
	marker := writeACPCatalogFile(t, filepath.Join(dir, ".project_root"), cwd)
	path := filepath.Join(dir, "chats", "session-2026-12-26T08-08-abcdef12.jsonl")
	header := object{"sessionId": "abcdef12-3025-41ef-b90c-4516020bc9ab", "kind": "main", "projectHash": fmt.Sprintf("%x", sha256.Sum256([]byte(cwd)))}
	msg := func(text string) string {
		raw, _ := json.Marshal(object{"type": "user", "content": []object{{"text": text}}})
		return string(raw) + "\n"
	}
	setup := msg("<session_context>\nThis is the Gemini CLI. internal\n</session_context>")
	check := func(want int, body string) {
		t.Helper()
		raw, _ := json.Marshal(header)
		writeACPCatalogFile(t, path, string(raw)+"\n"+setup+body)
		got := geminiSessions(context.Background())
		if len(got) != want || want == 1 && cs(co(got[0])["title"]) != "first" {
			t.Fatal(got)
		}
	}
	check(0, "")
	check(1, msg("first"))
	header["kind"] = "subagent"
	check(0, msg("first"))
	header["kind"] = "main"
	writeACPCatalogFile(t, marker, cwd+"-other")
	check(0, msg("first"))
	writeACPCatalogFile(t, marker, cwd)
	header["projectHash"] = "other"
	check(0, msg("first"))
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(marker, path); err == nil {
		root := historyRoot()
		defer root.Close()
		if historyOpen(root, filepath.Join(".gemini", "tmp", "project", "chats", filepath.Base(path))) != nil {
			t.Fatal("followed linked chat")
		}
	}
}
