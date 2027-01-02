package main

import (
	"context"
	"encoding/json"
	"maps"
	"os"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const canvasACPWrite = "canvas-acp-write"

func (r acpRoom) view(write bool) object {
	row := maps.Clone(r.summary)
	row["desktopTextOnly"] = true
	row["canSearch"] = r.load || r.resume
	if write && (r.load || r.resume) {
		delete(row, "access")
	}
	return row
}
func (h *host) acpAllowed(epoch string) bool {
	h.Lock()
	ok := !h.paused && epoch == h.instance
	h.Unlock()
	return ok && sharingPreference("canvas-allowed") && sharingPreference(canvasACP) && sharingPreference(canvasACPWrite)
}

type acpTurn struct {
	generation        uint64
	wake              chan struct{}
	mu                sync.Mutex
	room              acpRoom
	cancel            context.CancelFunc
	turn              string
	running           bool
	rows              []canvasLocalLine
	reply             strings.Builder
	note              string
	gravity           gravityPrefix
	staleReplay       bool
	transientBase     string // replay stamp before unsaved Cherry Studio turns
	toolID, toolTitle string
	card              object
	decision          chan bool
	ended             time.Time
}

// Locked by j.mu; changes before registration are detected by the cursor.
func (j *acpTurn) cursor() string { return j.turn + "/" + strconv.FormatUint(j.generation, 10) }
func (j *acpTurn) changed() {
	j.generation++
	if j.wake != nil {
		close(j.wake)
		j.wake = nil
	}
}
func (j *acpTurn) subscribe(cursor string) <-chan struct{} {
	j.mu.Lock()
	defer j.mu.Unlock()
	if !j.running || j.card != nil || cursor != j.cursor() {
		return nil
	}
	if j.wake == nil {
		j.wake = make(chan struct{})
	}
	return j.wake
}
func (j *acpTurn) statusLocked(row, page object) {
	if j.running {
		row["phase"] = "running"
		row["turn"] = j.turn
		if j.toolTitle != "" {
			page["note"] = "正在执行 · " + j.toolTitle
		}
		if j.card != nil {
			row["phase"] = "approval"
			page["question"] = j.card
		} else {
			page["eventCursor"] = j.cursor()
		}
	} else if j.note != "" {
		row["phase"] = "failed"
	} else {
		row["phase"] = "turn_finished"
	}
	if j.transientBase != "" {
		page["note"] = "已收到回复，未在 Cherry Studio 历史中确认保存。重新连接后可能不可见。"
	}
	if j.note != "" {
		page["note"] = j.note
	}
}
func (j *acpTurn) active() bool { j.mu.Lock(); defer j.mu.Unlock(); return j.running }
func (j *acpTurn) snapshot(row, page object) []canvasLocalLine {
	j.mu.Lock()
	defer j.mu.Unlock()
	j.statusLocked(row, page)
	rows := append([]canvasLocalLine(nil), j.rows...)
	if j.reply.Len() > 0 {
		id := j.turn + "-a"
		if j.room.load {
			id = "acp-" + strconv.Itoa(len(rows))
		}
		rows = append(rows, canvasLocalLine{id, "assistant", canvasRedact(j.reply.String())})
	}
	return rows
}
func (j *acpTurn) approval(ctx context.Context, p object, allow func() bool) object {
	denied := object{"outcome": object{"outcome": "cancelled"}}
	if cs(p["sessionId"]) != j.room.native || !allow() {
		return denied
	}
	option := ""
	for _, v := range ca(p["options"]) {
		if co(v)["kind"] == "allow_once" {
			option = cs(co(v)["optionId"])
			break
		}
	}
	tool := co(p["toolCall"])
	title := strings.TrimSpace(cs(tool["title"]))
	if option == "" || title == "" || len(title) > 1500 {
		return denied
	}
	detail := title
	if raw := tool["rawInput"]; raw != nil {
		data, _ := json.Marshal(raw)
		if len(data) > 4096 {
			return denied
		}
		detail += "\n" + string(data)
	}
	answer := make(chan bool, 1)
	j.mu.Lock()
	j.changed()
	j.decision = answer
	j.card = object{"id": uuid(), "title": "允许本次工具操作吗？", "detail": canvasRedact(detail), "options": []string{}, "input": false}
	j.mu.Unlock()
	defer func() { j.mu.Lock(); j.card = nil; j.decision = nil; j.mu.Unlock() }()
	select {
	case <-ctx.Done():
	case yes := <-answer:
		if yes && ctx.Err() == nil && allow() {
			return object{"outcome": object{"outcome": "selected", "optionId": option}}
		}
	}
	return denied
}
func localStamp(id string, rows []canvasLocalLine) string {
	data, _ := json.Marshal(rows)
	return canvasKey(id + string(data))
}

var acpReplaySlots = make(chan struct{}, 4)

func readACPHistory(ctx context.Context, r acpRoom, rows *[]canvasLocalLine) error {
	select {
	case acpReplaySlots <- struct{}{}:
		defer func() { <-acpReplaySlots }()
	case <-ctx.Done():
		return ctx.Err()
	}
	return r.program.read(ctx, func(p *acpReadPipe, load bool) error {
		if !load {
			return badACP
		}
		var e error
		*rows, e = r.replay(p)
		return e
	})
}
func (h *host) acpRPC(ctx context.Context, q canvasRequest, key string, page object, measure func(string, string) error) string {
	c := &h.canvas
	r, ok := c.acpRooms[q.Thread]
	if !ok {
		return "请刷新 ACP 会话列表。"
	}
	permitted := func() bool { return r.program.name != cherryBridgeName || readCherryConfig().Sessions[r.native] != "" }
	if !permitted() {
		delete(c.acpHistory, q.Thread)
		return "Cherry Studio 会话共享已撤回，请刷新列表。"
	}
	epoch := c.epoch
	allow := func() bool { return h.acpAllowed(epoch) && permitted() }
	write := allow() && (r.resume || r.load)
	j := c.acpJobs[q.Thread]
	c.prunePending()
	pending := c.unsent[q.Thread]
	dsh := !r.load && r.resume && r.program.name == "DeepSeek Harness"
	if q.Op == "interrupt" || q.Op == "answer" {
		if !write || j == nil {
			return "任务已结束或电脑未授权。"
		}
		j.mu.Lock()
		defer j.mu.Unlock()
		if !j.running {
			return "任务已结束。"
		}
		if q.Op == "interrupt" && q.Prompt == j.turn {
			j.note = "已停止本轮连接，请在电脑核对执行结果。"
			j.cancel()
		} else if q.Op == "answer" && j.card != nil && j.card["id"] == q.Prompt && j.decision != nil && (q.Text == "accept" || q.Text == "decline") {
			j.changed()
			j.decision <- q.Text == "accept"
			j.decision = nil
			j.card = nil
		} else {
			return "任务或确认请求已变化。"
		}
		page["receipt"] = "accepted"
		return ""
	}
	if q.ChatOptions != "" || len(q.FileIDs)+len(q.MacIDs) > 0 || q.ModelID != "" || q.Effort != "" {
		return "ACP 当前仅支持文字。"
	}
	var disk []canvasLocalLine
	readHistory := q.Op == "read" && r.program.name == "DeepSeek Harness" && (dsh || j == nil)
	if (readHistory || dsh && q.Op == "send" && write) && (j == nil || !j.active()) {
		// Decode outside the RPC lock. Another phone can approve, stop or switch
		// rooms while this file is being read. Never publish a superseded result.
		entry := c.historyFor(q.Thread)
		snapshot := *entry
		c.mu.Unlock()
		select {
		case dshReaders <- struct{}{}:
			disk = r.readDSH(&snapshot)
			<-dshReaders
		case <-ctx.Done():
		}
		c.mu.Lock()
		current, ok := c.acpRooms[q.Thread]
		if !ok || ctx.Err() != nil || epoch != c.epoch ||
			current.native != r.native || current.cwd != r.cwd || current.program.path != r.program.path ||
			current.load != r.load || current.resume != r.resume ||
			!sharingPreference(canvasACP) || !sharingPreference("canvas-allowed") {
			return "会话已变化，请刷新后重试。"
		}
		if q.Op == "send" && c.receipts[key] != "" {
			page["receipt"] = c.receipts[key]
			return ""
		}
		if c.acpJobs[q.Thread] != j {
			return "会话已变化，请刷新后重试。"
		}
		if c.acpHistory[q.Thread] == entry && snapshot.used == entry.used {
			if disk == nil && entry.version != "" {
				delete(c.acpHistory, q.Thread)
			} else {
				*entry = snapshot
			}
		}
		write = allow()
	}
	if q.Op == "read" {
		row := r.view(write)
		page["thread"] = row
		var rows []canvasLocalLine
		if j != nil {
			j.mu.Lock()
			fresh := j.running || j.gravity.count > 0 || j.transientBase != "" || !r.load || time.Since(j.ended) < 15*time.Second
			j.mu.Unlock()
			if !fresh {
				delete(c.acpJobs, q.Thread)
				j = nil
			}
		}
		if !r.load && j == nil {
			page["note"] = "此工具无法回放旧消息，仅显示本次连接期间的对话。"
		}
		if j != nil {
			rows = j.snapshot(row, page)
			if g := j.gravity; g.count > 0 {
				if k, f := c.gravityMatch(q.Thread); k != "" && f.path == g.file.path {
					c.mu.Unlock()
					display, matched := g.display(q.Thread, rows)
					c.mu.Lock()
					now, current := c.gravityMatch(q.Thread)
					if ctx.Err() != nil || c.epoch != epoch || c.acpJobs[q.Thread] != j || now != k || current != f || !sharingPreference(canvasACP) {
						return "会话已变化，请刷新后重试。"
					}
					if matched {
						rows = display
						page["_gravityLocal"] = true
					} else if row["phase"] == "turn_finished" || row["phase"] == "failed" {
						delete(c.acpJobs, q.Thread)
						delete(c.acpHistory, q.Thread)
						return "电脑历史已更新，请刷新会话。"
					}
				}
			}

			if dsh && row["phase"] == "turn_finished" {
				rows = appendDesktopDSH(rows, disk)
			}
		} else if pending != nil {
			page["note"] = "首条消息发送后保存对话，空白会话保留 5 分钟。"
		} else if dsh || len(disk) > 0 {
			rows = disk
			if len(rows) > 0 {
				page["note"] = "已读取本机最近的对话记录。"
				row["canSearch"] = true
			} else {
				page["note"] = "未找到可读取的本机历史，请在电脑上打开原会话后刷新。"
			}
		} else if r.load {
			cache := c.historyFor(q.Thread)
			if time.Now().After(cache.until) {
				// Starting a CLI and replaying its history can take seconds. Share
				// one in-flight read per cache entry without blocking other rooms.
				fetch := cache.fetch
				leader := fetch == nil
				if leader {
					fetch = &acpFetch{done: make(chan struct{})}
					cache.fetch = fetch
					c.mu.Unlock()
					fetch.err = readACPHistory(ctx, r, &rows)
					c.mu.Lock()
					if fetch.err == nil {
						fetch.err = ctx.Err()
					}
					cache.fetch = nil
					close(fetch.done)
				} else {
					c.mu.Unlock()
					select {
					case <-ctx.Done():
					case <-fetch.done:
					}
					c.mu.Lock()
				}
				current, exists := c.acpRooms[q.Thread]
				if ctx.Err() != nil || epoch != c.epoch || !exists || c.acpHistory[q.Thread] != cache || c.acpJobs[q.Thread] != nil ||
					current.native != r.native || current.cwd != r.cwd || current.program.name != r.program.name || current.program.path != r.program.path ||
					!slices.Equal(current.program.args, r.program.args) || !current.load || current.resume != r.resume ||
					!sharingPreference(canvasACP) || !sharingPreference("canvas-allowed") {
					return "会话已变化，请刷新后重试。"
				}
				page["thread"] = current.view(allow())
				err := fetch.err
				if err != nil && r.program.name == "Antigravity ACP" {
					cache.until = time.Time{}
					if local, problem := h.gravityFallback(ctx, q, page, cache, true); local {
						return problem
					}
				}
				if err == context.DeadlineExceeded {
					return "工具加载会话超时，请确认电脑上的工具已启动再试。"
				}
				if err == acpLoginRequired {
					return acpLoginHint(r.program.name)
				}
				if err != nil {
					return "未能读取 ACP 正文，请检查电脑上的会话和登录状态。"
				}
				if leader {
					cache.until = time.Now().Add(30 * time.Second)
					cache.rows = rows
				}
			}
			rows = cache.rows
			if len(rows) == 0 && r.program.name == "Antigravity ACP" {
				if local, problem := h.gravityFallback(ctx, q, page, cache, false); local {
					return problem
				}
			}
		}
		if q.Timeline {
			return localTimeline(rows, q, page)
		}
		fillLocalPage(rows, q, page)
		return ""
	}
	if q.Op == "send" && r.program.name == "Antigravity ACP" && j == nil && r.load && r.summary["owned"] != true {
		if cache := c.acpHistory[q.Thread]; cache != nil && cache.until.IsZero() {
			return "请先重新打开 Antigravity 会话，确认已恢复后再发送。"
		}
	}
	if !write || q.Op != "send" || !canvasThreadID.MatchString(q.ID) || q.Prompt != "" || len(q.Text) > 64000 || strings.TrimSpace(q.Text) == "" {
		return "请在电脑授权 ACP 文字续聊。"
	}
	if j != nil && j.active() {
		return "上一轮还在执行。"
	}
	var previous []canvasLocalLine
	if j != nil {
		previous = j.snapshot(object{}, object{})
		if dsh {
			j.mu.Lock()
			success := j.note == ""
			j.mu.Unlock()
			if success {
				previous = appendDesktopDSH(previous, disk)
			}
		}
	} else if dsh {
		previous = disk
	}
	if c.acpJobs == nil {
		c.acpJobs = map[string]*acpTurn{}
	}
	if len(c.acpJobs) >= 8 && j == nil {
		oldest := ""
		var when time.Time
		for id, v := range c.acpJobs {
			v.mu.Lock()
			if !v.running && (oldest == "" || v.ended.Before(when)) {
				oldest = id
				when = v.ended
			}
			v.mu.Unlock()
		}
		if oldest == "" {
			return "请等待已有任务完成。"
		}
		delete(c.acpJobs, oldest)
	}
	finish, problem := c.reserveCanvas(key, measure)
	if problem != "" {
		return problem
	}
	defer finish()
	if dsh && runtime.GOOS == "windows" && len(disk) > 0 && validDSHID(r.native) && pluginEnabled() {
		if len(q.Text) > 12000 {
			return "单条消息超过 12000 字节，请分段发送。"
		}
		if !allow() || ctx.Err() != nil {
			return "授权已变化，请刷新。"
		}
		if path := harnessPipe(); path != "" {
			if channel, err := os.OpenFile(path, os.O_RDWR, 0); err == nil {
				c.receipts[key] = "pending"
				c.mu.Unlock()
				ok := sendHarness(ctx, channel, r.native, q.ID, q.Text)
				c.mu.Lock()
				if c.epoch != epoch {
					return "共享已变化，请核对原会话。"
				}
				if !ok {
					c.rememberCanvasReceipt(key, "unknown")
					return "未收到 DeepSeek Harness 回执，请核对原会话，未重复发送。"
				}
				delete(c.acpHistory, q.Thread)
				delete(c.acpJobs, q.Thread)
				c.rememberCanvasReceipt(key, "accepted")
				page["receipt"] = "accepted"
				return ""
			}
		}
	}
	run, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	job := &acpTurn{room: r, turn: uuid(), cancel: cancel, running: true}
	if r.program.name == "Antigravity ACP" && r.load {
		if k, file := c.gravityMatch(q.Thread); k != "" {
			job.gravity.file = file
			if j != nil && j.gravity.file.path == file.path {
				job.gravity = j.gravity
			}
		}
	}
	if j != nil && r.program.name == cherryBridgeName {
		j.mu.Lock()
		job.transientBase = j.transientBase
		j.mu.Unlock()
	}
	ready := make(chan bool, 1)
	if pending != nil {
		if q.Revision != "" && q.Revision != localStamp(q.Thread, nil) {
			cancel()
			return "电脑对话已更新，请刷新后再发送。"
		}
		delete(c.unsent, q.Thread)
	}
	go job.start(run, ctx, q, previous, allow, ready, pending)
	if !<-ready {
		cancel()
		if job.staleReplay {
			delete(c.acpJobs, q.Thread)
			delete(c.acpHistory, q.Thread)
			return "电脑对话已更新，请刷新后再发送。"
		}

		return "无法确认续聊，请刷新后核对电脑会话和授权。"
	}
	delete(c.acpHistory, q.Thread)
	c.acpJobs[q.Thread] = job
	c.rememberCanvasReceipt(key, "accepted")
	page["receipt"] = "accepted"
	return ""
}

// The phone RPC owns startup only. After the prompt is written the host owns the turn.
func (j *acpTurn) start(run, request context.Context, q canvasRequest, previous []canvasLocalLine, allow func() bool, ready chan bool, pending *pendingSession) {
	defer j.cancel()
	startup := time.AfterFunc(acpForegroundLimit, j.cancel)
	defer startup.Stop()
	go func() {
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		for {
			select {
			case <-run.Done():
				return
			case <-tick.C:
				if !allow() {
					j.cancel()
					return
				}
			}
		}
	}()
	sent := false
	r := j.room
	var base string
	connect := r.program.connect
	if pending != nil {
		connect = pending.use
	}
	err := connect(run, func(p *acpReadPipe, load bool) error {
		if pending != nil {
			if q.Revision != "" && q.Revision != localStamp(q.Thread, nil) {
				return badACP
			}
		} else if r.load && load {
			rows, e := r.replay(p)
			if e != nil {
				return e
			}
			if r.program.name == cherryBridgeName {
				base = localStamp(q.Thread, rows)
				if j.transientBase != "" {
					if base != j.transientBase {
						j.staleReplay = true
						return badACP
					}
					rows = previous
				}
			}
			display := rows
			if len(rows) == 0 && j.gravity.file.path != "" {
				if j.gravity.count == 0 {
					previous = nil
				}
				visible, matched := j.gravity.display(q.Thread, previous)
				if !matched && j.gravity.count == 0 && (q.Revision == "" || q.Revision == localStamp(q.Thread, rows)) {
					// An empty file does not make a genuinely new ACP session read-only.
					j.gravity = gravityPrefix{}
				} else if !matched {
					j.staleReplay = true
					return badACP
				} else if j.gravity.count == 0 {
					j.gravity.count = len(visible)
					j.gravity.digest = localStamp(q.Thread, visible)
				}
				display = visible
				rows = previous
			} else {
				j.gravity = gravityPrefix{}
			}
			if q.Revision != "" && q.Revision != localStamp(q.Thread, display) {
				j.staleReplay = true
				return badACP
			}
			previous = rows
			if j.transientBase != "" || j.gravity.count > 0 {
				total := 0
				for i := len(previous) - 1; i >= 0; i-- {
					total += len(previous[i].Text)
					if total > 4<<20 || len(previous)-i > 400 {
						if j.gravity.count > 0 {
							// Refresh from the native transcript instead of losing the prefix anchor.
							j.staleReplay = true
							return badACP
						}
						previous = previous[i+1:]
						break
					}
				}
			}
		} else if !r.load && r.resume && p.resume {
			if q.Revision != "" && q.Revision != localStamp(q.Thread, previous) {
				return badACP
			}
			if _, e := p.call("session/resume", object{"sessionId": r.native, "cwd": r.cwd, "mcpServers": []any{}}, nil); e != nil {
				return e
			}
		} else {
			return badACP
		}
		if j.gravity.count > 0 && (!sharingPreference(canvasExtra) || !sharingPreference(canvasHistory)) {
			return badACP
		}
		if request.Err() != nil || run.Err() != nil || !allow() {
			return badACP
		}
		userID := j.turn + "-u"
		if r.load {
			userID = "acp-" + strconv.Itoa(len(previous))
		} else {
			bytes := 0
			for i := len(previous) - 1; i >= 0; i-- {
				bytes += len(previous[i].Text)
				if bytes > 4<<20 || len(previous)-i > 100 {
					previous = previous[i+1:]
					break
				}
			}
		}
		j.rows = append(previous, canvasLocalLine{userID, "user", canvasRedact(q.Text)})
		p.sent = func() { startup.Stop(); sent = true; ready <- true }
		p.permission = func(v object) object { return j.approval(run, v, allow) }
		res, e := p.call("session/prompt", object{"sessionId": r.native, "prompt": []object{{"type": "text", "text": q.Text}}}, func(v object) {
			if cs(v["sessionId"]) != r.native {
				return
			}
			u := co(v["update"])
			content := co(u["content"])
			if u["sessionUpdate"] == "tool_call" || u["sessionUpdate"] == "tool_call_update" {
				j.mu.Lock()
				defer j.mu.Unlock()
				id := cs(u["toolCallId"])
				if id == "" {
					return
				}
				if title := cs(u["title"]); title != "" {
					j.changed()
					j.toolID = id
					j.toolTitle = short(canvasRedact(title), 100)
				}
				if id == j.toolID && (u["status"] == "completed" || u["status"] == "failed") {
					j.changed()
					j.toolTitle = ""
				}
				return
			}
			if u["sessionUpdate"] != "agent_message_chunk" || content["type"] != "text" {
				return
			}
			j.mu.Lock()
			defer j.mu.Unlock()
			if j.reply.Len()+len(cs(content["text"])) > 1<<20 {
				j.note = "回复过长，请在电脑查看。"
				j.cancel()
				return
			}
			j.reply.WriteString(cs(content["text"]))
			j.changed()
		})
		if e != nil {
			return e
		}
		if r.program.name == cherryBridgeName {
			j.mu.Lock()
			if co(res["_meta"])["sharkodeTransient"] == true {
				j.transientBase = base
			} else {
				j.transientBase = ""
			}
			j.mu.Unlock()
		}
		if cs(res["stopReason"]) != "end_turn" {
			return badACP
		}
		return nil
	})
	if !sent {
		ready <- false
		return
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	j.changed()
	j.running = false
	j.ended = time.Now()
	if err == acpLoginRequired && j.note == "" {
		j.note = acpLoginHint(r.program.name)
	}
	if err != nil {
		j.transientBase = ""
	}
	if err != nil && j.note == "" {
		j.note = "任务未正常结束，请先在电脑核对执行结果。"
	}
}

// Do not cache local messages in ACP history or send them to the agent.
func (h *host) gravityFallback(ctx context.Context, q canvasRequest, page object, cache *acpCache, failed bool) (bool, string) {
	c := &h.canvas
	key, file := c.gravityMatch(q.Thread)
	if key == "" {
		return false, ""
	}
	epoch, room, until := c.epoch, c.acpRooms[q.Thread], cache.until
	c.mu.Unlock()
	var rows []canvasLocalLine
	if root := historyRoot(); root != nil {
		rows = gravityLines(root, file, 8<<20)
		root.Close()
	}
	c.mu.Lock()
	id, now := c.gravityMatch(q.Thread)
	if ctx.Err() != nil || epoch != c.epoch || key != id || now != file || c.acpHistory[q.Thread] != cache || cache.until != until || cache.fetch != nil || c.acpJobs[q.Thread] != nil || !sharingPreference(canvasACP) {
		return true, "会话已变化，请刷新后重试。"
	}
	if len(rows) == 0 {
		return false, ""
	}
	row := room.view(!failed && h.acpAllowed(epoch))
	if failed {
		row["access"] = "只读"
		page["note"] = "Antigravity 未恢复会话，当前显示本机历史。请确认 agy 登录后刷新。"
	} else {
		page["note"] = "已恢复会话，历史消息来自本机。"
	}
	page["thread"] = row
	page["_gravityLocal"] = true
	if q.Timeline {
		return true, localTimeline(rows, q, page)
	}
	fillLocalPage(rows, q, page)
	return true, ""
}
