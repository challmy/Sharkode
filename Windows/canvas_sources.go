package main

import (
	"context"
	"strings"
	"time"
)

// The original Windows permission covered Codex only. Other desktop sources
// require explicit consent on the PC, independently of the paired phone.
const canvasExtra = "canvas-extra"

type canvasSource struct {
	history gravityFile
	target  windowTarget
	summary object
}
type canvasReader interface {
	canvasVisible(context.Context, windowTarget) (string, error)
	gravitySummaries() []object
}

func canvasApp(app string) bool {
	if agentName(app) != "" || officeClient(app) {
		return true
	}
	switch strings.ToLower(app) {
	case "codex", "chatgpt", "claude", "code", "cherry studio", "cherry-studio", "windsurf", "trae", "trae cn", "openclaw", "kiro", "qoder", "codebuddy", "kimi", "gemini", "deepseek", "chatbox", "perplexity", "grok", "coze", "腾讯元宝", "元宝", "千问":
		return true
	}
	return false
}

func (c *canvasClient) discoverExtra(d desktop, page object) []object {
	c.sources = map[string]canvasSource{}
	if !sharingPreference(canvasExtra) {
		page["detected"] = []string{"要查看 Antigravity 等应用，请在 Windows 端「连接与隐私」开启「共享其他 AI 窗口与摘要」。"}
		return nil
	}
	reader, ok := d.(canvasReader)
	if !ok {
		return nil
	}
	live := []object{}
	for _, w := range d.windows() {
		if w.ID == "" || w.Title == "" || !canvasApp(w.App) {
			continue
		}
		w.Icon = nil
		id := "live/" + canvasKey(w.ID+"\x00"+w.App+"\x00"+w.Title)
		c.sources[id] = canvasSource{target: w}
		live = append(live, object{"id": id, "title": short(w.Title, 80), "preview": "当前窗口 · 可见文字", "updated": 0, "owned": false, "phase": "idle", "provider": w.App, "liveID": w.ID, "access": "只读"})
		if len(live) == 32 {
			break
		}
	}
	page["liveWindows"] = live
	summaries := reader.gravitySummaries()
	for _, row := range summaries {
		c.sources[cs(row["id"])] = canvasSource{summary: row}
	}
	hint := "Antigravity · 未发现可读摘要，可在电脑打开对话后刷新当前窗口"
	if len(summaries) > 0 {
		hint = "Antigravity · 最近的本地摘要，完整内容请在 Core 查看"
	}
	if sharingPreference(canvasHistory) {
		summaries = c.gravityHistory(summaries)
		if len(summaries) > 0 && strings.HasPrefix(cs(summaries[0]["id"]), "history/") {
			hint = "Antigravity · 本地记录只读，缺少正文时显示摘要"
		}
	}
	page["detected"] = []string{hint, "当前窗口 · 仅显示应用向 Windows 提供的可见文字"}
	return summaries
}

func (c *canvasClient) readExtra(ctx context.Context, d desktop, q canvasRequest, page object) string {
	s, ok := c.sources[q.Thread]
	if !ok || !sharingPreference(canvasExtra) {
		return "共享范围或窗口已变化，请刷新列表。"
	}
	if s.history.path != "" {
		return s.readHistory(q, page)
	}
	if q.Op != "read" || q.ChatOptions != "" || q.Timeline || q.Before != "" || len(q.FileIDs)+len(q.MacIDs) > 0 {
		return "此来源只读，请切换到 Core 操作。"
	}
	text, role := "", "window"
	if s.summary != nil {
		page["thread"] = s.summary
		text = cs(s.summary["preview"])
		if text == "" {
			text = cs(s.summary["title"])
		}
		role = "assistant"
		page["note"] = "本地会话摘要，返回列表刷新可获取最新摘要。"
	} else {
		reader, ok := d.(canvasReader)
		if !ok {
			return "当前电脑无法读取窗口。"
		}
		deadline, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		v, err := reader.canvasVisible(deadline, s.target)
		if err != nil || deadline.Err() != nil {
			page["note"] = "窗口已变化或暂时不可读，请刷新列表或切换到 Core。"
		} else {
			text = short(strings.TrimSpace(v), 12000)
			if text == "" {
				page["note"] = "此窗口没有可读取的文字，请切换到 Core。"
			}
		}
		page["revision"] = canvasKey(text)
	}
	if text != "" {
		page["lines"] = []object{{"id": "visible", "role": role, "text": text}}
	}
	return ""
}

const gravitySQL = "SELECT conversation_id, substr(title,1,80), substr(preview,1,320), strftime('%s',last_modified_time) FROM conversation_summaries WHERE nesting_depth=0 AND killed=0 AND length(conversation_id) BETWEEN 1 AND 128 ORDER BY last_modified_time DESC LIMIT 80"

func gravityRow(native, title, preview string, updated int64) object {
	if title == "" {
		title = "Antigravity"
	}
	return object{"id": "summary/" + canvasKey("Antigravity/"+native), "title": title, "preview": preview, "updated": updated, "phase": "idle", "owned": false, "provider": "Antigravity", "access": "仅摘要"}
}
