package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"time"
)

const canvasClaude = "canvas-claude"

type claudeRoom struct {
	path, id, cwd, title, stamp, preview string
	updated                              int64
}
type claudeJob struct{ running, failed bool }

func claudeRoot() string {
	root := os.Getenv("CLAUDE_CONFIG_DIR")
	if root == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		root = filepath.Join(home, ".claude")
	}
	if !localClaudePath(root) {
		return ""
	}
	return root
}
func localClaudePath(p string) bool {
	return filepath.IsAbs(p) && !strings.HasPrefix(p, `\\`) && !strings.HasPrefix(p, "//")
}
func claudeBinary() string {
	if home, e := os.UserHomeDir(); e == nil {
		path := filepath.Join(home, ".local", "bin", "claude.exe")
		if f, e := os.Stat(path); e == nil && f.Mode().IsRegular() && localClaudePath(path) {
			return path
		}
	}
	if path, e := exec.LookPath("claude.exe"); e == nil && localClaudePath(path) {
		return path
	}
	return ""
}

// Only top-level project transcripts are eligible. Never expose tool results,
// hidden context, subagents or local paths as part of the directory listing.
func (r claudeRoom) load(limit int64, known string) (claudeRoom, []any) {
	root := claudeRoot()
	project := filepath.Dir(r.path)
	if root == "" || filepath.Dir(project) != filepath.Join(root, "projects") {
		return r, nil
	}
	for _, dir := range []string{filepath.Dir(project), project} {
		if f, e := os.Lstat(dir); e != nil || !f.IsDir() {
			return r, nil
		}
	}
	fi, e := os.Lstat(r.path)
	if e != nil || !fi.Mode().IsRegular() {
		return r, nil
	}
	r.updated = fi.ModTime().Unix()
	r.stamp = canvasKey(fmt.Sprint(r.path, "/", fi.ModTime().UnixNano(), "/", fi.Size()))
	// A mobile poll normally has no new lines. Do not parse the full tail again.
	if known == r.stamp {
		return r, []any{}
	}
	r.cwd = ""
	f, e := os.Open(r.path)
	if e != nil {
		return r, nil
	}
	defer f.Close()
	actual, e := f.Stat()
	if e != nil || !os.SameFile(fi, actual) {
		return r, nil
	}
	start := max(int64(0), fi.Size()-limit)
	data, e := io.ReadAll(io.NewSectionReader(f, start, fi.Size()-start))
	if e != nil {
		return r, nil
	}
	if start > 0 {
		_, data, _ = bytes.Cut(data, []byte("\n"))
	}
	var items []any
	seen := map[string]bool{}
	for len(data) > 0 {
		var line []byte
		line, data, _ = bytes.Cut(data, []byte("\n"))
		var row struct {
			Type, SessionID, UUID, Cwd            string
			IsMeta, IsSidechain, IsCompactSummary bool
			Message                               struct {
				Role    string
				Content any
			}
		}
		if len(line) > 1<<20 || json.Unmarshal(line, &row) != nil || row.SessionID != r.id || row.IsCompactSummary || row.IsSidechain || row.IsMeta || row.UUID == "" || seen[row.UUID] || row.Type != row.Message.Role || (row.Type != "assistant" && row.Type != "user") {
			continue
		}
		text := cs(row.Message.Content)
		var parts []string
		for _, v := range ca(row.Message.Content) {
			if co(v)["type"] == "text" {
				parts = append(parts, cs(co(v)["text"]))
			}
		}
		if len(parts) > 0 {
			text = strings.Join(parts, "\n")
		}
		if strings.TrimSpace(text) == "" {
			continue
		}
		if localClaudePath(row.Cwd) {
			r.cwd = filepath.Clean(row.Cwd)
		}
		seen[row.UUID] = true
		item := object{"id": row.UUID, "type": "agentMessage", "text": text}
		if row.Type == "user" {
			if r.title == "" {
				r.title = short(strings.Join(strings.Fields(text), " "), 64)
			}
			item["type"] = "userMessage"
			item["content"] = []any{object{"type": "text", "text": text}}
		}
		items = append(items, item)
	}
	if r.title == "" {
		r.title = "Claude Code"
	}
	r.preview = short(textPreviewClaude(items), 110)
	return r, items
}

func textPreviewClaude(items []any) string {
	if len(items) == 0 {
		return ""
	}
	return cs(co(items[len(items)-1])["text"])
}

func (r claudeRoom) access(binary string) string {
	if binary == "" {
		return "请在电脑安装并登录 Claude Code 原生命令行"
	}
	if f, e := os.Stat(r.cwd); e != nil || !f.IsDir() {
		return "请恢复原项目目录后刷新"
	}
	return ""
}
func (c *canvasClient) claudeThread(key string, r claudeRoom, binary string) object {
	thread := object{"id": key, "title": r.title, "preview": r.preview, "updated": r.updated, "phase": "idle", "owned": false, "provider": "Claude Code", "desktopTextOnly": true, "canSearch": true}
	if job := c.claudeJobs[key]; job != nil && job.running {
		thread["phase"] = "running"
	}
	if msg := r.access(binary); msg != "" {
		thread["access"] = msg
	}
	return thread
}
func (c *canvasClient) discoverClaude() []object {
	c.claudeRooms = map[string]claudeRoom{}
	root := claudeRoot()
	if root == "" {
		return nil
	}
	base := filepath.Join(root, "projects")
	dirs, _ := os.ReadDir(base)
	var candidates []claudeRoom
	for _, dir := range dirs {
		if !dir.IsDir() {
			continue
		}
		folder := filepath.Join(base, dir.Name())
		files, _ := os.ReadDir(folder)
		for _, file := range files {
			id, ok := strings.CutSuffix(file.Name(), ".jsonl")
			if !ok || !canvasThreadID.MatchString(id) {
				continue
			}
			if info, e := file.Info(); e == nil && info.Mode().IsRegular() {
				candidates = append(candidates, claudeRoom{path: filepath.Join(folder, file.Name()), id: id, updated: info.ModTime().UnixNano()})
			}
		}
	}
	sort.Slice(candidates, func(i, j int) bool { return candidates[i].updated > candidates[j].updated })
	binary := claudeBinary()
	var out []object
	for _, candidate := range candidates[:min(32, len(candidates))] {
		r, items := candidate.load(256<<10, "")
		if len(items) == 0 {
			continue
		}
		key := "claude/" + canvasKey(r.path)
		c.claudeRooms[key] = r
		out = append(out, c.claudeThread(key, r, binary))
	}
	return out
}

func claudeActive(id string) bool {
	dir := filepath.Join(claudeRoot(), "sessions")
	entries, e := os.ReadDir(dir)
	if e != nil {
		return !os.IsNotExist(e)
	}
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		f, e := entry.Info()
		if e != nil || !f.Mode().IsRegular() || f.Size() > 65536 {
			continue
		}
		b, e := os.ReadFile(filepath.Join(dir, entry.Name()))
		var record struct{ SessionID string }
		if e == nil && json.Unmarshal(b, &record) == nil && record.SessionID == id {
			return true
		}
	}
	return false
}
func (h *host) claudeEnabled(epoch string) bool {
	h.Lock()
	valid := !h.paused && h.instance == epoch
	h.Unlock()
	return valid && sharingPreference("canvas-allowed") && sharingPreference(canvasClaude)
}
func (h *host) claudeRPC(ctx context.Context, q canvasRequest, key string, page object, measure func(string, string) error) string {
	c := &h.canvas
	previous, ok := c.claudeRooms[q.Thread]
	if !ok || !h.claudeEnabled(c.epoch) {
		return "请在电脑允许 Claude Code 续聊并刷新列表。"
	}
	known := ""
	if q.Op == "read" && !q.Timeline && q.Before == "" && q.Revision == previous.stamp {
		known = q.Revision
	}
	r, items := previous.load(4<<20, known)
	if items == nil || len(items) == 0 && known != r.stamp {
		return "没有可读取的会话文字，请刷新列表。"
	}
	binary := claudeBinary()
	job := c.claudeJobs[q.Thread]
	if q.Op == "read" {
		c.claudeRooms[q.Thread] = r
		page["thread"] = c.claudeThread(q.Thread, r, binary)
		page["revision"] = r.stamp
		if job != nil && job.failed {
			page["note"] = "Claude Code 未正常结束，请在电脑检查登录和权限，并核对历史后再试。"
		}
		if q.Timeline {
			lines, more := canvasLines(object{"turns": []any{object{"items": items}}}, q)
			slices.Reverse(lines)
			page["lines"], page["more"], page["cursor"] = lines, more, timelineCursor(q)
		} else if q.Before != "" || q.Revision != r.stamp {
			page["lines"], page["more"] = canvasLines(object{"turns": []any{object{"items": items}}}, q)
		}
		return ""
	}
	if q.Op != "send" || !canvasThreadID.MatchString(q.ID) || strings.TrimSpace(q.Text) == "" || len(q.Text) > 64000 || len(q.FileIDs)+len(q.MacIDs) > 0 || q.ModelID != "" || q.Effort != "" || q.Prompt != "" || q.ChatOptions != "" {
		return "Claude Code 当前仅支持文字续聊。"
	}
	if problem := r.access(binary); problem != "" {
		return problem
	}
	if q.Revision != r.stamp || previous.cwd != r.cwd {
		return "对话已变化，请刷新后再发送。"
	}
	if job != nil && job.running || claudeActive(r.id) {
		return "原会话正在使用，请先在电脑结束当前会话再续聊。"
	}
	finish, problem := c.reserveCanvas(key, measure)
	if problem != "" {
		return problem
	}
	defer finish()
	epoch := c.epoch
	latest, current := r.load(4<<20, "")
	if len(current) == 0 || latest.stamp != r.stamp || latest.cwd != r.cwd || claudeActive(r.id) || ctx.Err() != nil || !h.claudeEnabled(epoch) {
		return "共享或对话已变化，消息未发送。"
	}
	run, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	cmd := exec.CommandContext(run, binary, "-p", "--resume", r.id, "--permission-mode", "dontAsk", "--output-format", "json")
	cmd.Dir = r.cwd
	cmd.Stdin = strings.NewReader(q.Text)
	hideCanvas(cmd)
	if cmd.Start() != nil {
		cancel()
		return "无法启动 Claude Code，请检查电脑端安装。"
	}
	if c.claudeJobs == nil {
		c.claudeJobs = map[string]*claudeJob{}
	}
	job = &claudeJob{running: true}
	c.claudeJobs[q.Thread] = job
	c.rememberCanvasReceipt(key, "accepted")
	page["receipt"] = "accepted"
	go func() {
		defer cancel()
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case err := <-done:
				c.mu.Lock()
				job.running = false
				job.failed = err != nil
				c.mu.Unlock()
				return
			case <-ticker.C:
				if !h.claudeEnabled(epoch) {
					cancel()
				}
			}
		}
	}()
	return ""
}
func (c *canvasClient) rememberCanvasReceipt(key, status string) {
	c.receipts[key] = status
	c.order = append(c.order, key)
	if len(c.order) > 500 {
		if key := c.order[0]; len(key) >= 36 {
			delete(c.submissions, key[len(key)-36:])
		}
		delete(c.receipts, c.order[0])
		c.order = c.order[1:]
	}
}
