package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

var geminiSession = regexp.MustCompile("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")

func geminiSetup(text string) bool {
	text = strings.TrimSpace(text)
	return strings.HasPrefix(text, "<session_context>") && strings.HasSuffix(text, "</session_context>") && strings.Contains(text, "This is the Gemini CLI.")
}

// Gemini CLI 0.74 implements load but not list. Read only a bounded local
// prefix to identify main sessions. Always use ACP to fetch the conversation.
func geminiSessions(ctx context.Context) []any {
	root := historyRoot()
	if root == nil {
		return nil
	}
	defer root.Close()
	read := func(path string, limit int64) []byte {
		f := historyOpen(root, path)
		if f == nil {
			return nil
		}
		defer f.Close()
		b, e := io.ReadAll(io.LimitReader(f, limit+1))
		if e != nil || int64(len(b)) > limit {
			return nil
		}
		return b
	}
	var index struct{ Projects map[string]string }
	if json.Unmarshal(read(filepath.Join(".gemini", "projects.json"), 512<<10), &index) != nil || len(index.Projects) > 2048 {
		return nil
	}
	type entry struct {
		path, cwd string
		stamp     int64
	}
	var files []entry
	for cwd, dir := range index.Projects {
		if len(files) >= 4096 {
			break
		}
		if ctx.Err() != nil {
			return nil
		}
		if !localClaudePath(cwd) || len(cwd) > 4096 || dir == "" || dir == "." || dir == ".." || strings.ContainsAny(dir, "/\\:") {
			continue
		}
		base := filepath.Join(".gemini", "tmp", dir)
		if string(read(filepath.Join(base, ".project_root"), 4096)) != cwd {
			continue
		}
		folder := filepath.Join(base, "chats")
		for _, f := range editorEntries(root, folder) {
			if !strings.HasPrefix(f.Name(), "session-") || !strings.HasSuffix(f.Name(), ".jsonl") {
				continue
			}
			if info, e := f.Info(); e == nil && info.Mode().IsRegular() {
				files = append(files, entry{filepath.Join(folder, f.Name()), cwd, info.ModTime().Unix()})
			}
		}
	}
	sort.Slice(files, func(i, j int) bool { return files[i].stamp > files[j].stamp })
	var rows []any
	for _, file := range files[:min(96, len(files))] {
		if ctx.Err() != nil || len(rows) >= 24 {
			break
		}
		if row := geminiHeader(root, file.path, file.cwd, file.stamp); row != nil {
			rows = append(rows, row)
		}
	}
	return rows
}
func geminiHeader(root *os.Root, path, cwd string, stamp int64) object {
	f := historyOpen(root, path)
	if f == nil {
		return nil
	}
	defer f.Close()
	scan := bufio.NewScanner(io.LimitReader(f, 65536))
	var h struct{ SessionID, ProjectHash, Kind string }
	if !scan.Scan() || json.Unmarshal(scan.Bytes(), &h) != nil || h.Kind != "main" || !geminiSession.MatchString(h.SessionID) ||
		!strings.HasSuffix(path, "-"+h.SessionID[:8]+".jsonl") || h.ProjectHash != fmt.Sprintf("%x", sha256.Sum256([]byte(cwd))) {
		return nil
	}
	for scan.Scan() {
		var row struct {
			Type    string
			Content []struct{ Text string }
		}
		if json.Unmarshal(scan.Bytes(), &row) != nil || row.Type != "user" || len(row.Content) == 0 {
			continue
		}
		text := strings.TrimSpace(row.Content[0].Text)
		if text != "" && !geminiSetup(text) {
			return object{"sessionId": h.SessionID, "cwd": cwd, "title": short(canvasRedact(text), 80), "updatedAt": stamp}
		}
	}
	return nil
}
