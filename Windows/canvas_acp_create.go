package main

import (
	"context"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// Offer a host-defined workspace if there is no discovered project. Do not
// create a directory during discovery or accept a path supplied by a phone.
func defaultACPProject(create bool) string {
	base := os.Getenv("LOCALAPPDATA")
	if !localClaudePath(base) {
		return ""
	}
	resolved, e := filepath.EvalSymlinks(base)
	if e != nil || !localClaudePath(resolved) {
		return ""
	}
	root, e := os.OpenRoot(resolved)
	if e != nil {
		return ""
	}
	defer root.Close()
	const name = "Sharkode Canvas"
	if create {
		if e := root.Mkdir(name, 0700); e != nil && !os.IsExist(e) {
			return ""
		}
	}
	info, e := root.Lstat(name)
	if e != nil && (create || !os.IsNotExist(e)) {
		return ""
	}
	if e == nil && (!info.IsDir() || info.Mode()&os.ModeSymlink != 0) {
		return ""
	}
	return filepath.Join(resolved, name)
}

// Only computer-discovered directories are selectable. Keep ACP folders out of the Codex authorization map.
func (c *canvasClient) canvasChoices(page object, codex, includeACP bool) {
	names := []string{}
	dirs := map[string]string{}
	var fallback string
	if codex {
		for k, v := range c.folders {
			dirs[k] = v
		}
	}
	if includeACP {
		c.acpFolders = map[string]string{}
		if sharingPreference(canvasACPWrite) {
			for n := range c.acpProviders {
				names = append(names, n)
			}
			sort.Strings(names)
			if len(names) > 0 {
				if len(dirs) == 0 {
					fallback = defaultACPProject(false)
				}
				for _, r := range c.acpRooms {
					if !localClaudePath(r.cwd) || r.program.name == cherryBridgeName {
						continue
					}
					k := canvasKey("project/" + r.cwd)
					if r.cwd == fallback {
						k = canvasKey("empty-acp/" + r.cwd)
					}
					c.acpFolders[k] = r.cwd
					if !codex || len(c.folders) == 0 {
						dirs[k] = r.cwd
					}
				}
			}
		}
	}
	if includeACP && len(names) > 0 && len(dirs) == 0 {
		if folder := fallback; folder != "" {
			key := canvasKey("empty-acp/" + folder)
			c.acpFolders[key] = folder
			dirs[key] = folder
		}
	}
	if codex && len(c.folders) > 0 {
		names = append([]string{"Codex"}, names...)
	}
	if len(names) == 0 && codex {
		names = []string{"Codex"}
	}
	projects := []object{}
	for k, v := range dirs {
		projects = append(projects, object{"id": k, "name": filepath.Base(v)})
	}
	sort.Slice(projects, func(i, j int) bool { return cs(projects[i]["name"]) < cs(projects[j]["name"]) })
	page["workspaces"] = projects
	page["providers"] = names
}
func (h *host) createACP(ctx context.Context, q canvasRequest, page object) string {
	c := &h.canvas
	p, ok := c.acpProviders[q.Provider]
	if !ok || !h.acpAllowed(c.epoch) {
		return "请在电脑允许 ACP 续聊后刷新工具列表。"
	}
	cwd := c.acpFolders[q.Workspace]
	if cwd == "" {
		cwd = c.folders[q.Workspace]
	}
	if !localClaudePath(cwd) {
		return "请选择电脑已发现的项目。"
	}
	if q.Workspace == canvasKey("empty-acp/"+cwd) && defaultACPProject(true) != cwd {
		return "无法创建 Canvas 项目目录，请在电脑检查目录权限。"
	}
	if s, e := os.Lstat(cwd); e != nil || !s.IsDir() || s.Mode()&os.ModeSymlink != 0 {
		return "项目目录不可用。"
	}
	var room acpRoom
	sent := false
	create := func(pipe *acpReadPipe, load bool) error {
		if (!load && !pipe.resume) || !h.acpAllowed(c.epoch) || ctx.Err() != nil {
			return badACP
		}
		sent = true
		reply, e := pipe.call("session/new", object{"cwd": cwd, "mcpServers": []any{}}, nil)
		native := cs(reply["sessionId"])
		if e == acpLoginRequired {
			return e
		}
		if e != nil || native == "" || len(native) > 2048 {
			return badACP
		}
		id := "acp/" + canvasKey(p.name+"\x00"+native+"\x00"+cwd)
		if _, exists := c.acpRooms[id]; exists {
			return badACP
		}
		row := object{"id": id, "provider": p.name, "title": "新对话", "preview": "", "owned": false, "updated": time.Now().Unix(), "phase": "idle", "access": "只读"}
		room = acpRoom{p, native, cwd, row, load, pipe.resume}
		return nil
	}
	var pending *pendingSession
	var e error
	if p.name == "Qwen Code" {
		c.prunePending()
		if len(c.unsent) >= 3 {
			return "请先在已有的新对话发送第一条消息，再创建其他对话。"
		}
		epoch := c.epoch
		pending, e = holdNewSession(ctx, p, create, func() bool { return h.acpAllowed(epoch) })
	} else {
		e = p.read(ctx, create)
	}
	if e == acpLoginRequired {
		return acpLoginHint(p.name)
	}
	if e != nil || !h.acpAllowed(c.epoch) {
		if pending != nil {
			pending.cancel()
		}
		if sent {
			return "未确认新建结果，请先刷新会话列表，避免重复创建。"
		}
		if e == context.DeadlineExceeded {
			return "工具启动超时，未发出新建请求。请确认电脑上的工具已启动再试。"
		}
		return "工具未就绪，请刷新后重试。"
	}
	if c.acpRooms == nil {
		c.acpRooms = map[string]acpRoom{}
	}
	id := cs(room.summary["id"])
	if pending != nil {
		pending.room = room
		if c.unsent == nil {
			c.unsent = map[string]*pendingSession{}
		}
		c.unsent[id] = pending
	} else if c.acpNoList[p.name] {
		if c.acpCreated == nil {
			c.acpCreated = map[string]acpRoom{}
		}
		if len(c.acpCreated) >= 24 {
			oldest := ""
			for k, v := range c.acpCreated {
				if oldest == "" || v.summary["updated"].(int64) < c.acpCreated[oldest].summary["updated"].(int64) {
					oldest = k
				}
			}
			delete(c.acpCreated, oldest)
		}
		c.acpCreated[id] = room
	}
	c.acpRooms[id] = room
	page["thread"] = room.view(true)
	return ""
}
