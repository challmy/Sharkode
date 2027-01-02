package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"
)

var gravityInbox = filepath.Join(".gemini", "config", "sidecars", "sharkode-canvas", "inbox")

// Never route CLI transcripts, summaries or title matches to the desktop sidecar.
func gravityWritable(root *os.Root, file gravityFile) bool {
	if root == nil || !sharingPreference(gravityContinue) || !canvasThreadID.MatchString(file.session) || file.path != filepath.Join(".gemini", "antigravity", "brain", file.session, ".system_generated", "logs", "transcript.jsonl") || !sharingPreference("canvas-allowed") || !sharingPreference(canvasExtra) || !sharingPreference(canvasHistory) || !sharingPreference(canvasACP) || !sharingPreference(canvasACPWrite) {
		return false
	}
	marker := historyOpen(root, filepath.Join(gravityInbox, "ready"))
	if marker == nil {
		return false
	}
	defer marker.Close()
	st, e := marker.Stat()
	return e == nil && time.Since(st.ModTime()).Abs() < 6*time.Second
}

func gravityAccess(row object, enabled bool) {
	if enabled {
		delete(row, "access")
		row["desktopTextOnly"] = true
	} else {
		row["access"] = "只读"
		delete(row, "desktopTextOnly")
	}
}

func gravityDeliver(ctx context.Context, root *os.Root, file gravityFile, text string) string {
	base := filepath.Join(gravityInbox, uuid())
	tmp, input, result := base+".tmp", base+".request", base+".result"
	data, _ := json.Marshal(map[string]string{"session": file.session, "text": text})
	if root.WriteFile(tmp, data, 0600) != nil {
		return "rejected"
	}
	defer root.Remove(tmp)
	if ctx.Err() != nil || !gravityWritable(root, file) || root.Rename(tmp, input) != nil {
		return "rejected"
	}
	defer root.Remove(input)
	defer root.Remove(result)
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return "unknown"
		case <-tick.C:
			if b, e := root.ReadFile(result); e == nil {
				switch string(b) {
				case "accepted", "unknown", "rejected":
					return string(b)
				}
			}
		}
	}
}

func (h *host) gravitySend(ctx context.Context, q canvasRequest, page object, measure func(string, string) error) string {
	c := &h.canvas
	key := q.Thread + "/" + strings.ToLower(q.ID)
	if q.Op == "receipt" || c.receipts[key] != "" {
		status := c.receipts[key]
		if status == "" {
			status = "unknown"
		}
		page["receipt"] = status
		return ""
	}
	s := c.sources[q.Thread]
	root := historyRoot()
	if root == nil {
		return "请重新打开会话。"
	}
	defer root.Close()
	if !gravityWritable(root, s.history) || s.summary["desktopTextOnly"] != true {
		return "请启用 Antigravity 的 Sharkode Canvas 后台组件及电脑端 ACP 发送权限，然后刷新。"
	}
	if q.ChatOptions != "" || q.Timeline || q.Before != "" || q.Prompt != "" || q.ModelID != "" || q.Effort != "" || len(q.MacIDs)+len(q.FileIDs) > 0 || len(q.Text) > 12000 || strings.TrimSpace(q.Text) == "" || strings.ContainsRune(q.Text, 0) {
		return "仅支持发送纯文字。"
	}
	transcript := historyOpen(root, s.history.path)
	if transcript == nil {
		return "原会话不可用，请刷新列表。"
	}
	transcript.Close()
	for id, status := range c.receipts {
		if status == "pending" && strings.HasPrefix(id, q.Thread+"/") {
			return "此会话正在投递，请稍后发送。"
		}
	}
	finish, problem := reserveCanvasAction(measure)
	if problem != "" {
		return problem
	}
	accepted := false
	defer func() { finish(accepted) }()
	h.Lock()
	valid := !h.paused && strings.EqualFold(h.instance, q.Session)
	h.Unlock()
	if !valid {
		return "共享已变化，请重新打开。"
	}
	epoch := c.epoch
	c.receipts[key] = "pending"
	deadline, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	c.mu.Unlock()
	status := func() string { defer c.mu.Lock(); return gravityDeliver(deadline, root, s.history, q.Text) }()
	accepted = status == "accepted"
	if epoch != c.epoch {
		return "连接已变化，请核对电脑上的消息。"
	}
	delete(c.receipts, key)
	c.rememberCanvasReceipt(key, status)
	page["receipt"] = status
	if status == "rejected" {
		return "Antigravity 未接受此消息，请核对电脑端权限。"
	}
	return ""
}
