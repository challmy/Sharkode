package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const canvasACP = "canvas-acp-read"

type acpProgram struct {
	name, path string
	args       []string
}
type acpRoom struct {
	program      acpProgram
	native, cwd  string
	summary      object
	load, resume bool
}
type acpCache struct {
	version string
	source  os.FileInfo
	used    time.Time
	until   time.Time
	rows    []canvasLocalLine
}

// Bounded per-room history. Never borrow the last open thread's messages.
func (c *canvasClient) historyFor(id string) *acpCache {
	if c.acpHistory == nil {
		c.acpHistory = make(map[string]*acpCache)
	}
	if cached := c.acpHistory[id]; cached != nil {
		cached.used = time.Now()
		return cached
	}
	if len(c.acpHistory) >= 4 {
		var oldest string
		for key, v := range c.acpHistory {
			if oldest == "" || v.used.Before(c.acpHistory[oldest].used) {
				oldest = key
			}
		}
		delete(c.acpHistory, oldest)
	}
	entry := &acpCache{used: time.Now()}
	c.acpHistory[id] = entry
	return entry
}

// Resolve only known local entry points. Do not execute shell shims, npm install
// commands, or command strings obtained from the phone.
func acpPrograms() []acpProgram {
	var out []acpProgram
	base := os.Getenv("APPDATA")
	node, nodeErr := exec.LookPath("node.exe")
	for _, spec := range []struct {
		name, exe, entry string
		args             []string
	}{
		{"DeepSeek Harness", "dsh.exe", "@deepseek-ai/dsh/lib/bin.js", []string{"--profile", "acp"}},
		{"Antigravity ACP", "agy.exe", "", []string{"acp", "--process-per-session"}},
		{"OpenCode", "opencode.exe", "", []string{"acp"}},
		{"Gemini CLI", "gemini.exe", "@google/gemini-cli/bundle/gemini.js", []string{"--acp"}},
		{"Qwen Code", "qwen.exe", "@qwen-code/qwen-code/cli-entry.js", []string{"--acp"}},
	} {
		if path, err := exec.LookPath(spec.exe); err == nil && localClaudePath(path) {
			out = append(out, acpProgram{spec.name, path, spec.args})
			continue
		}
		if spec.entry == "" || !localClaudePath(base) || nodeErr != nil || !localClaudePath(node) {
			continue
		}
		entry := filepath.Join(base, "npm", "node_modules", filepath.FromSlash(spec.entry))
		if st, err := os.Lstat(entry); err == nil && st.Mode().IsRegular() {
			out = append(out, acpProgram{spec.name, node, append([]string{entry}, spec.args...)})
		}
	}
	return out
}

type acpReadPipe struct {
	in         *json.Encoder
	out        *bufio.Scanner
	seq        int
	resume     bool
	sent       func()
	permission func(object) object
}

var badACP = errors.New("ACP response unavailable")

func (p *acpReadPipe) call(method string, params object, onUpdate func(object)) (object, error) {
	p.seq++
	if err := p.in.Encode(object{"jsonrpc": "2.0", "id": p.seq, "method": method, "params": params}); err != nil {
		return nil, err
	}
	if p.sent != nil {
		p.sent()
		p.sent = nil
	}
	for n := 0; n < 16384 && p.out.Scan(); n++ {
		var msg object
		if json.Unmarshal(p.out.Bytes(), &msg) != nil || msg["jsonrpc"] != "2.0" {
			return nil, badACP
		}
		if m := cs(msg["method"]); m != "" {
			if id, ok := msg["id"]; ok {
				if m == "session/request_permission" && p.permission != nil {
					if err := p.in.Encode(object{"jsonrpc": "2.0", "id": id, "result": p.permission(co(msg["params"]))}); err != nil {
						return nil, err
					}
					continue
				}
				// No filesystem or terminal RPCs.
				if err := p.in.Encode(object{"jsonrpc": "2.0", "id": id, "error": object{"code": -32601, "message": "Unsupported"}}); err != nil {
					return nil, err
				}
			} else if m == "session/update" && onUpdate != nil {
				onUpdate(co(msg["params"]))
			}
			continue
		}
		if msg["id"] == float64(p.seq) {
			if msg["error"] != nil || co(msg["result"]) == nil {
				return nil, badACP
			}
			return co(msg["result"]), nil
		}
	}
	return nil, badACP
}
func (program acpProgram) read(ctx context.Context, run func(*acpReadPipe, bool) error) error {
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	return program.connect(ctx, run)
}
func (program acpProgram) connect(ctx context.Context, run func(*acpReadPipe, bool) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmd := exec.CommandContext(ctx, program.path, program.args...)
	hideCanvas(cmd)
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	cmd.Dir = home
	in, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	defer out.Close()
	if err = cmd.Start(); err != nil {
		return err
	}
	defer func() {
		in.Close()
		// Allow ACP to persist the final assistant message before reaping the child.
		timer := time.AfterFunc(1500*time.Millisecond, cancel)
		cmd.Wait()
		timer.Stop()
	}()
	// Bound a broken agent even when it leaves a child holding stdout.
	stop := context.AfterFunc(ctx, func() { out.Close(); in.Close() })
	defer stop()
	p := &acpReadPipe{in: json.NewEncoder(in), out: bufio.NewScanner(out)}
	p.out.Buffer(nil, 2<<20)
	init, err := p.call("initialize", object{"protocolVersion": 1, "clientCapabilities": object{}, "clientInfo": object{"name": "Sharkode", "version": "1"}}, nil)
	if err != nil || init["protocolVersion"] != float64(1) {
		return badACP
	}
	caps := co(init["agentCapabilities"])
	p.resume = co(co(caps["sessionCapabilities"])["resume"]) != nil
	return run(p, caps["loadSession"] == true || co(co(caps["sessionCapabilities"])["load"]) != nil)
}
func (a acpProgram) list(ctx context.Context) (map[string]acpRoom, error) {
	rooms := map[string]acpRoom{}
	err := a.read(ctx, func(p *acpReadPipe, load bool) error {
		params := object{}
		for i := 0; i < 4 && len(rooms) < 24; i++ {
			r, e := p.call("session/list", params, nil)
			if e != nil {
				return e
			}
			for _, v := range ca(r["sessions"]) {
				s := co(v)
				native, cwd := cs(s["sessionId"]), cs(s["cwd"])
				if native == "" || !localClaudePath(cwd) || len(native) > 2048 || len(cwd) > 4096 {
					continue
				}
				id := "acp/" + canvasKey(a.name+"\x00"+native+"\x00"+cwd)
				title := short(canvasRedact(cs(s["title"])), 80)
				if title == "" {
					title = a.name
				}
				stamp, _ := time.Parse(time.RFC3339Nano, cs(s["updatedAt"]))
				access := "只读"
				if !load {
					access = "仅摘要"
				}
				row := object{"id": id, "provider": a.name, "title": title, "preview": "", "owned": false, "updated": max(stamp.Unix(), 0), "phase": "idle", "access": access}
				rooms[id] = acpRoom{a, native, cwd, row, load, p.resume}
				if len(rooms) >= 24 {
					break
				}
			}
			cursor := cs(r["nextCursor"])
			if cursor == "" || params["cursor"] == cursor {
				break
			}
			params["cursor"] = cursor
		}
		return nil
	})
	return rooms, err
}
func (c *canvasClient) discoverACP(ctx context.Context, page object) []object {
	c.acpRooms = map[string]acpRoom{}
	c.acpHistory = nil
	programs := acpPrograms()
	hints, _ := page["detected"].([]string)
	if len(programs) == 0 {
		hints = append(hints, "ACP · 未找到 dsh、agy、opencode、gemini 或 qwen 命令")
	}
	type result struct {
		name  string
		rooms map[string]acpRoom
		err   error
	}
	results := make(chan result, len(programs))
	for _, a := range programs {
		go func() { rooms, e := a.list(ctx); results <- result{a.name, rooms, e} }()
	}
	var rows []object
	for range programs {
		r := <-results
		if r.err != nil {
			hints = append(hints, r.name+" · 无法读取 ACP 列表，请检查登录状态和命令版本")
			continue
		}
		if len(r.rooms) == 0 {
			hints = append(hints, r.name+" · 已发现工具，暂无可读取的本机项目会话")
		}
		for k, room := range r.rooms {
			c.acpRooms[k] = room
			rows = append(rows, room.view(sharingPreference(canvasACPWrite)))
		}
	}
	sort.Slice(rows, func(i, j int) bool {
		a, b := rows[i], rows[j]
		if a["updated"] != b["updated"] {
			return a["updated"].(int64) > b["updated"].(int64)
		}
		return cs(a["id"]) < cs(b["id"])
	})
	page["detected"] = hints
	return rows
}
func (r acpRoom) replay(p *acpReadPipe) ([]canvasLocalLine, error) {
	var rows []canvasLocalLine
	var b strings.Builder
	role := ""
	size := 0
	overflow := false
	flush := func() {
		if b.Len() > 0 {
			rows = append(rows, canvasLocalLine{fmt.Sprintf("acp-%d", len(rows)), role, canvasRedact(b.String())})
			b.Reset()
		}
	}
	_, err := p.call("session/load", object{"sessionId": r.native, "cwd": r.cwd, "mcpServers": []any{}}, func(v object) {
		if cs(v["sessionId"]) != r.native || overflow {
			return
		}
		u := co(v["update"])
		content := co(u["content"])
		next := ""
		switch cs(u["sessionUpdate"]) {
		case "user_message_chunk":
			next = "user"
		case "agent_message_chunk":
			next = "assistant"
		default:
			return
		}
		if content["type"] != "text" {
			return
		}
		text := cs(content["text"])
		size += len(text)
		if size > 4<<20 {
			overflow = true
			return
		}
		if next != role {
			flush()
			role = next
		}
		b.WriteString(text)
	})
	if err != nil || overflow {
		return nil, badACP
	}
	flush()
	return rows, nil
}
