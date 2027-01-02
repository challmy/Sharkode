package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strconv"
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
type acpFetch struct {
	done chan struct{}
	err  error
}
type acpCache struct {
	fetch   *acpFetch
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
	programs := acpCatalogPrograms()
	if cherryConfigPath() != "" {
		if exe, err := os.Executable(); err == nil {
			programs = append(programs, acpProgram{cherryBridgeName, exe, []string{"--canvas-cherry-acp"}})
		}
	}
	return programs
}

type acpReadPipe struct {
	in         *json.Encoder
	out        *bufio.Scanner
	seq        int
	resume     bool
	sent       func()
	permission func(object) object
}

var acpLoginRequired = errors.New("ACP login required")

func acpLoginHint(name string) string {
	if name == "Antigravity ACP" {
		return "Antigravity ACP · 请在 Windows 终端运行 agy 完成登录，然后刷新 Canvas。"
	}
	return name + " · 请在电脑登录命令行客户端后刷新。"
}

var acpNoListing = errors.New("ACP session listing unsupported")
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
			if message := strings.ToLower(cs(co(msg["error"])["message"])); strings.Contains(message, "authentication required") || strings.Contains(message, "not authenticated") {
				return nil, acpLoginRequired
			}
			if method == "session/list" && co(msg["error"])["code"] == float64(-32601) {
				return nil, acpNoListing
			}
			if msg["error"] != nil || co(msg["result"]) == nil {
				return nil, badACP
			}
			return co(msg["result"]), nil
		}
	}
	return nil, badACP
}

// The phone allows 16 seconds. Leave room for transport and process reaping.
const acpForegroundLimit = 10 * time.Second
const acpDiscoveryLimit = 6 * time.Second

func (program acpProgram) read(ctx context.Context, run func(*acpReadPipe, bool) error) error {
	ctx, cancel := context.WithTimeout(ctx, acpForegroundLimit)
	defer cancel()
	err := program.connect(ctx, run)
	if err != nil && ctx.Err() != nil {
		return ctx.Err()
	}
	return err
}
func (program acpProgram) connect(ctx context.Context, run func(*acpReadPipe, bool) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmd := exec.CommandContext(ctx, program.path, program.args...)
	if useHarnessDesktop(program) {
		cmd.Env = append(os.Environ(), "ELECTRON_RUN_AS_NODE=1")
	}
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
func acpTimestamp(s object) int64 {
	for _, key := range []string{"updatedAt", "updated_at", "lastUpdatedAt", "createdAt", "created_at"} {
		v, ok := s[key]
		if !ok {
			continue
		}
		text := strings.TrimSpace(fmt.Sprint(v))
		if date, err := time.Parse(time.RFC3339Nano, text); err == nil && date.Unix() >= 1e9 {
			return date.Unix()
		}
		if seconds, err := strconv.ParseFloat(text, 64); err == nil {
			if seconds >= 1e12 {
				seconds /= 1000
			}
			if seconds >= 1e9 && seconds < 4102444800 {
				return int64(seconds)
			}
		}
	}
	return 0
}

func (a acpProgram) list(ctx context.Context) (map[string]acpRoom, error) {
	return a.inspect(ctx, nil, nil)
}
func (a acpProgram) inspect(ctx context.Context, reusable, localIndex *bool) (map[string]acpRoom, error) {
	rooms := map[string]acpRoom{}
	err := a.read(ctx, func(p *acpReadPipe, load bool) error {
		if reusable != nil {
			*reusable = (load || p.resume) && a.name != cherryBridgeName
		}
		scopes := []string{""}
		if a.name == "Qwen Code" {
			scopes = append(scopes, qwenProjects(ctx)...)
		}
		for _, scope := range scopes {
			params := object{}
			if scope != "" {
				params["cwd"] = scope
			}
			for i := 0; i < 4 && len(rooms) < 24; i++ {
				r, e := p.call("session/list", params, nil)
				if errors.Is(e, acpNoListing) && a.name == "Gemini CLI" && load && i == 0 {
					if localIndex != nil {
						*localIndex = true
					}
					r = object{"sessions": geminiSessions(ctx)}
				} else if e != nil {
					return e
				}
				for _, v := range ca(r["sessions"]) {
					s := co(v)
					native, cwd := cs(s["sessionId"]), cs(s["cwd"])
					if scope != "" && cwd != scope || native == "" || !localClaudePath(cwd) || len(native) > 2048 || len(cwd) > 4096 {
						continue
					}
					id := "acp/" + canvasKey(a.name+"\x00"+native+"\x00"+cwd)
					title := short(canvasRedact(cs(s["title"])), 80)
					stamp := acpTimestamp(s)
					if a.name == "DeepSeek Harness" && (stamp == 0 || title == "") {
						date, label := dshMetadata(native, cwd)
						if stamp == 0 {
							stamp = date
						}
						if title == "" {
							title = label
						}
					}
					if title == "" {
						title = a.name
					}
					access := "只读"
					if !load {
						access = "仅摘要"
					}
					row := object{"id": id, "provider": a.name, "title": title, "preview": "", "owned": false, "updated": stamp, "phase": "idle", "access": access}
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
		}
		return nil
	})
	return rooms, err
}
func (c *canvasClient) scanACP(ctx context.Context, page object, programs []acpProgram) []object {
	return c.scanACPUpdates(ctx, page, programs, nil)
}
func (c *canvasClient) scanACPUpdates(ctx context.Context, page object, programs []acpProgram, publish func([]string)) []object {
	c.acpRooms = map[string]acpRoom{}
	c.acpProviders = map[string]acpProgram{}
	c.acpNoList = map[string]bool{}
	c.acpHistory = nil
	hints, _ := page["detected"].([]string)
	if len(programs) == 0 {
		hints = append(hints, "ACP · 未找到支持的命令行工具。请在电脑安装对应 CLI 并重启 Sharkode Host")
	}
	type result struct {
		program              acpProgram
		reusable, localIndex bool
		rooms                map[string]acpRoom
		err                  error
	}
	// Limit simultaneous CLI startups and keep one shared list deadline.
	ctx, cancel := context.WithTimeout(ctx, acpDiscoveryLimit)
	defer cancel()
	slots := make(chan struct{}, 5)
	results := make(chan result, len(programs))
	for _, a := range programs {
		go func(a acpProgram) {
			select {
			case slots <- struct{}{}:
				defer func() { <-slots }()
			case <-ctx.Done():
				results <- result{a, false, false, nil, ctx.Err()}
				return
			}
			var reusable, localIndex bool
			rooms, e := a.inspect(ctx, &reusable, &localIndex)
			if e != nil && ctx.Err() != nil {
				e = ctx.Err()
			}
			results <- result{a, reusable, localIndex, rooms, e}
		}(a)
	}
	var rows []object
	for i := range programs {
		r := <-results
		noList := errors.Is(r.err, acpNoListing) && len(r.rooms) == 0
		if (noList || r.localIndex && r.err == nil) && r.reusable {
			c.acpNoList[r.program.name] = true
		}
		if r.reusable && (r.err == nil || noList) {
			c.acpProviders[r.program.name] = r.program
		}
		if errors.Is(r.err, acpLoginRequired) {
			hints = append(hints, acpLoginHint(r.program.name))
			continue
		}
		if noList {
			hint := "不支持列出历史，也无法恢复会话"
			if r.reusable {
				hint = "不支持导入历史，可在授权后尝试新建。仅保留本次连接新建的会话"
			}
			hints = append(hints, r.program.name+" · "+hint)
			if publish != nil && r.reusable && i+1 < len(programs) {
				publish(hints)
			}
			continue
		}
		if r.err != nil && len(r.rooms) > 0 {
			hints = append(hints, r.program.name+" · 后续分页读取失败，已保留部分会话，请刷新重试")
		} else if errors.Is(r.err, context.DeadlineExceeded) {
			hints = append(hints, r.program.name+" · 会话发现超时，请刷新重试")
			continue
		} else if r.err != nil {
			hints = append(hints, r.program.name+" · 无法读取 ACP 列表，请检查登录状态和命令版本")
			continue
		}
		if len(r.rooms) == 0 {
			hints = append(hints, r.program.name+" · 已发现工具，暂无可读取的本机项目会话")
		}
		for k, room := range r.rooms {
			c.acpRooms[k] = room
			rows = append(rows, room.view(sharingPreference(canvasACPWrite)))
		}
		if publish != nil && i+1 < len(programs) && (len(r.rooms) > 0 || r.reusable) {
			publish(hints)
		}
	}
	sortACPRows(rows)
	page["detected"] = hints
	return rows
}
func sortACPRows(rows []object) {
	sort.Slice(rows, func(i, j int) bool {
		a, b := rows[i], rows[j]
		if a["updated"] != b["updated"] {
			return a["updated"].(int64) > b["updated"].(int64)
		}
		return cs(a["id"]) < cs(b["id"])
	})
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
		if r.program.name == "Gemini CLI" && next == "user" && role == "" && geminiSetup(text) {
			return
		}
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
	if err == acpLoginRequired {
		return nil, err
	}
	if err != nil || overflow {
		return nil, badACP
	}
	flush()
	return rows, nil
}
