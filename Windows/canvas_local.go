package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"
)

// Read-only local session sources for Sharkode Canvas on Windows.
//
// Scans the official on-disk stores of Claude Code (~/.claude/projects) and
// Antigravity (~/.gemini/antigravity{,-cli}/brain) and exposes them as
// read-only ChatThread entries. Nothing is ever written to those stores and
// every session carries access "只读", so the phone never offers input.
//
// Message text is passed through a conservative redactor before leaving the
// host; file access is restricted to regular files inside the allowed root
// (no symlink/junction escape, no traversal, bounded reads).

const (
	canvasLocalMaxFileBytes  = 8 << 20
	canvasLocalHeadBytes     = 64 << 10
	canvasLocalTailBytes     = 256 << 10
	canvasLocalMaxSessions   = 40
	canvasLocalLineBudget    = 16000
	canvasLocalPageLines     = 20
	canvasLocalMaxScanFiles  = 400
	canvasLocalMaxScanBytes  = 64 << 20
	canvasLocalRunningWindow = 1800 // seconds without a terminal marker
	canvasLocalCacheTTL      = 4 * time.Second
)

type canvasLocalLine struct {
	ID   string
	Role string
	Text string
}

type canvasLocalRecord struct {
	Kind     string // claude | antigravity
	Provider string // display name: "Claude Code" | "Antigravity"
	ID       string
	ThreadID string
	Title    string
	Preview  string
	Project  string
	Cwd      string
	Updated  int64
	Phase    string
	Path     string
	Mtime    time.Time
	Size     int64
}

type canvasLocalCache struct {
	scanAt    time.Time
	sessions  map[string]*canvasLocalRecord
	rowsCache map[string]canvasLocalRows
}

type canvasLocalRows struct {
	mtime time.Time
	size  int64
	rows  []canvasLocalLine
}

func newCanvasLocalCache() *canvasLocalCache {
	return &canvasLocalCache{sessions: map[string]*canvasLocalRecord{}, rowsCache: map[string]canvasLocalRows{}}
}

func (c *canvasLocalCache) reset() {
	c.scanAt = time.Time{}
	c.sessions = map[string]*canvasLocalRecord{}
	c.rowsCache = map[string]canvasLocalRows{}
}

// --- roots & path safety ----------------------------------------------------

func canvasLocalHome() string {
	if v := strings.TrimSpace(os.Getenv("SHARKODE_LOCAL_HOME")); v != "" {
		return v
	}
	if v := os.Getenv("USERPROFILE"); v != "" {
		return v
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return home
	}
	return "."
}

func canvasLocalClaudeRoot() string {
	if v := strings.TrimSpace(os.Getenv("CLAUDE_CONFIG_DIR")); v != "" {
		return v
	}
	return filepath.Join(canvasLocalHome(), ".claude")
}

func canvasLocalAntigravityBrainRoots() []string {
	home := canvasLocalHome()
	return []string{
		filepath.Join(home, ".gemini", "antigravity", "brain"),
		filepath.Join(home, ".gemini", "antigravity-cli", "brain"),
	}
}

// canvasLocalInside resolves candidate and reports whether it is a regular
// file (not a symlink/junction) strictly inside root after resolving links.
func canvasLocalInside(root, candidate string) (string, bool) {
	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		return "", false
	}
	abs, err := filepath.Abs(candidate)
	if err != nil {
		return "", false
	}
	rel, err := filepath.Rel(root, abs)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
		return "", false
	}
	info, err := os.Lstat(abs)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return "", false
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", false
	}
	rel2, err := filepath.Rel(realRoot, real)
	if err != nil || rel2 == "." || strings.HasPrefix(rel2, "..") || filepath.IsAbs(rel2) {
		return "", false
	}
	return real, true
}

// --- redaction --------------------------------------------------------------

var (
	canvasRedactAuth   = regexp.MustCompile(`(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}`)
	canvasRedactKeys   = regexp.MustCompile(`\b(sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|glpat-[A-Za-z0-9_-]{16,})\b`)
	canvasRedactAssign = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|auth[_-]?token|private[_-]?key|client[_-]?secret)(\s*[:=]\s*)["']?[^\s"',;]{6,}["']?`)
	canvasRedactURL    = regexp.MustCompile(`(?i)([a-z][a-z0-9+.-]*://)[^/\s:@]+:[^/\s@]+@`)
	canvasRedactLong   = regexp.MustCompile(`\b[A-Za-z0-9+/]{40,}={0,2}\b`)
)

// canvasRedact strips credential-shaped substrings from text shown on the phone.
func canvasRedact(s string) string {
	if s == "" {
		return s
	}
	s = canvasRedactAuth.ReplaceAllString(s, "$1 [REDACTED]")
	s = canvasRedactKeys.ReplaceAllString(s, "[REDACTED]")
	s = canvasRedactAssign.ReplaceAllString(s, "$1$2[REDACTED]")
	s = canvasRedactURL.ReplaceAllString(s, "${1}[REDACTED]@")
	s = canvasRedactLong.ReplaceAllString(s, "[REDACTED]")
	return s
}

func canvasClipRunes(s string, max int) string {
	if max <= 0 || s == "" {
		return ""
	}
	if len(s) <= max {
		return s
	}
	cut := s[:max]
	for len(cut) > 0 && !utf8.ValidString(cut) {
		cut = cut[:len(cut)-1]
	}
	return cut + "…"
}

var (
	canvasLocalReminderRe = regexp.MustCompile(`(?s)<system-reminder>.*?</system-reminder>`)
	canvasLocalPastedRe   = regexp.MustCompile(`(?i)</?pasted_content\b[^>]*>`)
	canvasLocalImageRe    = regexp.MustCompile(`(?i)\[Image\s*#\d+\][ \t]*`)
	canvasLocalUserReqRe  = regexp.MustCompile(`(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>`)
)

func canvasCleanUserText(raw string) string {
	s := strings.ReplaceAll(raw, "\r\n", "\n")
	s = canvasLocalReminderRe.ReplaceAllString(s, "")
	s = canvasLocalPastedRe.ReplaceAllString(s, "")
	s = canvasLocalImageRe.ReplaceAllString(s, "")
	return strings.TrimSpace(s)
}

func canvasLocalSummary(raw string, max int) string {
	return canvasClipRunes(canvasRedact(strings.Join(strings.Fields(raw), " ")), max)
}

// --- Claude Code ------------------------------------------------------------

type canvasClaudeFile struct {
	Path    string
	Session string
}

// canvasLocalClaudeFiles lists regular *.jsonl transcripts under
// ~/.claude/projects/<project>/. Sidecar subagent files ("agent-*") are not
// user sessions and are skipped.
func canvasLocalClaudeFiles() []canvasClaudeFile {
	projects := filepath.Join(canvasLocalClaudeRoot(), "projects")
	entries, err := os.ReadDir(projects)
	if err != nil {
		return nil
	}
	var out []canvasClaudeFile
	for _, proj := range entries {
		if !proj.IsDir() || len(out) >= canvasLocalMaxScanFiles {
			continue
		}
		sub, err := os.ReadDir(filepath.Join(projects, proj.Name()))
		if err != nil {
			continue
		}
		for _, entry := range sub {
			if len(out) >= canvasLocalMaxScanFiles {
				return out
			}
			if entry.IsDir() {
				continue
			}
			name := entry.Name()
			if !strings.HasSuffix(strings.ToLower(name), ".jsonl") {
				continue
			}
			stem := strings.TrimSuffix(name, filepath.Ext(name))
			if strings.HasPrefix(strings.ToLower(stem), "agent-") || !canvasThreadID.MatchString(stem) {
				continue
			}
			if real, ok := canvasLocalInside(projects, filepath.Join(projects, proj.Name(), name)); ok {
				out = append(out, canvasClaudeFile{Path: real, Session: stem})
			}
		}
	}
	return out
}

// canvasClaudeUserText returns text blocks of a Claude message content field
// and whether the record is a tool_result-only user turn.
func canvasClaudeUserText(content any) (string, bool) {
	switch v := content.(type) {
	case string:
		return v, false
	case []any:
		var parts []string
		hasToolResult := false
		for _, raw := range v {
			block := canvasMap(raw)
			switch canvasStr(block["type"]) {
			case "text":
				if t := canvasStr(block["text"]); strings.TrimSpace(t) != "" {
					parts = append(parts, t)
				}
			case "tool_result":
				hasToolResult = true
			}
		}
		if len(parts) == 0 && hasToolResult {
			return "", true
		}
		return strings.Join(parts, "\n"), false
	}
	return "", true
}

// canvasScanClaude builds list metadata from the head and tail of a transcript.
func canvasScanClaude(file canvasClaudeFile) *canvasLocalRecord {
	info, err := os.Stat(file.Path)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > canvasLocalMaxFileBytes {
		return nil
	}
	rec := &canvasLocalRecord{
		Kind:     "claude",
		Provider: "Claude Code",
		ID:       file.Session,
		ThreadID: "claude:" + file.Session,
		Updated:  info.ModTime().Unix(),
		Path:     file.Path,
		Mtime:    info.ModTime(),
		Size:     info.Size(),
	}
	head := readCanvasRange(file.Path, 0, canvasLocalHeadBytes)
	tail := readCanvasTail(file.Path, canvasLocalTailBytes)
	firstUser := ""
	var title string
	seen := map[string]bool{}
	var lastText string
	var lastTS int64
	handle := func(line []byte) {
		obj := canvasParseLine(line)
		if obj == nil {
			return
		}
		if sid := canvasStr(obj["sessionId"]); sid != "" && sid != file.Session {
			return
		}
		if ts := canvasParseTimestamp(canvasStr(obj["timestamp"])); ts > 0 {
			lastTS = ts
		}
		if rec.Cwd == "" {
			if cwd := canvasStr(obj["cwd"]); cwd != "" {
				rec.Cwd = cwd
			}
		}
		switch canvasStr(obj["type"]) {
		case "custom-title":
			if t := canvasStr(obj["customTitle"]); t != "" {
				title = t
			}
		case "ai-title":
			if t := canvasStr(obj["aiTitle"]); t != "" && title == "" {
				title = t
			}
		case "user":
			if b, _ := obj["isMeta"].(bool); b {
				return
			}
			if b, _ := obj["isSidechain"].(bool); b {
				return
			}
			if b, _ := obj["isCompactSummary"].(bool); b {
				return
			}
			if strings.TrimSpace(canvasStr(obj["agentId"])) != "" || strings.TrimSpace(canvasStr(obj["parentSessionId"])) != "" {
				return
			}
			text, toolOnly := canvasClaudeUserText(canvasMap(obj["message"])["content"])
			if toolOnly {
				return
			}
			text = canvasCleanUserText(text)
			if text == "" {
				return
			}
			if uuid := canvasStr(obj["uuid"]); uuid != "" {
				if seen[uuid] {
					return
				}
				seen[uuid] = true
			}
			if firstUser == "" {
				firstUser = text
			}
			lastText = text
		case "assistant":
			if b, _ := obj["isSidechain"].(bool); b {
				return
			}
			for _, raw := range canvasSlice(canvasMap(obj["message"])["content"]) {
				block := canvasMap(raw)
				if canvasStr(block["type"]) != "text" {
					continue
				}
				if t := strings.TrimSpace(canvasStr(block["text"])); t != "" {
					lastText = t
				}
			}
		}
	}
	for _, line := range bytes.Split(head, []byte{'\n'}) {
		handle(line)
	}
	for _, line := range bytes.Split(tail, []byte{'\n'}) {
		handle(line)
	}
	if title == "" {
		if firstUser != "" {
			title = firstUser
		} else {
			title = "Claude " + file.Session[:minInt(8, len(file.Session))]
		}
	}
	rec.Title = canvasLocalSummary(title, 54)
	if rec.Title == "" {
		return nil
	}
	rec.Preview = canvasLocalSummary(lastText, 100)
	if rec.Project == "" {
		if rec.Cwd != "" {
			rec.Project = canvasRedact(filepath.Base(strings.ReplaceAll(rec.Cwd, "\\", "/")))
		} else {
			rec.Project = "Claude Code"
		}
	}
	if lastTS > 0 && lastTS <= info.ModTime().Unix()+60 {
		rec.Updated = lastTS
	}
	rec.Phase = canvasClaudePhase(file.Path, info.ModTime())
	return rec
}

// canvasClaudePhase reports "running" while a turn is evidently in flight.
func canvasClaudePhase(path string, mtime time.Time) string {
	age := time.Since(mtime).Seconds()
	if age < 0 {
		age = 0
	}
	tail := readCanvasTail(path, 128<<10)
	if len(tail) == 0 {
		return "idle"
	}
	lines := bytes.Split(tail, []byte{'\n'})
	start := 0
	for i := len(lines) - 1; i >= 0; i-- {
		obj := canvasParseLine(lines[i])
		if obj == nil || canvasStr(obj["type"]) != "user" {
			continue
		}
		if b, _ := obj["isMeta"].(bool); b {
			continue
		}
		if b, _ := obj["isSidechain"].(bool); b {
			continue
		}
		if b, _ := obj["isCompactSummary"].(bool); b {
			continue
		}
		if _, toolOnly := canvasClaudeUserText(canvasMap(obj["message"])["content"]); toolOnly {
			continue
		}
		start = i
		break
	}
	for i := len(lines) - 1; i >= start; i-- {
		obj := canvasParseLine(lines[i])
		if obj == nil {
			continue
		}
		switch canvasStr(obj["type"]) {
		case "system":
			sub := strings.ToLower(canvasStr(obj["subtype"]))
			if sub == "stop_hook_summary" || sub == "turn_duration" {
				return "idle"
			}
		case "user":
			if b, _ := obj["isMeta"].(bool); b {
				continue
			}
			if b, _ := obj["isCompactSummary"].(bool); b {
				continue
			}
			if age < canvasLocalRunningWindow {
				return "running"
			}
			return "idle"
		case "api-request":
			if age < 900 {
				return "running"
			}
			return "idle"
		case "assistant":
			msg := canvasMap(obj["message"])
			stop := strings.ToLower(canvasStr(msg["stop_reason"]))
			hasTool := false
			for _, raw := range canvasSlice(msg["content"]) {
				if canvasStr(canvasMap(raw)["type"]) == "tool_use" {
					hasTool = true
					break
				}
			}
			if stop == "tool_use" || hasTool || stop == "" {
				if age < canvasLocalRunningWindow {
					return "running"
				}
				return "idle"
			}
			if stop == "end_turn" || stop == "stop_sequence" || stop == "max_tokens" {
				return "idle"
			}
		}
	}
	if age < 2.5 {
		return "running"
	}
	return "idle"
}

// canvasLoadClaudeRows parses the whole transcript into ordered rows.
func canvasLoadClaudeRows(rec *canvasLocalRecord) []canvasLocalLine {
	data := readCanvasRange(rec.Path, 0, canvasLocalMaxFileBytes+1)
	if len(data) == 0 || len(data) > canvasLocalMaxFileBytes {
		return nil
	}
	var rows []canvasLocalLine
	seenUUID := map[string]bool{}
	seenRow := map[string]bool{}
	appendRow := func(id, role, text string) {
		if seenRow[id] {
			return
		}
		seenRow[id] = true
		rows = append(rows, canvasLocalLine{ID: id, Role: role, Text: canvasClipRunes(canvasRedact(text), canvasLocalLineBudget)})
	}
	for _, raw := range bytes.Split(data, []byte{'\n'}) {
		obj := canvasParseLine(raw)
		if obj == nil {
			continue
		}
		if sid := canvasStr(obj["sessionId"]); sid != "" && sid != rec.ID {
			continue
		}
		switch canvasStr(obj["type"]) {
		case "user":
			if b, _ := obj["isMeta"].(bool); b {
				continue
			}
			if b, _ := obj["isSidechain"].(bool); b {
				continue
			}
			if b, _ := obj["isCompactSummary"].(bool); b {
				continue
			}
			if strings.TrimSpace(canvasStr(obj["agentId"])) != "" || strings.TrimSpace(canvasStr(obj["parentSessionId"])) != "" {
				continue
			}
			text, toolOnly := canvasClaudeUserText(canvasMap(obj["message"])["content"])
			if toolOnly {
				continue
			}
			text = canvasCleanUserText(text)
			if text == "" {
				continue
			}
			uuid := canvasStr(obj["uuid"])
			if uuid != "" {
				if seenUUID[uuid] {
					continue
				}
				seenUUID[uuid] = true
			}
			id := "local-" + uuid
			if uuid == "" {
				id = "local-row-" + itoa(len(rows))
			}
			appendRow(id, "user", text)
		case "assistant":
			if b, _ := obj["isSidechain"].(bool); b {
				continue
			}
			uuid := canvasStr(obj["uuid"])
			for i, rawBlock := range canvasSlice(canvasMap(obj["message"])["content"]) {
				block := canvasMap(rawBlock)
				if canvasStr(block["type"]) != "text" {
					continue
				}
				text := strings.TrimSpace(canvasStr(block["text"]))
				if text == "" {
					continue
				}
				id := "local-" + uuid + "#text-" + itoa(i)
				if uuid == "" {
					id = "local-row-" + itoa(len(rows))
				}
				appendRow(id, "assistant", text)
			}
		}
	}
	return rows
}

// --- Antigravity ------------------------------------------------------------

type canvasAntigravityFile struct {
	Path    string
	Session string
	Root    string
}

func canvasLocalAntigravityFiles() []canvasAntigravityFile {
	var out []canvasAntigravityFile
	for _, brain := range canvasLocalAntigravityBrainRoots() {
		entries, err := os.ReadDir(brain)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			name := entry.Name()
			if !entry.IsDir() || strings.HasPrefix(name, ".") || len(name) < 32 {
				continue
			}
			candidate := filepath.Join(brain, name, ".system_generated", "logs", "transcript.jsonl")
			if real, ok := canvasLocalInside(brain, candidate); ok {
				out = append(out, canvasAntigravityFile{Path: real, Session: name, Root: brain})
			}
			if len(out) >= canvasLocalMaxScanFiles {
				return out
			}
		}
	}
	return out
}

func canvasLoadAntigravityRows(rec *canvasLocalRecord) []canvasLocalLine {
	data := readCanvasTail(rec.Path, canvasLocalTailBytes)
	if len(data) == 0 {
		return nil
	}
	var rows []canvasLocalLine
	for _, raw := range bytes.Split(data, []byte{'\n'}) {
		obj := canvasParseLine(raw)
		if obj == nil {
			continue
		}
		step := int(canvasNum(obj["step_index"]))
		switch strings.ToUpper(canvasStr(obj["type"])) {
		case "USER_INPUT":
			rawText := canvasStr(obj["content"])
			text := rawText
			if m := canvasLocalUserReqRe.FindStringSubmatch(rawText); len(m) == 2 {
				text = m[1]
			} else if strings.Contains(rawText, "<CONTEXT_SUMMARY>") || strings.Contains(rawText, "<SYSTEM_MESSAGE>") {
				text = ""
			}
			text = canvasCleanUserText(text)
			if text == "" {
				continue
			}
			rows = append(rows, canvasLocalLine{ID: "local-ag-" + itoa(step) + "-user", Role: "user", Text: canvasClipRunes(canvasRedact(text), canvasLocalLineBudget)})
		case "PLANNER_RESPONSE":
			if content := strings.TrimSpace(canvasStr(obj["content"])); content != "" {
				rows = append(rows, canvasLocalLine{ID: "local-ag-" + itoa(step) + "-text", Role: "assistant", Text: canvasClipRunes(canvasRedact(content), canvasLocalLineBudget)})
			}
		}
	}
	return rows
}

func canvasScanAntigravity(file canvasAntigravityFile) *canvasLocalRecord {
	info, err := os.Stat(file.Path)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > canvasLocalMaxFileBytes {
		return nil
	}
	rec := &canvasLocalRecord{
		Kind:     "antigravity",
		Provider: "Antigravity",
		ID:       file.Session,
		ThreadID: "antigravity:" + file.Session,
		Updated:  info.ModTime().Unix(),
		Path:     file.Path,
		Mtime:    info.ModTime(),
		Size:     info.Size(),
		Project:  "Antigravity",
	}
	rows := canvasLoadAntigravityRows(rec)
	if len(rows) == 0 {
		return nil
	}
	var firstUser, lastText string
	for _, row := range rows {
		if row.Role == "user" && firstUser == "" {
			firstUser = row.Text
		}
		lastText = row.Text
	}
	if firstUser == "" {
		firstUser = "会话 " + file.Session[:minInt(8, len(file.Session))]
	}
	rec.Title = canvasLocalSummary(firstUser, 54)
	rec.Preview = canvasLocalSummary(lastText, 100)
	rec.Phase = canvasAntigravityPhase(file.Path, info.ModTime())
	return rec
}

func canvasAntigravityPhase(path string, mtime time.Time) string {
	age := time.Since(mtime).Seconds()
	if age < 0 {
		age = 0
	}
	lines := canvasTailObjects(path, 64<<10)
	if len(lines) == 0 {
		return "idle"
	}
	last := lines[len(lines)-1]
	typ := strings.ToUpper(canvasStr(last["type"]))
	status := strings.ToUpper(canvasStr(last["status"]))
	hasTools := len(canvasSlice(last["tool_calls"])) > 0
	switch typ {
	case "USER_INPUT", "GENERIC":
		if age < 900 {
			return "running"
		}
	case "PLANNER_RESPONSE":
		if hasTools || (status != "" && status != "DONE" && status != "COMPLETED") {
			if age < 900 {
				return "running"
			}
		}
	}
	if age < 2.5 {
		return "running"
	}
	return "idle"
}

// --- scanning & lookup ------------------------------------------------------

func (c *canvasLocalCache) ensureFresh() {
	if c.sessions == nil {
		c.sessions = map[string]*canvasLocalRecord{}
	}
	if c.rowsCache == nil {
		c.rowsCache = map[string]canvasLocalRows{}
	}
	if !c.scanAt.IsZero() && time.Since(c.scanAt) < canvasLocalCacheTTL {
		return
	}
	budget := int64(canvasLocalMaxScanBytes)
	fresh := map[string]*canvasLocalRecord{}
	var claude []*canvasLocalRecord
	for _, f := range canvasLocalClaudeFiles() {
		info, err := os.Stat(f.Path)
		if err != nil || info.Size() > canvasLocalMaxFileBytes {
			continue
		}
		budget -= info.Size()
		if budget < 0 {
			break
		}
		if rec := canvasScanClaude(f); rec != nil {
			claude = append(claude, rec)
		}
	}
	sort.Slice(claude, func(i, j int) bool { return claude[i].Updated > claude[j].Updated })
	if len(claude) > canvasLocalMaxSessions {
		claude = claude[:canvasLocalMaxSessions]
	}
	for _, rec := range claude {
		fresh[rec.ThreadID] = rec
	}
	var antigravity []*canvasLocalRecord
	for _, f := range canvasLocalAntigravityFiles() {
		info, err := os.Stat(f.Path)
		if err != nil || info.Size() > canvasLocalMaxFileBytes || info.Size() > budget {
			continue
		}
		budget -= info.Size()
		if rec := canvasScanAntigravity(f); rec != nil {
			antigravity = append(antigravity, rec)
		}
		if len(antigravity) >= canvasLocalMaxSessions {
			break
		}
	}
	sort.Slice(antigravity, func(i, j int) bool { return antigravity[i].Updated > antigravity[j].Updated })
	for _, rec := range antigravity {
		fresh[rec.ThreadID] = rec
	}

	for key := range c.rowsCache {
		if fresh[key] == nil {
			delete(c.rowsCache, key)
		}
	}
	c.sessions = fresh
	c.scanAt = time.Now()
}

func (c *canvasLocalCache) find(threadID string) *canvasLocalRecord {
	c.ensureFresh()
	return c.sessions[threadID]
}

func (c *canvasLocalCache) rows(rec *canvasLocalRecord) []canvasLocalLine {
	if cached, ok := c.rowsCache[rec.ThreadID]; ok && cached.mtime.Equal(rec.Mtime) && cached.size == rec.Size {
		return cached.rows
	}
	var rows []canvasLocalLine
	if rec.Kind == "claude" {
		rows = canvasLoadClaudeRows(rec)
	} else {
		rows = canvasLoadAntigravityRows(rec)
	}
	c.rowsCache[rec.ThreadID] = canvasLocalRows{mtime: rec.Mtime, size: rec.Size, rows: rows}
	return rows
}

func (rec *canvasLocalRecord) threadObject() object {
	return object{
		"id":        rec.ThreadID,
		"title":     rec.Title,
		"preview":   rec.Preview,
		"updated":   int(rec.Updated),
		"phase":     rec.Phase,
		"owned":     false,
		"provider":  rec.Provider,
		"workspace": canvasKey("local/" + rec.Provider + "/" + rec.Project),
		"project":   rec.Project,
		"access":    "只读",
	}
}

// --- incremental read -------------------------------------------------------

type canvasPosition struct {
	Count  int    `json:"count"`
	Digest []byte `json:"digest"`
}

// canvasPositionMatches mirrors Swift ChatPosition.matches: the digest is the
// first 12 bytes of SHA-256 of the already-shown prefix of the full text.
func canvasPositionMatches(full string, pos canvasPosition) bool {
	if pos.Count <= 0 || pos.Count > len(full) || len(pos.Digest) != 12 {
		return false
	}
	sum := sha256.Sum256([]byte(full[:pos.Count]))
	return bytes.Equal(pos.Digest, sum[:12])
}

// canvasLocalPage builds the ChatPage lines for a local session: newest-first
// window of at most 20 lines / 16 KB, oldest page first, with optional
// `before` cursor and `offsets` incremental suffix delivery.
func canvasLocalPage(rec *canvasLocalRecord, rows []canvasLocalLine, q canvasRequest) ([]object, bool) {
	lines := []object{}
	more := false
	if len(rows) == 0 {
		return lines, more
	}
	end := len(rows)
	if q.Before != "" {
		for i, row := range rows {
			if row.ID == q.Before {
				end = i
				break
			}
		}
	}
	budget := canvasLocalLineBudget
	start := end
	for start > 0 && len(lines) < canvasLocalPageLines {
		row := rows[start-1]
		text := row.Text
		offset := 0
		if pos, ok := q.Offsets[row.ID]; ok && canvasPositionMatches(text, pos) {
			text = text[pos.Count:]
			offset = pos.Count
		}
		if len(text) > budget {
			if len(lines) > 0 {
				break
			}
			text = strings.ToValidUTF8(text[:budget-3], "") + "…"
		}
		budget -= len(text)
		item := object{"id": row.ID, "role": row.Role, "text": text}
		if offset > 0 {
			item["offset"] = offset
		}
		lines = append(lines, item)
		start--
		if budget < 8 {
			break
		}
	}
	more = start > 0
	// Oldest first, like the Codex path.
	for i, j := 0, len(lines)-1; i < j; i, j = i+1, j-1 {
		lines[i], lines[j] = lines[j], lines[i]
	}
	return lines, more
}

// --- small helpers ----------------------------------------------------------

func readCanvasRange(path string, offset, length int64) []byte {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	if _, err := f.Seek(offset, 0); err != nil {
		return nil
	}
	buf := make([]byte, length)
	n, _ := f.Read(buf)
	return buf[:n]
}

// readCanvasTail reads up to max bytes from the end of path, dropping a
// partial first line when the read starts mid-file.
func readCanvasTail(path string, max int64) []byte {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil
	}
	size := info.Size()
	if size <= 0 {
		return nil
	}
	start := int64(0)
	if size > max {
		start = size - max
	}
	if _, err := f.Seek(start, 0); err != nil {
		return nil
	}
	buf := make([]byte, size-start)
	n, _ := f.Read(buf)
	data := buf[:n]
	if start > 0 {
		idx := bytes.IndexByte(data, '\n')
		if idx < 0 {
			return nil
		}
		data = data[idx+1:]
	}
	return data
}

func canvasTailObjects(path string, max int64) []map[string]any {
	data := readCanvasTail(path, max)
	if len(data) == 0 {
		return nil
	}
	var out []map[string]any
	for _, raw := range bytes.Split(data, []byte{'\n'}) {
		if obj := canvasParseLine(raw); obj != nil {
			out = append(out, obj)
		}
	}
	return out
}

func canvasParseLine(raw []byte) map[string]any {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '{' {
		return nil
	}
	var obj map[string]any
	if json.Unmarshal(raw, &obj) != nil {
		return nil
	}
	return obj
}

func canvasMap(v any) map[string]any {
	m, _ := v.(map[string]any)
	return m
}

func canvasSlice(v any) []any {
	s, _ := v.([]any)
	return s
}

func canvasStr(v any) string {
	s, _ := v.(string)
	return s
}

func canvasNum(v any) float64 {
	f, _ := v.(float64)
	return f
}

func canvasParseTimestamp(raw string) int64 {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0
	}
	for _, layout := range []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999-07:00",
		"2006-01-02 15:04:05Z07:00",
	} {
		if t, err := time.Parse(layout, raw); err == nil {
			return t.Unix()
		}
	}
	return 0
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var buf [20]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		buf[i] = '-'
	}
	return string(buf[i:])
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

// canvasLocalThreadID reports whether a thread id belongs to a read-only local session.
func canvasLocalThreadID(thread string) bool {
	return strings.HasPrefix(thread, "claude:") || strings.HasPrefix(thread, "antigravity:")
}

// appendLocalSessions appends the read-only local sessions to the list page.
// Local sources are reported under `detected` (read-only sources) rather than
// `providers` (tools that can start new conversations on the phone).
func (c *canvasClient) appendLocalSessions(rooms []object, detected []string) ([]object, []string) {
	if c.local == nil {
		c.local = newCanvasLocalCache()
	}
	c.local.ensureFresh()
	seen := map[string]bool{}
	for _, room := range rooms {
		seen[cs(room["id"])] = true
	}
	countClaude, countAG := 0, 0
	recs := make([]*canvasLocalRecord, 0, len(c.local.sessions))
	for _, rec := range c.local.sessions {
		recs = append(recs, rec)
	}
	sort.Slice(recs, func(i, j int) bool {
		if recs[i].Updated != recs[j].Updated {
			return recs[i].Updated > recs[j].Updated
		}
		return recs[i].ThreadID < recs[j].ThreadID
	})
	for _, rec := range recs {
		if seen[rec.ThreadID] {
			continue
		}
		rooms = append(rooms, rec.threadObject())
		if rec.Kind == "claude" {
			countClaude++
		} else {
			countAG++
		}
	}
	if countClaude > 0 {
		detected = append(detected, "Claude Code · 只读 · "+itoa(countClaude)+" 个会话")
	} else {
		detected = append(detected, "Claude Code · 未找到可读取的本地会话")
	}
	if countAG > 0 {
		detected = append(detected, "Antigravity · 只读 · "+itoa(countAG)+" 个会话")
	} else {
		detected = append(detected, "Antigravity · 未找到可读取的本地会话")
	}
	return rooms, detected
}

// listLocalForTest builds the same local-session list payload as the list op.
func (c *canvasClient) listLocalForTest() object {
	if c.local == nil {
		c.local = newCanvasLocalCache()
	}
	c.local.reset()
	rooms, detected := c.appendLocalSessions([]object{}, []string{})
	return object{"threads": rooms, "detected": detected}
}
