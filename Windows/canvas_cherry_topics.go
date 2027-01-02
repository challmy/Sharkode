package main

import (
	"context"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

//go:embed cherry-topics.html
var topicReader []byte

type cherrySnapshot struct {
	rows    []object
	threads map[string][]canvasLocalLine
	partial map[string]bool
}

var errTopics = errors.New("无法读取普通助手记录，请检查 Edge 或 Chrome，并关闭 Cherry Studio 后重试。")
var topicFile = regexp.MustCompile(`^(CURRENT|MANIFEST-[0-9]+|[0-9]+\.(ldb|log|sst))$`)

func browserForTopics() string {
	for _, key := range []string{"ProgramFiles(x86)", "ProgramFiles", "ProgramW6432"} {
		base := os.Getenv(key)
		if !filepath.IsAbs(base) || !localClaudePath(base) {
			continue
		}
		for _, file := range []string{"Microsoft/Edge/Application/msedge.exe", "Google/Chrome/Application/chrome.exe"} {
			path := filepath.Join(base, file)
			if info, e := os.Stat(path); e == nil && info.Mode().IsRegular() {
				return path
			}
		}
	}
	return ""
}

func collectCherryTopics(ctx context.Context, root *os.Root, browser string) (*cherrySnapshot, error) {
	if browser == "" || root == nil {
		return nil, errTopics
	}
	const folder = "file__0.indexeddb.leveldb"
	rel := filepath.Join("CherryStudio", "IndexedDB", folder)
	dir, e := root.Open(rel)
	if e != nil {
		return nil, errTopics
	}
	entries, e := dir.ReadDir(2049)
	dir.Close()
	if (e != nil && e != io.EOF) || len(entries) > 2048 {
		return nil, errTopics
	}
	work, e := os.MkdirTemp("", "sharkode-topics-*")
	if e != nil {
		return nil, errTopics
	}
	defer os.RemoveAll(work)
	profile := filepath.Join(work, "profile")
	dest := filepath.Join(profile, "Default", "IndexedDB", folder)
	if os.MkdirAll(dest, 0700) != nil {
		return nil, errTopics
	}
	var budget int64 = 128 << 20
	for _, entry := range entries {
		if !topicFile.MatchString(entry.Name()) {
			continue
		}
		f, e := root.Open(filepath.Join(rel, entry.Name()))
		if e != nil {
			return nil, errTopics
		}
		st, e := f.Stat()
		if e != nil || !st.Mode().IsRegular() || entry.Type()&os.ModeSymlink != 0 || st.Size() > budget {
			f.Close()
			return nil, errTopics
		}
		out, e := os.OpenFile(filepath.Join(dest, entry.Name()), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if e != nil {
			f.Close()
			return nil, errTopics
		}
		n, e := io.CopyN(out, f, st.Size())
		f.Close()
		if out.Close() != nil || e != nil {
			return nil, errTopics
		}
		budget -= n
	}
	html := filepath.Join(work, "index.html")
	if os.WriteFile(html, topicReader, 0600) != nil {
		return nil, errTopics
	}
	path := filepath.ToSlash(html)
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	page := (&url.URL{Scheme: "file", Path: path}).String()
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, browser, "--headless", "--no-first-run", "--disable-background-networking", "--disable-extensions", "--disable-sync", "--host-resolver-rules=MAP * ~NOTFOUND", "--user-data-dir="+profile, "--dump-dom", "--virtual-time-budget=500000", page)
	hideCanvas(cmd)
	cmd.WaitDelay = time.Second
	output, e := cmd.Output()
	if e != nil || len(output) > 24<<20 {
		return nil, errTopics
	}
	_, part, ok := strings.Cut(string(output), "<body>canvas:")
	if !ok {
		return nil, errTopics
	}
	encoded, _, _ := strings.Cut(part, "<")
	raw, e := base64.StdEncoding.DecodeString(encoded)
	var topics []struct {
		ID      string
		Updated int64
		Partial bool
		Lines   []struct{ ID, Role, Text string }
	}
	if e != nil || json.Unmarshal(raw, &topics) != nil || topics == nil || len(topics) > 32 {
		return nil, errTopics
	}
	result := &cherrySnapshot{threads: map[string][]canvasLocalLine{}, partial: map[string]bool{}}
	for _, topic := range topics {
		if topic.ID == "" {
			continue
		}
		id := "topic/" + canvasKey("Cherry Studio/"+topic.ID)
		var lines []canvasLocalLine
		for _, m := range topic.Lines {
			if m.Role == "user" || m.Role == "assistant" {
				lines = append(lines, canvasLocalLine{canvasKey(m.ID), m.Role, canvasRedact(m.Text)})
			}
		}
		if len(lines) == 0 {
			continue
		}
		// Keep the room stable but invalidate older pages when a snapshot changes.
		version := localStamp(id, lines)
		for i := range lines {
			lines[i].ID = canvasKey(version + "/" + lines[i].ID)
		}
		result.threads[id] = lines
		result.partial[id] = topic.Partial
		result.rows = append(result.rows, object{"id": id, "provider": "Cherry Studio", "title": short(lines[0].Text, 72), "preview": short(lines[len(lines)-1].Text, 100), "access": "只读", "phase": "idle", "updated": topic.Updated, "owned": false, "canSearch": true})
	}
	return result, nil
}
func (h *host) topicCount() int {
	h.Lock()
	defer h.Unlock()
	if h.topics == nil {
		return 0
	}
	return len(h.topics.rows)
}
func (h *host) setTopics(ctx context.Context, enable bool) error {
	h.Lock()
	h.topicVersion++
	version, epoch := h.topicVersion, h.instance
	if !enable {
		h.topics = nil
		h.Unlock()
		return nil
	}
	h.Unlock()
	root := editorRoot()
	if root == nil {
		return errTopics
	}
	defer root.Close()
	result, e := collectCherryTopics(ctx, root, browserForTopics())
	if e != nil {
		return e
	}
	h.Lock()
	defer h.Unlock()
	if version != h.topicVersion || epoch != h.instance || h.paused || !sharingPreference("canvas-allowed") {
		return errors.New("共享已变化，请重试。")
	}
	h.topics = result
	return nil
}
