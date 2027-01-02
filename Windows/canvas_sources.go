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
	gravitySummaries() ([]object, []string)
}

func canvasChatApp(app string) bool {
	switch strings.ToLower(app) {
	case "千问", "通义千问", "qwen", "qwen desktop", "qwen-desktop", "千问办公", "qwen work", "qwenwork", "qwenworkcn", "豆包工作", "豆包", "doubao", "doubao work", "doubaowork":
		return true
	}
	return false
}

func canvasApp(app string) bool {
	if agentName(app) != "" || officeClient(app) || canvasChatApp(app) {
		return true
	}
	switch strings.ToLower(app) {
	case "codex", "chatgpt", "claude", "code", "code - insiders", "vscodium", "trae-cn", "cherry studio", "cherry-studio", "windsurf", "trae", "trae cn", "openclaw", "kiro", "qoder", "codebuddy", "kimi", "gemini", "deepseek", "chatbox", "perplexity", "grok", "coze", "腾讯元宝", "元宝":
		return true
	}
	return false
}

func (c *canvasClient) discoverExtra(d desktop, page object) []object {
	reader := c.discoverWindows(d, page)
	if reader == nil {
		return nil
	}
	return c.discoverGravity(reader, page, sharingPreference(canvasHistory))
}

func (c *canvasClient) discoverWindows(d desktop, page object) canvasReader {
	c.sources = map[string]canvasSource{}
	if !sharingPreference(canvasExtra) {
		page["detected"] = []string{"要查看 Antigravity 等应用，请在 Windows 端「连接与隐私 → Sharkode Canvas」开启「共享其他 AI 窗口与摘要」。"}
		return nil
	}
	reader, ok := d.(canvasReader)
	if !ok {
		return nil
	}
	live := []object{}
	_, writer := d.(canvasChatWriter)
	writeChat := writer && canvasChatEnabled()
	for _, w := range d.windows(allWindows) {
		if w.ID == "" || w.Title == "" || !canvasApp(w.App) || agentName(w.App) == "DeepSeek Harness" {
			continue
		}
		w.Icon = nil
		id := "live/" + canvasKey(w.ID+"\x00"+w.App+"\x00"+w.Title)
		c.sources[id] = canvasSource{target: w}
		live = append(live, object{"id": id, "title": short(w.Title, 80), "preview": "当前窗口 · 可见文字", "updated": 0, "owned": false, "phase": "idle", "provider": w.App, "liveID": w.ID, "access": "只读"})
		if writeChat && canvasChatApp(w.App) {
			row := live[len(live)-1]
			delete(row, "access")
			row["preview"] = "当前窗口 · 可尝试发送文字"
		}
		if len(live) == 32 {
			break
		}
	}
	page["liveWindows"] = live
	return reader
}

func (c *canvasClient) discoverGravity(reader canvasReader, page object, history bool) []object {
	summaries, indexed := reader.gravitySummaries()
	for _, row := range summaries {
		c.sources[cs(row["id"])] = canvasSource{summary: row}
	}
	hint := "Antigravity · 未发现可读摘要，可在电脑打开对话后刷新当前窗口"
	if len(summaries) > 0 {
		hint = "Antigravity · 最近的本地摘要，完整内容请在 Core 查看"
	}
	if history && sharingPreference(canvasHistory) {
		summaries = c.gravityHistory(summaries, indexed)
		if len(summaries) > 0 && strings.HasPrefix(cs(summaries[0]["id"]), "history/") {
			hint = "Antigravity · 桌面续聊需启用 Sharkode Canvas 后台组件和 ACP 发送权限，摘要只读"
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
			text = strings.TrimSpace(v)
			if canvasChatApp(s.target.App) {
				// Compare the scanned text at dispatch, even when the phone sees only its tail.
				page["revision"] = canvasKey(text)
				if r := []rune(text); len(r) > 12000 {
					text = string(r[len(r)-12000:])
					page["note"] = "仅显示当前窗口的部分文字，请在 Core 查看完整对话。"
				}
			} else {
				text = short(text, 12000)
			}
			if text == "" {
				page["note"] = "此窗口没有可读取的文字，请切换到 Core。"
			}
		}
		if page["revision"] == nil {
			page["revision"] = canvasKey(text)
		}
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
