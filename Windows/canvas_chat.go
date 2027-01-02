package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"io"
	"strings"
	"time"
)

const canvasChatWrite = "canvas-chat-write"

type canvasChatWriter interface {
	canvasChatSend(context.Context, windowTarget, string, string, func() bool) string
}

func canvasChatEnabled() bool {
	return sharingPreference("canvas-allowed") && sharingPreference(canvasExtra) && sharingPreference(canvasChatWrite)
}

func (h *host) chatWindowRPC(ctx context.Context, q canvasRequest, page object, measure func(string, string) error) string {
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
	w := c.sources[q.Thread].target
	writer, ok := h.desktop.(canvasChatWriter)
	if !ok || !canvasChatApp(w.App) || w.ID == "" || !canvasChatEnabled() {
		return "此窗口只读，请在电脑的连接与隐私 → Sharkode Canvas 中单独允许豆包、千问发送。"
	}
	if q.Op != "send" || q.Revision == "" || q.Revision == canvasKey("") || q.ChatOptions != "" || q.Before != "" || q.Timeline || q.ModelID != "" || q.Effort != "" || len(q.MacIDs)+len(q.FileIDs) > 0 || len(q.Text) > 12000 || strings.TrimSpace(q.Text) == "" || strings.ContainsRune(q.Text, 0) {
		return "请先刷新有正文的对话，仅支持发送文字。"
	}
	if c.chatInFlight != "" {
		return "另一条窗口消息正在发送，请稍后再试。"
	}
	finish, problem := reserveCanvasAction(measure)
	if problem != "" {
		return problem
	}
	accepted := false
	defer func() { finish(accepted) }()
	deadline, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	valid := func() bool {
		h.Lock()
		live := !h.paused && strings.EqualFold(h.instance, q.Session)
		h.Unlock()
		return live && deadline.Err() == nil && canvasChatEnabled()
	}
	if !valid() {
		return "共享已关闭，请刷新。"
	}
	// Do not hold up the conversation list or unrelated tools during UIA.
	epoch := c.epoch
	c.chatInFlight = key
	c.receipts[key] = "pending"
	c.mu.Unlock()
	status := func() string {
		defer c.mu.Lock()
		return writer.canvasChatSend(deadline, w, q.Revision, q.Text, valid)
	}()
	c.chatInFlight = ""
	accepted = status == "accepted"
	if epoch != c.epoch {
		return "连接已变化，请核对电脑上的消息。"
	}
	delete(c.receipts, key)
	switch status {
	case "accepted", "unknown":
		c.rememberCanvasReceipt(key, status)
		page["receipt"] = status
		return ""
	case "draft":
		return "电脑输入框可能已填入，未点击发送，请在 Core 核对草稿。"
	case "changed":
		return "对话已变化，请刷新后再发送。"
	default:
		return "未确认唯一空输入框或发送控件，请在 Core 查看。"
	}
}

func chatWindowExchange(out io.Reader, in io.Writer, revision, text string, allowed func() bool) string {
	lines := bufio.NewScanner(out)
	lines.Buffer(make([]byte, 4096), 128<<10)
	if !lines.Scan() || !strings.HasPrefix(lines.Text(), "VIEW ") {
		return "failed"
	}
	raw, e := base64.StdEncoding.DecodeString(strings.TrimPrefix(lines.Text(), "VIEW "))
	visible := strings.TrimSpace(string(raw))
	if e != nil || visible == "" || canvasKey(visible) != revision || !allowed() {
		return "changed"
	}
	if _, err := io.WriteString(in, base64.StdEncoding.EncodeToString([]byte(text))+"\n"); err != nil {
		return "draft"
	}
	if !lines.Scan() || lines.Text() != "READY" || !allowed() {
		return "draft"
	}
	if _, err := io.WriteString(in, "SEND\n"); err != nil {
		return "unknown"
	}
	if lines.Scan() {
		switch lines.Text() {
		case "OK":
			return "accepted"
		case "STOP":
			return "draft"
		}
	}
	return "unknown"
}
