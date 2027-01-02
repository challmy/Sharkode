package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Local Codex transcripts follow the same local-history consent switches as the
// read-only Antigravity/CLI history. Both are default-off and PC-controlled.
const (
	codexLocalPrefix               = "codex-local/"
	codexLocalMaxRooms             = 32
	codexLocalMaxArchived          = 8
	codexLocalMaxCandidates        = 4000
	codexLocalMaxArchiveCandidates = 400
	codexLocalMaxHeaders           = 2000
	codexLocalListTail             = 128 << 10
	codexLocalReadTail             = 8 << 20
	codexLocalCacheTTL             = 4 * time.Second
)

type codexLocalRoom struct {
	rel, native string
	thread      object
	lines       []canvasLocalLine
	stamp       string
}

type codexLocalState struct {
	rooms  map[string]codexLocalRoom
	cached []codexLocalRoom
	at     time.Time
}

var codexContextBlockRe = []*regexp.Regexp{
	regexp.MustCompile(`(?s)<environment_context\b[^>]*>.*?</environment_context>`),
	regexp.MustCompile(`(?s)<user_instructions\b[^>]*>.*?</user_instructions>`),
	regexp.MustCompile(`(?s)<skills_instructions\b[^>]*>.*?</skills_instructions>`),
	regexp.MustCompile(`(?s)<permissions_instructions\b[^>]*>.*?</permissions_instructions>`),
	regexp.MustCompile(`(?s)<model_instructions\b[^>]*>.*?</model_instructions>`),
	regexp.MustCompile(`(?s)<developer_instructions\b[^>]*>.*?</developer_instructions>`),
	regexp.MustCompile(`(?s)<command_sessions\b[^>]*>.*?</command_sessions>`),
	regexp.MustCompile(`(?s)<app-context\b[^>]*>.*?</app-context>`),
}

func codexLocalRoot() string {
	dir := os.Getenv("CODEX_HOME")
	if dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		dir = filepath.Join(home, ".codex")
	}
	if !localClaudePath(dir) {
		return ""
	}
	return dir
}

func (c *canvasClient) discoverCodexLocal(online map[string]bool) []object {
	state := &c.codexLocal
	if !sharingPreference("canvas-allowed") || !sharingPreference(canvasExtra) || !sharingPreference(canvasHistory) {
		state.cached, state.rooms, state.at = nil, nil, time.Time{}
		return nil
	}
	if state.rooms == nil || time.Since(state.at) > codexLocalCacheTTL {
		state.rooms = map[string]codexLocalRoom{}
		state.cached = scanCodexLocalRooms()
		state.at = time.Now()
		for _, r := range state.cached {
			state.rooms[cs(r.thread["id"])] = r
		}
	}
	out := make([]object, 0, len(state.cached))
	for _, r := range state.cached {
		if online != nil && online[r.native] {
			continue
		}
		out = append(out, r.thread)
	}
	return out
}

func (h *host) codexLocalRPC(ctx context.Context, q canvasRequest, page object) string {
	if !sharingPreference("canvas-allowed") || !sharingPreference(canvasExtra) || !sharingPreference(canvasHistory) {
		return "Codex 本机历史共享已关闭，请在电脑「连接与隐私 → Sharkode Canvas」开启「共享其他 AI 窗口与摘要」与「Antigravity → 共享对话正文」。"
	}
	if q.Op != "read" || q.ChatOptions != "" || len(q.FileIDs)+len(q.MacIDs) > 0 || ctx.Err() != nil {
		return "本机 Codex 历史仅支持只读查看，续聊请在在线 Codex 会话中操作。"
	}
	c := &h.canvas
	room, ok := c.codexLocal.rooms[q.Thread]
	if !ok {
		return "请刷新会话列表。"
	}
	rootDir := codexLocalRoot()
	if rootDir == "" {
		return "当前电脑无法读取本机目录。"
	}
	root, err := os.OpenRoot(rootDir)
	if err != nil {
		return "会话记录不可用，请刷新列表。"
	}
	defer root.Close()
	f := historyOpen(root, room.rel)
	if f == nil {
		return "会话记录不可用，请刷新列表。"
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil || st.Size() == 0 || ctx.Err() != nil {
		return "会话记录不可用，请刷新列表。"
	}
	stamp := strconv.FormatInt(st.Size(), 10) + "/" + strconv.FormatInt(st.ModTime().UnixNano(), 10)
	lines := room.lines
	if lines == nil || room.stamp != stamp {
		start := max(int64(0), st.Size()-codexLocalReadTail)
		data, e := io.ReadAll(io.NewSectionReader(f, start, st.Size()-start))
		if e != nil || ctx.Err() != nil {
			return "会话记录读取失败，请刷新列表。"
		}
		lines = codexRolloutLines(data, start)
		room.lines, room.stamp = lines, stamp
		c.codexLocal.rooms[q.Thread] = room
	}
	if len(lines) == 0 {
		return "没有可读取的会话文字，请刷新列表。"
	}
	if q.Before != "" {
		found := false
		for _, line := range lines {
			if line.ID == q.Before {
				found = true
				break
			}
		}
		if !found {
			return "历史记录已变化，请刷新。"
		}
	}
	page["thread"] = room.thread
	if q.Timeline {
		return localTimeline(lines, q, page)
	}
	fillLocalPage(lines, q, page)
	return ""
}

type codexCandidate struct {
	rel, sortKey string
	archived     bool
}

func codexDigits(s string, n int) bool {
	if len(s) != n {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// codexChildNames uses ReadDir(-1) (sorted by filename, no per-file Lstat).
func codexChildNames(root *os.Root, rel string, wantDir bool) []string {
	d, e := root.Open(rel)
	if e != nil {
		return nil
	}
	defer d.Close()
	entries, _ := d.ReadDir(-1)
	names := []string{}
	for _, entry := range entries {
		name := entry.Name()
		if entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		if wantDir {
			if entry.IsDir() {
				names = append(names, name)
			}
			continue
		}
		if !entry.IsDir() && strings.HasPrefix(name, "rollout-") && strings.HasSuffix(name, ".jsonl") {
			names = append(names, name)
		}
	}
	return names
}

// collectCodexCandidates walks newest YYYY/MM/DD folders backwards and orders
// active and archived candidates separately by rollout filename timestamp.
func collectCodexCandidates(root *os.Root, deadline time.Time) ([]codexCandidate, []codexCandidate) {
	active := []codexCandidate{}
	addDir := func(dirRel string) {
		if len(active) >= codexLocalMaxCandidates || time.Now().After(deadline) {
			return
		}
		names := codexChildNames(root, dirRel, false)
		for i := len(names) - 1; i >= 0 && len(active) < codexLocalMaxCandidates; i-- {
			active = append(active, codexCandidate{rel: filepath.Join(dirRel, names[i]), sortKey: names[i]})
		}
	}
	years := codexChildNames(root, "sessions", true)
	for yi := len(years) - 1; yi >= 0 && len(active) < codexLocalMaxCandidates && !time.Now().After(deadline); yi-- {
		if !codexDigits(years[yi], 4) {
			continue
		}
		yRel := filepath.Join("sessions", years[yi])
		months := codexChildNames(root, yRel, true)
		for mi := len(months) - 1; mi >= 0 && len(active) < codexLocalMaxCandidates && !time.Now().After(deadline); mi-- {
			if !codexDigits(months[mi], 2) {
				continue
			}
			mRel := filepath.Join(yRel, months[mi])
			days := codexChildNames(root, mRel, true)
			for di := len(days) - 1; di >= 0 && len(active) < codexLocalMaxCandidates && !time.Now().After(deadline); di-- {
				if !codexDigits(days[di], 2) {
					continue
				}
				addDir(filepath.Join(mRel, days[di]))
			}
		}
	}

	var archived []codexCandidate
	archNames := codexChildNames(root, "archived_sessions", false)
	for i := len(archNames) - 1; i >= 0 && len(archived) < codexLocalMaxArchiveCandidates && !time.Now().After(deadline); i-- {
		archived = append(archived, codexCandidate{rel: filepath.Join("archived_sessions", archNames[i]), sortKey: archNames[i], archived: true})
	}
	return active, archived
}

// openCodexRollout mirrors claudeRoom.load: Lstat every component to refuse
// symlink/junction traversal, then verify the opened handle is the same file.
func openCodexRollout(rootDir, rel string) (*os.File, os.FileInfo) {
	if !filepath.IsLocal(rel) || !filepath.IsAbs(rootDir) {
		return nil, nil
	}
	full := filepath.Join(rootDir, rel)
	cur := rootDir
	for _, part := range strings.Split(rel, string(filepath.Separator)) {
		cur = filepath.Join(cur, part)
		info, e := os.Lstat(cur)
		if e != nil || info.Mode()&os.ModeSymlink != 0 {
			return nil, nil
		}
		if cur != full && !info.IsDir() {
			return nil, nil
		}
	}
	fi, e := os.Lstat(full)
	if e != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 || fi.Size() < 32 {
		return nil, nil
	}
	f, e := os.Open(full)
	if e != nil {
		return nil, nil
	}
	actual, e := f.Stat()
	if e != nil || !os.SameFile(fi, actual) || !actual.Mode().IsRegular() {
		f.Close()
		return nil, nil
	}
	return f, actual
}

func readCodexMetaHead(f *os.File, size int64) ([]byte, bool) {
	headLen := min(size, 8<<10)
	head, e := io.ReadAll(io.NewSectionReader(f, 0, headLen))
	if e != nil {
		return nil, false
	}
	if bytes.IndexByte(head, '\n') < 0 && size > int64(len(head)) {
		moreLen := min(size, 64<<10)
		head, e = io.ReadAll(io.NewSectionReader(f, 0, moreLen))
		if e != nil {
			return nil, false
		}
	}
	if i := bytes.IndexByte(head, '\n'); i >= 0 {
		return head[:i], true
	}
	return head, true
}

type codexProbeResult struct {
	room codexLocalRoom
	ok   bool
}

// probeOneCodexCandidate reads only metadata for rejected subagent threads and
// the bounded tail window for candidate user threads.
func probeOneCodexCandidate(dir string, cand codexCandidate) codexProbeResult {
	f, st := openCodexRollout(dir, cand.rel)
	if f == nil || st == nil {
		return codexProbeResult{}
	}
	defer f.Close()
	metaLine, ok := readCodexMetaHead(f, st.Size())
	if !ok {
		return codexProbeResult{}
	}
	var meta struct {
		Type    string `json:"type"`
		Payload struct {
			ID             string          `json:"id"`
			Source         json.RawMessage `json:"source"`
			ThreadSource   string          `json:"thread_source"`
			ParentThreadID string          `json:"parent_thread_id"`
			AgentNickname  string          `json:"agent_nickname"`
			AgentRole      string          `json:"agent_role"`
			AgentPath      string          `json:"agent_path"`
		} `json:"payload"`
	}
	if json.Unmarshal(metaLine, &meta) != nil || meta.Type != "session_meta" || !canvasThreadID.MatchString(meta.Payload.ID) || !codexUserMeta(meta.Payload.ParentThreadID, meta.Payload.ThreadSource, meta.Payload.AgentNickname, meta.Payload.AgentRole, meta.Payload.AgentPath, meta.Payload.Source) {
		return codexProbeResult{}
	}
	native := strings.ToLower(meta.Payload.ID)
	start := max(int64(0), st.Size()-codexLocalListTail)
	tail, te := io.ReadAll(io.NewSectionReader(f, start, st.Size()-start))
	if te != nil {
		return codexProbeResult{}
	}
	rows := codexRolloutLines(tail, start)
	// A truncated preview can contain only tool output while earlier chat is still readable.
	if len(rows) == 0 && start == 0 {
		return codexProbeResult{}
	}
	title, preview := "Codex 会话", ""
	if len(rows) > 0 {
		preview = rows[len(rows)-1].Text
		title = preview
		for _, row := range rows {
			if row.Role == "user" {
				title = row.Text
				break
			}
		}
	}
	key := codexLocalPrefix + canvasKey("local-codex/"+native)
	thread := object{
		"id": key, "title": short(title, 80), "preview": short(preview, 160),
		"updated": int(st.ModTime().Unix()), "phase": "idle", "owned": false,
		"provider": "Codex", "desktopTextOnly": true,
		"access": "本机历史记录，仅支持只读", "canSearch": true,
	}
	return codexProbeResult{room: codexLocalRoom{rel: cand.rel, native: native, thread: thread}, ok: true}
}

// probeCodexCandidates runs a small bounded worker pool over candidates so
// per-file scanner latency overlaps, then merges results deterministically in
// original newest-first order with dedup and room caps.
func probeCodexCandidates(dir string, cands []codexCandidate, maxRooms int, deadline time.Time) []codexLocalRoom {
	n := min(len(cands), codexLocalMaxHeaders)
	results := make([]codexProbeResult, n)
	jobs := make(chan int, n)
	for i := 0; i < n; i++ {
		jobs <- i
	}
	close(jobs)
	var wg sync.WaitGroup
	workers := min(4, n)
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range jobs {
				if time.Now().After(deadline) {
					continue
				}
				results[i] = probeOneCodexCandidate(dir, cands[i])
			}
		}()
	}
	wg.Wait()

	found := make([]codexLocalRoom, 0, min(maxRooms, n))
	nativeSeen := map[string]bool{}
	for _, res := range results {
		if len(found) >= maxRooms {
			break
		}
		if !res.ok || nativeSeen[res.room.native] {
			continue
		}
		nativeSeen[res.room.native] = true
		found = append(found, res.room)
	}
	return found
}

func scanCodexLocalRooms() []codexLocalRoom {
	dir := codexLocalRoot()
	if dir == "" {
		return nil
	}
	root, e := os.OpenRoot(dir)
	if e != nil {
		return nil
	}
	defer root.Close()
	now := time.Now()
	activeCands, archCands := collectCodexCandidates(root, now.Add(700*time.Millisecond))
	activeFound := probeCodexCandidates(dir, activeCands, codexLocalMaxRooms, now.Add(700*time.Millisecond))
	// Archived candidates get an independent deadline so active subagent floods never starve them.
	archFound := probeCodexCandidates(dir, archCands, codexLocalMaxArchived, time.Now().Add(300*time.Millisecond))
	found := append(activeFound, archFound...)
	sort.SliceStable(found, func(i, j int) bool {
		ui, _ := found[i].thread["updated"].(int)
		uj, _ := found[j].thread["updated"].(int)
		return ui > uj
	})
	return found
}

func codexUserMeta(parent, threadSource, nickname, role, agentPath string, source json.RawMessage) bool {
	if parent != "" || nickname != "" || role != "" || agentPath != "" {
		return false
	}
	if threadSource != "" && threadSource != "user" {
		return false
	}
	s := bytes.TrimSpace(source)
	if len(s) > 0 && s[0] == '{' {
		var obj map[string]json.RawMessage
		if json.Unmarshal(s, &obj) != nil {
			return false
		}
		if _, ok := obj["subagent"]; ok {
			return false
		}
	}
	return true
}

type codexTextPart struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

func codexPartText(raw json.RawMessage, accept func(string) bool) string {
	if len(raw) == 0 {
		return ""
	}
	var single string
	if json.Unmarshal(raw, &single) == nil {
		return single
	}
	var parts []codexTextPart
	if json.Unmarshal(raw, &parts) != nil {
		return ""
	}
	var b strings.Builder
	for _, p := range parts {
		if accept(strings.ToLower(p.Type)) && p.Text != "" {
			b.WriteString(p.Text)
		}
	}
	return b.String()
}

func codexCleanUserBody(s string) string {
	for _, re := range codexContextBlockRe {
		s = re.ReplaceAllString(s, "")
	}
	return canvasCleanUserText(s)
}

// codexRolloutLines reads canonical item_completed messages when present, and
// falls back to response_item messages for older CLI rollouts. Tool calls,
// reasoning blocks, developer context and subagent traffic are never emitted.
func codexRolloutLines(data []byte, fileStartOffset int64) []canvasLocalLine {
	off := fileStartOffset
	if fileStartOffset > 0 {
		line, rest, found := bytes.Cut(data, []byte{'\n'})
		off += int64(len(line))
		if found {
			off++
		}
		data = rest
	}
	itemRows, respRows := []canvasLocalLine{}, []canvasLocalLine{}
	itemSeen, respSeen := map[string]int{}, map[string]int{}

	add := func(rows *[]canvasLocalLine, seen map[string]int, id, role, text string) {
		if text == "" {
			return
		}
		text = canvasRedact(text)
		row := canvasLocalLine{id, role, text}
		if n, ok := seen[id]; ok {
			(*rows)[n] = row
		} else {
			seen[id] = len(*rows)
			*rows = append(*rows, row)
		}
	}

	for len(data) > 0 {
		line, rest, found := bytes.Cut(data, []byte{'\n'})
		curOff := off
		if found {
			off += int64(len(line)) + 1
		}
		data = rest
		if len(line) == 0 || len(line) > 1<<20 {
			continue
		}
		var env struct {
			Type    string          `json:"type"`
			Payload json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(line, &env) != nil || len(env.Payload) == 0 {
			continue
		}
		switch env.Type {
		case "event_msg":
			var ev struct {
				Type string          `json:"type"`
				Item json.RawMessage `json:"item"`
			}
			if json.Unmarshal(env.Payload, &ev) != nil || ev.Type != "item_completed" {
				continue
			}
			var item struct {
				ID      string          `json:"id"`
				Type    string          `json:"type"`
				Text    string          `json:"text"`
				Content json.RawMessage `json:"content"`
			}
			if json.Unmarshal(ev.Item, &item) != nil {
				continue
			}
			role, text := "", ""
			switch strings.ToLower(item.Type) {
			case "usermessage":
				role = "user"
				text = codexPartText(item.Content, func(t string) bool { return t == "text" })
				if text == "" {
					text = item.Text
				}
				text = codexCleanUserBody(text)
			case "agentmessage":
				role = "assistant"
				text = codexPartText(item.Content, func(t string) bool { return t == "text" })
				if text == "" {
					text = item.Text
				}
				text = strings.TrimSpace(text)
			default:
				continue
			}
			id := item.ID
			if id == "" {
				id = strconv.FormatInt(curOff, 10)
			}
			add(&itemRows, itemSeen, "cm-"+role+"-"+id, role, text)
		case "response_item":
			var msg struct {
				ID      string          `json:"id"`
				Type    string          `json:"type"`
				Role    string          `json:"role"`
				Content json.RawMessage `json:"content"`
			}
			if json.Unmarshal(env.Payload, &msg) != nil || msg.Type != "message" {
				continue
			}
			role, text := "", ""
			switch msg.Role {
			case "user":
				role = "user"
				text = codexPartText(msg.Content, func(t string) bool { return t == "input_text" || t == "text" })
				text = codexCleanUserBody(text)
			case "assistant":
				role = "assistant"
				text = codexPartText(msg.Content, func(t string) bool { return t == "output_text" || t == "text" })
				text = strings.TrimSpace(text)
			default:
				continue
			}
			id := msg.ID
			if id == "" {
				id = strconv.FormatInt(curOff, 10)
			}
			add(&respRows, respSeen, "rx-"+role+"-"+id, role, text)
		}
	}
	if len(itemRows) > 0 {
		return itemRows
	}
	return respRows
}
