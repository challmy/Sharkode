package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const canvasEditors = "canvas-editor-history"
const editorMax = 8 << 20

type editorRecord struct {
	path, provider, native string
	updated                int64
	size                   int64
	summary                object
}

// Only project user messages and assistant Markdown. Never forward tool payloads or context.
func editorMessages(data []byte, journal bool) (string, []canvasLocalLine) {
	var requests []any
	var title string
	load := func(v object) { requests = ca(v["requests"]); title = cs(v["customTitle"]) }
	for len(data) > 0 {
		line := data
		data = nil
		if journal {
			line, data, _ = bytes.Cut(line, []byte("\n"))
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var event object
		if json.Unmarshal(line, &event) != nil {
			return "", nil
		}
		if !journal {
			load(event)
			break
		}
		kind, ok := event["kind"].(float64)
		if !ok {
			continue
		}
		if kind == 0 {
			load(co(event["v"]))
			continue
		}
		k := ca(event["k"])
		if len(k) == 0 {
			continue
		}
		field := cs(k[0])
		if field == "customTitle" {
			title = cs(event["v"])
			continue
		}
		if field != "requests" {
			continue
		}
		if len(k) == 1 {
			switch kind {
			case 1:
				requests = ca(event["v"])
			case 2:
				if raw, has := event["i"]; has {
					i, ok := raw.(float64)
					if !ok || i < 0 || i > float64(len(requests)) || i != float64(int(i)) {
						return "", nil
					}
					requests = requests[:int(i)]
				}
				requests = append(requests, ca(event["v"])...)
			case 3:
				requests = nil
			}
			continue
		}
		n, ok := k[1].(float64)
		if !ok || n < 0 || n >= float64(len(requests)) || float64(int(n)) != n {
			continue
		}
		i := int(n)
		if len(k) == 2 {
			if kind == 1 {
				requests[i] = event["v"]
			} else if kind == 3 {
				requests[i] = nil
			}
			continue
		}
		r := co(requests[i])
		key := cs(k[2])
		if len(k) != 3 || r == nil || (key != "message" && key != "response") {
			continue
		}
		switch kind {
		case 1:
			r[key] = event["v"]
		case 2:
			a := ca(r[key])
			if pos, has := event["i"].(float64); has && pos >= 0 && pos <= float64(len(a)) {
				a = a[:int(pos)]
			}
			r[key] = append(a, ca(event["v"])...)
		case 3:
			delete(r, key)
		}
	}
	var rows []canvasLocalLine
	for i, v := range requests {
		r := co(v)
		if text := cs(co(r["message"])["text"]); strings.TrimSpace(text) != "" {
			rows = append(rows, canvasLocalLine{fmt.Sprintf("q-%d", i), "user", canvasRedact(text)})
		}
		var parts []string
		for _, part := range ca(r["response"]) {
			o := co(part)
			if kind := cs(o["kind"]); kind != "" && kind != "markdownContent" {
				continue
			}
			text := cs(o["value"])
			if text == "" {
				text = cs(co(o["content"])["value"])
			}
			if text != "" {
				parts = append(parts, text)
			}
		}
		if len(parts) > 0 {
			rows = append(rows, canvasLocalLine{fmt.Sprintf("a-%d", i), "assistant", canvasRedact(strings.Join(parts, "\n"))})
		}
	}
	if len(rows) > 0 && strings.TrimSpace(title) == "" {
		title = rows[0].Text
	}
	return short(canvasRedact(title), 80), rows
}

func editorRoot() *os.Root {
	base := os.Getenv("APPDATA")
	if !localClaudePath(base) {
		return nil
	}
	root, _ := os.OpenRoot(base)
	return root
}
func (r editorRecord) load(root *os.Root) (string, []canvasLocalLine) {
	f := historyOpen(root, r.path)
	if f == nil {
		return "", nil
	}
	defer f.Close()
	b, e := io.ReadAll(io.LimitReader(f, editorMax+1))
	if e != nil || len(b) > editorMax {
		return "", nil
	}
	return editorMessages(b, filepath.Ext(r.path) == ".jsonl")
}

// Bound enumeration separately from parsing. Resolve files only from the local catalog.
func editorEntries(root *os.Root, path string) []os.DirEntry {
	var cur string
	for _, part := range strings.Split(path, string(filepath.Separator)) {
		cur = filepath.Join(cur, part)
		info, e := root.Lstat(cur)
		if e != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return nil
		}
	}
	f, e := root.Open(path)
	if e != nil {
		return nil
	}
	defer f.Close()
	entries, _ := f.ReadDir(256)
	return entries
}
func (c *canvasClient) discoverEditors(ctx context.Context, page object) []object {
	c.editors = map[string]editorRecord{}
	root := editorRoot()
	if root == nil {
		return nil
	}
	defer root.Close()
	ctx, cancel := context.WithTimeout(ctx, 450*time.Millisecond)
	defer cancel()
	var files []editorRecord
	for _, spec := range [][2]string{{"Code", "VS Code"}, {"Cursor", "Cursor"}, {"Windsurf", "Windsurf"}, {"Trae", "Trae"}, {"Trae CN", "Trae CN"}, {"CodeBuddy", "CodeBuddy"}, {"Kiro", "Kiro"}, {"VSCodium", "VSCodium"}, {"Code - Insiders", "VS Code Insiders"}} {
		user := filepath.Join(spec[0], "User")
		workspace := filepath.Join(user, "workspaceStorage")
		dirs := []string{filepath.Join(user, "globalStorage", "emptyWindowChatSessions")}
		for _, d := range editorEntries(root, workspace) {
			if d.IsDir() {
				dirs = append(dirs, filepath.Join(workspace, d.Name(), "chatSessions"))
			}
		}
		for _, dir := range dirs {
			if ctx.Err() != nil {
				break
			}
			for _, entry := range editorEntries(root, dir) {
				ext := filepath.Ext(entry.Name())
				if (ext != ".jsonl" && ext != ".json") || !entry.Type().IsRegular() {
					continue
				}
				path := filepath.Join(dir, entry.Name())
				st, e := root.Lstat(path)
				if e == nil && st.Mode().IsRegular() && st.Size() > 0 && st.Size() <= editorMax {
					files = append(files, editorRecord{path: path, provider: spec[1], updated: st.ModTime().Unix(), size: st.Size()})
				}
			}
		}
	}
	sort.Slice(files, func(i, j int) bool {
		if files[i].updated == files[j].updated {
			return files[i].path < files[j].path
		}
		return files[i].updated > files[j].updated
	})
	var rows []object
	var budget int64 = 16 << 20
	for _, f := range files {
		if ctx.Err() != nil || len(rows) >= 32 {
			break
		}
		if f.size > budget {
			continue
		}
		budget -= f.size
		title, lines := f.load(root)
		if len(lines) == 0 {
			continue
		}
		id := "editor/" + canvasKey(f.path)
		f.summary = object{"id": id, "provider": f.provider, "title": title, "preview": short(lines[len(lines)-1].Text, 160), "access": "只读", "phase": "idle", "updated": f.updated, "owned": false, "canSearch": true}
		c.editors[id] = f
		rows = append(rows, f.summary)
	}
	rows = append(rows, c.databaseSessions(root, false)...)
	sort.SliceStable(rows, func(i, j int) bool { return rows[i]["updated"].(int64) > rows[j]["updated"].(int64) })
	for len(rows) > 32 {
		delete(c.editors, cs(rows[len(rows)-1]["id"]))
		rows = rows[:len(rows)-1]
	}
	hints, _ := page["detected"].([]string)
	hint := fmt.Sprintf("编辑器 · 已导入 %d 条近期兼容会话（只读）", len(rows))
	if ctx.Err() != nil {
		hint += " · 扫描超时，请刷新重试"
	}
	page["detected"] = append(hints, hint)
	return rows
}
func (c *canvasClient) readEditor(q canvasRequest, page object) string {
	r, ok := c.editors[q.Thread]
	flag := canvasEditors
	if r.provider == "Cherry Studio" {
		flag = canvasCherry
	}
	if !ok || !sharingPreference(flag) {
		return "编辑器共享已关闭或列表已变化。"
	}
	if q.Op != "read" || q.ChatOptions != "" || len(q.FileIDs)+len(q.MacIDs) > 0 {
		return "编辑器历史仅供查看。"
	}
	root := editorRoot()
	if root == nil {
		return "请刷新编辑器会话。"
	}
	defer root.Close()
	var rows []canvasLocalLine
	if r.native != "" {
		var partial bool
		rows, partial = r.databaseMessages(root)
		if partial {
			page["note"] = "仅显示部分消息，完整记录请在电脑查看。"
		}
	} else {
		_, rows = r.load(root)
	}
	if len(rows) == 0 {
		return "会话已变化，请刷新列表。"
	}
	page["thread"] = r.summary
	if q.Timeline {
		return localTimeline(rows, q, page)
	}
	if q.Before != "" {
		found := false
		for _, row := range rows {
			if row.ID == q.Before {
				found = true
				break
			}
		}
		if !found {
			return "历史记录已变化，请刷新。"
		}
	}
	fillLocalPage(rows, q, page)
	return ""
}
