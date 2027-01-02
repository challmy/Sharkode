package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"

	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// One serialized connection per host. Prefer the desktop control service, falling back to the local catalog.
// Never resume a thread in another writer or replay an ambiguous send.
var canvasThreadID = regexp.MustCompile("(?i)^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$")

type canvasClient struct {
	chatInFlight string
	acpJobs      map[string]*acpTurn
	pendingACP   *acpListing
	acpProviders map[string]acpProgram
	acpNoList    map[string]bool
	acpCreated   map[string]acpRoom
	unsent       map[string]*pendingSession
	acpFolders   map[string]string
	acpRooms     map[string]acpRoom
	acpHistory   map[string]*acpCache
	listDeadline time.Time
	startupCtx   context.Context
	claudeRooms  map[string]claudeRoom
	claudeJobs   map[string]*claudeJob
	codexLocal   codexLocalState
	editors      map[string]editorRecord
	sources      map[string]canvasSource
	deliver      func(context.Context, string, string) string
	folders      map[string]string
	drafts       map[string]*canvasDraft
	respond      func(any) error
	efforts      map[string][]string
	mu           sync.Mutex
	watches      map[string]string
	watchCursor  string
	watchRetry   time.Time
	epoch        string
	call         func(string, object) (object, error)
	close        func()
	adopt        func(*canvasClient)
	timer        *time.Timer
	serial       int
	catalog      map[string]object
	cursors      map[string]bool
	receipts     map[string]string
	submissions  map[string][32]byte
	order        []string
}
type canvasRequest struct {
	ProgressiveList                                                             bool
	EventCursor, SearchText                                                     string
	Offsets                                                                     map[string]canvasPosition
	Revision, Workspace, Provider, Prompt                                       string
	Answers                                                                     map[string]string
	Op, Thread, ID, Text, Session, Before, Cursor, ModelID, Effort, ChatOptions string
	Timeline                                                                    bool
	FileIDs, MacIDs                                                             []string
}

func cs(x any) string { s, _ := x.(string); return s }
func co(x any) object { o, _ := x.(object); return o }
func ca(x any) []any  { a, _ := x.([]any); return a }
func short(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}
func canvasKey(id string) string {
	v := sha256.Sum256([]byte("sharkode.codex/" + id))
	return fmt.Sprintf("%x", v[:16])
}
func (c *canvasClient) disconnect() {
	if c.close != nil {
		c.close()
	}
	c.call = nil
	c.drafts = nil
	c.respond = nil
	c.close = nil
	c.adopt = nil
}
func (c *canvasClient) connect() error {
	if c.call != nil {
		return nil
	}
	tool := canvasTool()
	if e := c.open(exec.Command(tool, "app-server", "proxy")); e == nil {
		return nil
	}
	if !c.listDeadline.IsZero() && !time.Now().Before(c.listDeadline) {
		return context.DeadlineExceeded
	}
	return c.open(exec.Command(tool, "app-server"))
}
func (c *canvasClient) open(cmd *exec.Cmd) error {
	if c.startupCtx != nil && c.startupCtx.Err() != nil {
		return c.startupCtx.Err()
	}
	hideCanvas(cmd)
	in, e := cmd.StdinPipe()
	if e != nil {
		return e
	}
	out, e := cmd.StdoutPipe()
	if e != nil {
		return e
	}
	if e = cmd.Start(); e != nil {
		return e
	}
	var once sync.Once
	stop := func() { once.Do(func() { in.Close(); cmd.Process.Kill(); cmd.Wait() }) }
	c.close = stop
	enc := json.NewEncoder(in)
	c.respond = enc.Encode
	scan := bufio.NewScanner(out)
	scan.Buffer(nil, 32<<20)
	seq := 0
	// The isolated cold-start scanner hands off a fully initialized connection
	// between commands. All subsequent events go to the live draft registry.
	owner := c
	c.adopt = func(next *canvasClient) { owner = next }
	c.call = func(method string, params object) (object, error) {
		seq++
		timeout := 8 * time.Second
		if !owner.listDeadline.IsZero() && time.Until(owner.listDeadline) < timeout {
			timeout = time.Until(owner.listDeadline)
		}
		if owner.startupCtx != nil {
			release := context.AfterFunc(owner.startupCtx, stop)
			defer release()
		}
		deadline := time.AfterFunc(timeout, stop)
		defer deadline.Stop()
		if err := enc.Encode(object{"method": method, "params": params, "id": seq}); err != nil {
			return nil, err
		}
		for scan.Scan() {
			var v object
			if json.Unmarshal(scan.Bytes(), &v) != nil {
				continue
			}
			if v["method"] != nil {
				owner.event(v)
				continue
			}
			if v["id"] != float64(seq) {
				continue
			}
			if v["error"] != nil {
				return nil, errors.New(cs(co(v["error"])["message"]))
			}
			result, ok := v["result"].(object)
			if !ok {
				return nil, io.ErrUnexpectedEOF
			}
			return result, nil
		}
		return nil, io.EOF
	}
	_, e = c.call("initialize", object{"clientInfo": object{"name": "sharkode", "version": "1.0.0"}, "capabilities": object{"experimentalApi": true}})
	if e == nil {
		e = enc.Encode(object{"method": "initialized"})
	}
	if e != nil {
		c.disconnect()
	}
	return e
}
func canvasListParams(cursor string) object {
	// Allow the official store to repair missing index entries on the first page.
	params := object{
		"limit": 50, "sortKey": "updated_at", "modelProviders": []string{},
		"sourceKinds":        []string{"cli", "vscode", "appServer", "exec", "unknown"},
		"currentAccountOnly": true, "useStateDbOnly": cursor != "",
	}
	if cursor != "" {
		params["cursor"] = cursor
	}
	return params
}

func canvasUserThread(row object) bool {
	return cs(row["source"]) != "unknown" || (cs(row["threadSource"]) == "user" && cs(row["parentThreadId"]) == "" && cs(row["agentNickname"]) == "" && cs(row["agentRole"]) == "")
}

func canvasRoom(row object) object {
	title := cs(row["name"])
	preview := cs(row["preview"])
	if title == "" {
		title = short(preview, 40)
	}
	if title == "" {
		title = "新对话"
	}
	phase := "idle"
	if cs(co(row["status"])["type"]) == "active" {
		phase = "running"
	}
	stamp, _ := row["updatedAt"].(float64)
	return object{"id": row["id"], "title": short(title, 100), "preview": short(preview, 160), "updated": int(stamp), "phase": phase, "owned": false, "provider": "Codex"}
}
func canvasLines(row object, q canvasRequest) ([]object, bool) {
	lines := []object{}
	more := false
	size := 0
	for _, turn := range ca(row["turns"]) {
		for _, raw := range ca(co(turn)["items"]) {
			item := co(raw)
			id := cs(item["id"])
			if id == "" {
				continue
			}
			if id == q.Before {
				return lines, more
			}
			role, text := "assistant", ""
			switch item["type"] {
			case "userMessage":
				role = "user"
				for _, part := range ca(item["content"]) {
					if co(part)["type"] == "text" {
						text += cs(co(part)["text"])
					}
				}
			case "agentMessage":
				if !q.Timeline || q.SearchText != "" {
					text = cs(item["text"])
				}
			}
			if text == "" {
				continue
			}
			if q.Timeline {
				text = timelineExcerpt(role, text, q.SearchText)
				if text == "" {
					continue
				}
			}
			if len(text) > 92000 {
				text = short(text, 22000) + "…"
			}
			size += len(text)
			lines = append(lines, object{"id": id, "role": role, "text": text})
			for len(lines) > 80 || size > 96000 {
				size -= len(cs(lines[0]["text"]))
				lines = lines[1:]
				more = true
			}
		}
	}
	return lines, more
}
func (c *canvasClient) ensureEpoch(epoch string) {
	if c.epoch != epoch {
		c.disconnect()
		c.folders = nil
		c.efforts = nil
		c.epoch = epoch
		for _, j := range c.acpJobs {
			j.cancel()
		}
		c.acpJobs = nil
		c.acpRooms = nil
		c.stopListing()
		c.acpProviders = nil
		c.acpNoList = nil
		c.acpCreated = nil
		for _, s := range c.unsent {
			s.cancel()
		}
		c.unsent = nil
		c.acpFolders = nil
		c.acpHistory = nil
		c.claudeRooms = nil
		c.codexLocal = codexLocalState{}
		c.sources = nil
		c.editors = nil
		c.watchCursor = ""
		c.watchRetry = time.Time{}
		c.watches = map[string]string{}
		c.catalog = map[string]object{}
		c.receipts = map[string]string{}
		c.submissions = nil
		c.order = nil
		c.cursors = map[string]bool{}
	}
}

// Resolve opaque subscriptions after a host restart without restoring draft ownership
// or granting access through the user-facing catalog. Read at most one page per poll.
func (c *canvasClient) resolveWatch(key string) string {
	if id := c.watches[key]; id != "" {
		return id
	}
	for id := range c.catalog {
		if canvasKey(id) == key {
			c.watches[key] = id
			return id
		}
	}
	if time.Now().Before(c.watchRetry) {
		return ""
	}
	c.watchRetry = time.Now().Add(2 * time.Second)
	result, err := c.call("thread/list", canvasListParams(c.watchCursor))
	if err != nil {
		c.watchCursor = ""
		c.watchRetry = time.Now().Add(30 * time.Second)
		c.disconnect()
		return ""
	}
	for _, v := range ca(result["data"]) {
		row := co(v)
		id := cs(row["id"])
		if canvasThreadID.MatchString(id) && canvasUserThread(row) {
			c.watches[canvasKey(id)] = id
		}
	}
	next := cs(result["nextCursor"])
	if next == "" || next == c.watchCursor {
		next = ""
		c.watchRetry = time.Now().Add(time.Minute)
	}
	c.watchCursor = next
	return c.watches[key]
}

func (h *host) canvasRPC(ctx context.Context, raw []byte, measure func(string, string) error) object {
	var wrapper struct {
		Q canvasRequest `json:"_0"`
	}
	if json.Unmarshal(raw, &wrapper) != nil {
		return reject("会话请求无效。")
	}
	q := wrapper.Q
	q.SearchText = strings.TrimSpace(q.SearchText)
	if q.Timeline && (q.Op != "read" || len(q.SearchText) > 512) {
		return reject("请检查时间线请求或缩短搜索词。")
	}
	c := &h.canvas
	c.mu.Lock()
	// Release the global RPC lock while awaiting a change. The usual checks
	// below revalidate the host epoch, permissions and room after wake-up.
	if q.Op == "read" && q.EventCursor != "" && q.Before == "" && !q.Timeline && q.ChatOptions == "" && strings.EqualFold(q.Session, c.epoch) {
		if j := c.acpJobs[q.Thread]; j != nil && h.acpAllowed(c.epoch) {
			if wake := j.subscribe(q.EventCursor); wake != nil {
				c.mu.Unlock()
				select {
				case <-ctx.Done():
				case <-wake:
				case <-time.After(650 * time.Millisecond):
				}
				c.mu.Lock()
			}
		}
	}
	defer c.mu.Unlock()
	h.Lock()
	epoch := h.instance
	paused := h.paused
	topics := h.topics
	h.Unlock()
	if !sharingPreference("canvas-allowed") {
		return reject("请在电脑的连接与隐私中允许 Canvas。")
	}
	if paused || ctx.Err() != nil || q.Op != "list" && !strings.EqualFold(epoch, q.Session) {
		return reject("共享已变化，请重新打开对话。")
	}
	c.ensureEpoch(epoch)
	page := object{"project": "", "threads": []object{}, "lines": []object{}, "more": false}
	sharedACP := strings.HasPrefix(q.Thread, "acp/")
	sharedClaude := false
	cherry := strings.HasPrefix(q.Thread, "cherry/")
	topic := strings.HasPrefix(q.Thread, "topic/")
	editor := strings.HasPrefix(q.Thread, "editor/")
	history := false
	extra := false
	reply := func() object {
		if sharedACP && !sharingPreference(canvasACP) {
			return reject("ACP 共享已关闭。")
		}
		if sharedClaude && !sharingPreference(canvasClaude) {
			return reject("Claude Code 共享已关闭。")
		}
		if cherry && !sharingPreference(canvasCherry) {
			return reject("Cherry Studio 历史共享已关闭。")
		}
		if editor && !sharingPreference(canvasEditors) {
			return reject("编辑器共享已关闭。")
		}
		if history && !sharingPreference(canvasHistory) {
			return reject("Antigravity 历史共享已关闭。")
		}
		if extra && !sharingPreference(canvasExtra) {
			return reject("共享已关闭，请刷新列表。")
		}
		h.Lock()
		defer h.Unlock()
		if topic && h.topics != topics {
			return reject("话题已变化，请刷新。")
		}
		if h.paused || h.instance != epoch || !sharingPreference("canvas-allowed") {
			return reject("共享已结束。")
		}
		state := h.state(nil)
		co(co(state["state"])["_0"])["agentPage"] = page
		return state
	}
	if q.Op == "send" && !c.bindSubmission(q) {
		return reject("发送标识无效或已用于其他消息，请重新发送。")
	}
	if q.Op == "send" {
		id := strings.ToLower(q.ID)
		defer func() {
			if c.epoch == epoch && c.receipts[q.Thread+"/"+id] == "" {
				delete(c.submissions, id)
			}
		}()
	}
	if topic {
		if topics == nil || q.Op != "read" || q.ChatOptions != "" || len(q.FileIDs)+len(q.MacIDs) > 0 {
			return reject("话题未共享或仅供查看。")
		}
		rows := topics.threads[q.Thread]
		if len(rows) == 0 {
			return reject("请重新打开话题。")
		}
		if q.Before != "" {
			found := false
			for _, line := range rows {
				if line.ID == q.Before {
					found = true
					break
				}
			}
			if !found {
				return reject("话题已更新，请刷新后再加载历史。")
			}
		}
		for _, row := range topics.rows {
			if cs(row["id"]) == q.Thread {
				page["thread"] = row
				break
			}
		}
		page["note"] = "普通助手快照 · 在电脑上重新导入可刷新。"
		if topics.partial[q.Thread] {
			page["note"] = "普通助手快照 · 仅显示部分消息，完整记录请在电脑查看。"
		}
		if q.Timeline {
			if msg := localTimeline(rows, q, page); msg != "" {
				return reject(msg)
			}
		} else {
			fillLocalPage(rows, q, page)
		}
		return reply()
	}
	if editor || cherry {
		if msg := c.readEditor(q, page); msg != "" {
			return reject(msg)
		}
		return reply()
	}
	history = strings.HasPrefix(q.Thread, "history/")
	if history || strings.HasPrefix(q.Thread, "live/") || strings.HasPrefix(q.Thread, "summary/") {
		extra = true
		if strings.HasPrefix(q.Thread, "live/") && (q.Op == "send" || q.Op == "receipt") {
			if msg := h.chatWindowRPC(ctx, q, page, measure); msg != "" {
				return reject(msg)
			}
			return reply()
		}
		if history && (q.Op == "send" || q.Op == "receipt") {
			if msg := h.gravitySend(ctx, q, page, measure); msg != "" {
				return reject(msg)
			}
			return reply()
		}
		if msg := c.readExtra(ctx, h.desktop, q, page); msg != "" {
			return reject(msg)
		}
		return reply()
	}
	if strings.HasPrefix(q.Thread, codexLocalPrefix) {
		extra = true
		if problem := h.codexLocalRPC(ctx, q, page); problem != "" {
			return reject(problem)
		}
		return reply()
	}
	key := q.Thread + "/" + strings.ToLower(q.ID)
	if q.Op == "receipt" || q.Op == "send" && c.receipts[key] != "" {
		r := c.receipts[key]
		if r == "" {
			r = "unknown"
		}
		page["receipt"] = r
		return reply()
	}
	if q.Op == "create" && q.Provider != "" && q.Provider != "Codex" {
		if q.Thread != "" || q.ChatOptions != "" || q.ModelID != "" || q.Effort != "" || len(q.FileIDs)+len(q.MacIDs) > 0 {
			return reject("请选择已有项目新建文字会话。")
		}
		sharedACP = true
		if msg := h.createACP(ctx, q, page); msg != "" {
			return reject(msg)
		}
		return reply()
	}
	if sharedACP {
		if !sharingPreference(canvasACP) {
			c.acpHistory = nil
			return reject("ACP 共享已关闭。")
		}
		if msg := h.acpRPC(ctx, q, key, page, measure); msg != "" {
			return reject(msg)
		}
		if page["_gravityLocal"] == true {
			delete(page, "_gravityLocal")
			history, extra = true, true
		}
		return reply()
	}
	if strings.HasPrefix(q.Thread, "claude/") {
		sharedClaude = true
		if problem := h.claudeRPC(ctx, q, key, page, measure); problem != "" {
			return reject(problem)
		}
		return reply()
	}
	if q.Op != "create" && q.Op != "list" && c.catalog[q.Thread] == nil {
		return reject("请刷新会话列表。")
	}
	if q.Op == "follow" {
		if c.watches == nil {
			c.watches = map[string]string{}
		}
		k := canvasKey(q.Thread)
		if q.Text == "on" {
			c.watches[k] = q.Thread
		} else {
			delete(c.watches, k)
		}
		return reply()
	}
	if q.Op != "create" && q.Op != "answer" && q.Op != "interrupt" && q.Op != "list" && q.Op != "read" && q.Op != "send" {
		return reject("此操作暂需在电脑完成。")
	}
	if q.ChatOptions == "browse" || len(q.FileIDs)+len(q.MacIDs) > 0 || (q.ModelID != "" || q.Effort != "") && c.drafts[q.Thread] == nil {
		return reject("当前会话仅支持跟随电脑发送文字。")
	}
	if q.Op == "list" && strings.HasPrefix(q.Cursor, "acp-page/") {
		b := c.pendingACP
		if b == nil || b.reading || b.token != q.Cursor || b.done != nil && !sharingPreference(canvasACP) {
			return reject("请刷新会话列表。")
		}
		b.reading = true
		var part *acpListing
		var local *localCatalog
		var timeout bool
		updates, done := b.updates, b.done
		if b.acpFinished {
			updates = nil
			done = nil
		}
		c.mu.Unlock()
		select {
		case <-ctx.Done():
		case part = <-updates:
		case <-done:
		case local = <-b.local:
		case <-b.localDeadline:
			timeout = true
		}
		c.mu.Lock()
		b.reading = false
		if ctx.Err() != nil || c.pendingACP != b || c.epoch != epoch || b.done != nil && !sharingPreference(canvasACP) {
			return reject("共享已变化，请刷新。")
		}
		sharedACP = b.done != nil
		rows := []object{}
		select {
		case <-done:
			part = b
			b.acpFinished = true
		default:
		}
		if part != nil {
			rows = append(rows, c.takeListing(b, part, page)...)
		}
		for b.remaining > 0 {
			if local == nil {
				select {
				case local = <-b.local:
				default:
				}
			}
			if local == nil {
				if timeout {
					hints, _ := page["detected"].([]string)
					page["detected"] = append(hints, "部分本地来源读取超时，请刷新重试")
					b.remaining = 0
				}
				break
			}
			b.remaining--
			available := c.applyLocalCatalog(b, local, page)
			if len(available) > 0 {
				switch local.permission {
				case canvasExtra:
					extra = true
					history = history || local.history
				case canvasHistory:
					extra = true
					history = true
				case canvasClaude:
					sharedClaude = true
				case canvasEditors:
					editor = true
				case canvasCherry:
					cherry = true
				}
				rows = append(rows, available...)
			}
			local = nil
		}
		if b.remaining == 0 {
			b.local = nil
			b.localDeadline = nil
		}
		page["threads"] = rows
		c.canvasChoices(page, b.codex, sharedACP && b.published != nil)
		if b.acpFinished && b.remaining == 0 {
			c.stopListing()
			if b.next != "" {
				page["cursor"] = b.next
				page["more"] = true
			}
		} else {
			b.token = "acp-page/" + uuid()
			page["cursor"] = b.token
			page["more"] = true
		}
		return reply()
	}
	if q.Cursor != "" && !c.cursors[q.Cursor] {
		return reject("请刷新会话列表。")
	}
	var batch *acpListing
	finishACP := func(rows []object) []object {
		if batch == nil {
			return rows
		}
		if q.ProgressiveList {
			if batch.remaining > 0 {
				c.pendingACP = batch
				return rows
			}
			select {
			case <-batch.done:
			default:
				c.pendingACP = batch
				return rows
			}
		} else {
			<-batch.done
		}
		return append(rows, c.applyListing(batch, page)...)
	}
	if q.Op == "list" && q.Cursor == "" {
		c.stopListing()
	}
	var summaries []object
	if q.Op == "list" && q.Cursor == "" && q.ChatOptions == "includeWindows" {
		if sharingPreference(canvasACP) {
			sharedACP = true
			batch = c.beginListing(ctx, q.ProgressiveList)
		}
		if topics != nil {
			topic = true
		}
		if q.ProgressiveList {
			reader := c.discoverWindows(h.desktop, page)
			extra = reader != nil
			c.editors = nil
			batch = c.startLocalCatalogs(ctx, batch, reader)
		} else {
			summaries = c.discoverExtra(h.desktop, page)
			extra = len(c.sources) > 0
			c.editors = nil
			if sharingPreference(canvasEditors) {
				summaries = append(summaries, c.discoverEditors(ctx, page)...)
				editor = len(c.editors) > 0
			}
			if sharingPreference(canvasCherry) {
				if root := editorRoot(); root != nil {
					records := c.databaseSessions(root, true)
					root.Close()
					cherry = len(records) > 0
					summaries = append(summaries, records...)
					if !cherry {
						hints, _ := page["detected"].([]string)
						page["detected"] = append(hints, "Cherry Studio · 未发现兼容的本地 Agent 会话")
					}
				}
			}
			for _, s := range c.sources {
				if s.history.path != "" {
					history = true
					break
				}
			}

			if sharingPreference(canvasClaude) {
				sharedClaude = true
				summaries = append(c.discoverClaude(), summaries...)
			}
		}
		if topic {
			summaries = append(summaries, topics.rows...)
		}
		if q.ProgressiveList && batch != nil && c.call == nil {
			c.pendingACP = batch
			page["threads"] = append([]object{}, summaries...)
			page["cursor"] = batch.token
			page["more"] = true
			c.canvasChoices(page, false, false)
			return reply()
		}
		// Bound cold proxy, CLI fallback and list together, below the mobile RPC timeout.
		if sharedACP || (batch != nil || extra || editor || cherry || topic || sharedClaude) && c.call == nil {
			c.listDeadline = time.Now().Add(8 * time.Second)
			defer func() { c.listDeadline = time.Time{} }()
		}
	}
	noCodex := func() object {
		if q.Op != "list" || q.Cursor != "" || q.ChatOptions != "includeWindows" {
			return reject("请在电脑启动新版 Codex 共享服务，并确认已安装 Codex CLI。")
		}
		summaries = finishACP(summaries)
		if !q.ProgressiveList {
			summaries = append(summaries, c.discoverCodexLocal(nil)...)
		}
		hints, _ := page["detected"].([]string)
		page["detected"] = append(hints, "Codex · 暂不可用，请检查桌面服务和 CLI")
		c.canvasChoices(page, false, sharedACP && c.pendingACP == nil)
		if c.pendingACP != nil {
			page["cursor"] = c.pendingACP.token
			page["more"] = true
		}
		page["threads"] = summaries
		if summaries == nil {
			page["threads"] = []object{}
		}
		return reply()
	}
	if c.connect() != nil {
		return noCodex()
	}
	c.expire()
	d := c.drafts[q.Thread]
	switch q.Op {
	case "create":
		if msg := c.create(q, page); msg != "" {
			return reject(msg)
		}
	case "answer", "interrupt":
		if d == nil || d.turn == "" {
			return reject("此任务已结束。")
		}
		if q.Op == "answer" {
			if !c.answer(d, q) {
				return reject("确认已过期或回答不完整。")
			}
		} else {
			if q.Prompt != d.turn {
				return reject("任务已变化。")
			}
			if _, e := c.call("turn/interrupt", object{"threadId": q.Thread, "turnId": d.turn}); e != nil {
				return reject("暂时无法停止任务。")
			}
		}
		page["receipt"] = "accepted"

	case "list":
		params := canvasListParams(q.Cursor)
		result, e := c.call("thread/list", params)
		if e != nil {
			c.disconnect()
			return noCodex()
		}
		rooms := append([]object{}, finishACP(summaries)...)
		rooms = append(rooms, c.registerCodexRows(result)...)
		if q.Cursor == "" && q.ChatOptions == "includeWindows" && !q.ProgressiveList {
			rooms = append(rooms, c.discoverCodexLocal(c.onlineCodexIDs())...)
		}
		page["threads"] = rooms
		c.canvasChoices(page, true, sharedACP && c.pendingACP == nil)
		if cursor := cs(result["nextCursor"]); cursor != "" {
			c.cursors[cursor] = true
			page["cursor"] = cursor
			page["more"] = true
		}
		if q.Cursor == "" && c.pendingACP != nil {
			c.pendingACP.codex = true
			c.pendingACP.next = cs(page["cursor"])
			page["cursor"] = c.pendingACP.token
			page["more"] = true
		}
	case "read":
		if d != nil && q.ChatOptions == "models" {
			if msg := c.models(page); msg != "" {
				return reject(msg)
			}
			return reply()
		}
		if d != nil && !d.sent {
			page["thread"] = c.catalog[q.Thread]
			if q.Timeline {
				page["cursor"] = timelineCursor(q)
			}
			return reply()
		}
		r, e := c.call("thread/read", object{"threadId": q.Thread, "includeTurns": true})
		row := co(r["thread"])
		if e != nil || cs(row["id"]) != q.Thread {
			c.disconnect()
			return reject("会话暂时不可用，请刷新列表。")
		}
		room := canvasRoom(row)
		room["canSearch"] = true
		lines, more := canvasLines(row, q)
		if q.Timeline {
			slices.Reverse(lines)
			page["cursor"] = timelineCursor(q)
		}
		if len(lines) > 0 && q.Before == "" && !q.Timeline {
			room["preview"] = short(cs(lines[len(lines)-1]["text"]), 160)
		}
		if d != nil {
			room["owned"] = true
			if d.turn != "" {
				room["turn"] = d.turn
				room["phase"] = "running"
			}
			if len(d.questions) > 0 {
				page["question"] = d.questions[0].card
			}
		}
		page["thread"] = room
		page["lines"] = lines
		page["more"] = more
	case "send":
		if len(q.ID) != 36 || strings.TrimSpace(q.Text) == "" || len(q.Text) > 64000 {
			return reject("请检查消息内容或长度。")
		}
		// A late steer must never become a new turn or a desktop queue entry.
		// Duplicate submissions have already returned their original receipt.
		var currentTurn string
		if d != nil {
			currentTurn = d.turn
		}
		if q.Prompt != currentTurn {
			c.rememberCanvasReceipt(key, "rejected")
			return reject("任务已结束或切换，草稿已保留，请刷新后再发送。")
		}
		h.Lock()
		valid := !h.paused && h.instance == epoch
		h.Unlock()
		if !valid || !sharingPreference("canvas-allowed") || ctx.Err() != nil {
			return reject("共享已结束。")
		}
		finish, problem := c.reserveCanvas(key, measure)
		if problem != "" {
			return reject(problem)
		}
		defer finish()
		h.Lock()
		valid = !h.paused && h.instance == epoch
		h.Unlock()
		if !valid || ctx.Err() != nil || !sharingPreference("canvas-allowed") {
			return reject("共享已结束。")
		}
		c.rememberCanvasReceipt(key, "unknown")
		if d != nil {
			if len(d.questions) > 0 {
				return reject("请先处理待确认的操作。")
			}
			input := object{"threadId": q.Thread, "clientUserMessageId": q.ID, "input": []object{{"type": "text", "text": q.Text, "text_elements": []string{}}}}
			method := "turn/start"
			if d.turn != "" {
				method = "turn/steer"
				input["expectedTurnId"] = d.turn
			} else if q.ModelID != "" {
				levels, ok := c.efforts[q.ModelID]
				if !ok || q.Effort != "" && !slices.Contains(levels, q.Effort) {
					return reject("请选择可用的模型和思考等级。")
				}
				input["model"] = q.ModelID
				if q.Effort != "" {
					input["effort"] = q.Effort
				}
			}
			data, e := c.call(method, input)
			if e != nil {
				return reject("未确认发送，请先检查电脑上的 Codex 登录状态。")
			}
			if method == "turn/start" {
				d.failed = false
				d.turn = cs(co(data["turn"])["id"])
				if d.turn == "" {
					return reject("未核实发送结果。")
				}
			}
			if method == "turn/steer" && cs(data["turnId"]) != "" && cs(data["turnId"]) != d.turn {
				return reject("任务已变化，请核对电脑，草稿已保留。")
			}
			d.sent = true
			c.receipts[key] = "accepted"
			page["receipt"] = "accepted"
			return reply()
		}
		if c.catalog[q.Thread]["owned"] == true {
			return reject("此会话已断开，请刷新列表。")
		}
		r, e := c.call("thread/queue/add", object{"threadId": q.Thread, "clientUserMessageId": q.ID, "input": []object{{"type": "text", "text": q.Text, "text_elements": []string{}}}})
		if e != nil && (strings.Contains(e.Error(), "unknown variant `thread/queue/add`") || strings.HasPrefix(strings.ToLower(e.Error()), "thread "+strings.ToLower(q.Thread)+" already has an active writer")) {
			c.receipts[key] = "rejected"
			h.Lock()
			valid = !h.paused && h.instance == epoch
			h.Unlock()
			if !valid || ctx.Err() != nil || !sharingPreference("canvas-allowed") || q.Prompt != "" || !canvasThreadID.MatchString(q.Thread) || c.catalog[q.Thread]["phase"] == "running" {
				return reject("会话暂时无法接收消息，草稿已保留。")
			}
			snapshot := func() ([]object, bool) {
				result, err := c.call("thread/read", object{"threadId": q.Thread, "includeTurns": true})
				row := co(result["thread"])
				if err != nil || cs(row["id"]) != q.Thread || row["turns"] == nil {
					return nil, false
				}
				data, _ := canvasLines(row, canvasRequest{})
				return data, cs(co(row["status"])["type"]) == "idle"
			}
			before, idle := snapshot()
			h.Lock()
			valid = !h.paused && h.instance == epoch
			h.Unlock()
			if !valid || !idle || ctx.Err() != nil || !sharingPreference("canvas-allowed") {
				return reject("无法确认原会话空闲，草稿已保留。")
			}
			seen := map[string]bool{}
			for _, line := range before {
				seen[cs(line["id"])] = true
			}
			deliver := c.deliver
			if deliver == nil {
				deliver = canvasDesktopSend
			}
			c.receipts[key] = "unknown"
			switch deliver(ctx, q.Thread, q.Text) {
			case "accepted":
				for _, delay := range []time.Duration{100, 300, 650} {
					select {
					case <-ctx.Done():
						return reject("请检查电脑会话，暂未收到回执。")
					case <-time.After(delay * time.Millisecond):
					}
					after, _ := snapshot()
					for _, line := range after {
						if !seen[cs(line["id"])] && line["role"] == "user" && line["text"] == q.Text {
							c.receipts[key] = "accepted"
							page["receipt"] = "accepted"
							return reply()
						}
					}
				}
				return reject("已操作电脑发送按钮，请核对原会话，避免重复发送。")
			case "rejected":
				c.receipts[key] = "rejected"
				return reject("请在电脑上打开对应的 Codex 会话，或更新 Codex 后重试。")
			default:
				return reject("未核实发送结果，请先检查电脑上的输入框和原会话。")
			}
		}
		item := co(r["queuedSubmission"])
		if e != nil || cs(item["clientUserMessageId"]) != q.ID || cs(item["id"]) == "" {
			c.disconnect()
			return reject("未核实发送结果，请先查看原会话，避免重复发送。")
		}
		c.receipts[key] = "accepted"
		page["receipt"] = "accepted"
		page["waitingForDesktop"] = true
	}
	return reply()
}
func (c *canvasClient) expire() {
	c.serial++
	ticket := c.serial
	if c.timer != nil {
		c.timer.Stop()
	}
	delay := time.Minute
	if len(c.drafts) > 0 {
		delay = 15 * time.Minute
	}
	c.timer = time.AfterFunc(delay, func() {
		c.mu.Lock()
		defer c.mu.Unlock()
		if ticket == c.serial {
			c.disconnect()
		}
	})
}

type canvasWatcher struct {
	watchReader
	h *host
}

func (w canvasWatcher) watchSource(id, key string) string {
	if id == "chat/"+key {
		return "Codex"
	}
	return w.watchReader.watchSource(id, key)
}
func (w canvasWatcher) watchState(ctx context.Context, id, key string) string {
	if id != "chat/"+key {
		return w.watchReader.watchState(ctx, id, key)
	}
	c := &w.h.canvas
	if !c.mu.TryLock() {
		return ""
	}
	defer c.mu.Unlock()
	w.h.Lock()
	epoch, paused := w.h.instance, w.h.paused
	w.h.Unlock()
	if paused || epoch == "" || !sharingPreference("canvas-allowed") || ctx.Err() != nil {
		return ""
	}
	c.ensureEpoch(epoch)
	if c.connect() != nil {
		return ""
	}
	c.expire()
	tid := c.resolveWatch(key)
	if tid == "" || ctx.Err() != nil {
		return ""
	}
	result, e := c.call("thread/read", object{"threadId": tid, "includeTurns": false})
	if e != nil {
		c.disconnect()
		return ""
	}
	thread := co(result["thread"])
	if cs(thread["id"]) != tid {
		return ""
	}
	w.h.Lock()
	valid := !w.h.paused && w.h.instance == epoch
	w.h.Unlock()
	if !valid || ctx.Err() != nil || !sharingPreference("canvas-allowed") {
		return ""
	}
	return canvasWatchPhase(thread, c.drafts[tid])
}
func canvasWatchPhase(thread object, d *canvasDraft) string {
	if d != nil && len(d.questions) > 0 {
		if d.questions[0].card["input"] == true {
			return "input_required"
		}
		return "approval"
	}
	status := co(thread["status"])
	for _, flag := range ca(status["activeFlags"]) {
		switch flag {
		case "waitingOnApproval":
			return "approval"
		case "waitingOnUserInput":
			return "input_required"
		}
	}
	switch status["type"] {
	case "active":
		return "running"
	case "idle":
		if d != nil && d.failed {
			return "failed"
		}
		if d != nil && d.turn != "" {
			return "running"
		}
		return "idle"
	case "systemError":
		return "failed"
	}
	return ""
}

func (c *canvasClient) reserveCanvas(key string, measure func(string, string) error) (func(), string) {
	finish, problem := reserveCanvasAction(measure)
	if problem != "" {
		c.rememberCanvasReceipt(key, "rejected")
		return nil, problem
	}
	return func() { finish(c.receipts[key] == "accepted") }, ""
}

func reserveCanvasAction(measure func(string, string) error) (func(bool), string) {
	action := uuid()
	if e := measure(action, "reserve"); e != nil {
		if e == accountStatusError(402) {
			return nil, "Core 和 Canvas 共用的发送次数已用完，请在设置中查看会员与次数。"
		}
		if e != accountStatusError(403) {
			_ = measure(action, "release")
		}
		return nil, "暂时无法核实发送次数，消息未发送。"
	}
	return func(accepted bool) {
		phase := "release"
		if accepted {
			phase = "commit"
		}
		if measure(action, phase) != nil {
			_ = measure(action, phase)
		}
	}, ""
}

// Called under the Canvas lock. Never retain message bodies in the retry index.
func (c *canvasClient) bindSubmission(q canvasRequest) bool {
	if len(q.ID) != 36 {
		return false
	}
	id := strings.ToLower(q.ID)
	q.Session = ""
	q.ID = id
	raw, _ := json.Marshal(q)
	digest := sha256.Sum256(raw)
	if old, ok := c.submissions[id]; ok {
		return old == digest
	}
	if c.submissions == nil {
		c.submissions = make(map[string][32]byte)
	}
	c.submissions[id] = digest
	return true
}
