package main

// Adapted from @Ysev7n's Sharkode #70. History is separate from visible text and summary consent.
import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const canvasHistory = "canvas-antigravity-history"
const canvasLocalLineBudget = 16384
const canvasLocalPageLines = 20

type canvasLocalLine struct{ ID, Role, Text string }
type gravityFile struct {
	path, session string
	updated       int64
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
	return utf8.ValidString(full[:pos.Count]) && bytes.Equal(pos.Digest, sum[:12])
}

// canvasLocalPage builds the ChatPage lines for a local session: newest-first
// window of at most 20 lines / 16 KB, oldest page first, with optional
// `before` cursor and `offsets` incremental suffix delivery.
func canvasLocalPage(rows []canvasLocalLine, q canvasRequest) ([]object, bool, bool) {
	partial := false
	lines := []object{}
	more := false
	if len(rows) == 0 {
		return lines, more, false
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
			if q.Offsets == nil {
				text = strings.ToValidUTF8(text[:budget-3], "") + "…"
			} else {
				text = strings.ToValidUTF8(text[:budget], "")
				partial = true
			}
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
	return lines, more, partial
}

func fillLocalPage(rows []canvasLocalLine, q canvasRequest, page object) {
	stamp := localStamp(q.Thread, rows)
	if q.Before != "" || q.Revision != stamp {
		lines, more, partial := canvasLocalPage(rows, q)
		page["lines"], page["more"] = lines, more
		if partial {
			page["partialLine"] = true
			delete(page, "eventCursor")
			return
		}
	}
	page["revision"] = stamp
}
func historyRoot() *os.Root {
	home, e := os.UserHomeDir()
	if e != nil || !filepath.IsAbs(home) {
		return nil
	}
	root, _ := os.OpenRoot(home)
	return root
}
func historyOpen(root *os.Root, path string) *os.File {
	// Do not follow a directory junction, a symlink or a swapped file.
	var current string
	for _, part := range strings.Split(path, string(filepath.Separator)) {
		current = filepath.Join(current, part)
		info, e := root.Lstat(current)
		if e != nil || info.Mode()&os.ModeSymlink != 0 {
			return nil
		}
		if current != path {
			if !info.IsDir() {
				return nil
			}
			continue
		}
		if !info.Mode().IsRegular() {
			return nil
		}
		f, e := root.Open(path)
		if e != nil {
			return nil
		}
		stat, e := f.Stat()
		if e != nil || !os.SameFile(stat, info) {
			f.Close()
			return nil
		}
		return f
	}
	return nil
}
func gravityLines(root *os.Root, file gravityFile, limit int64) []canvasLocalLine {
	f := historyOpen(root, file.path)
	if f == nil {
		return nil
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return nil
	}
	start := max(int64(0), st.Size()-limit)
	data, e := io.ReadAll(io.NewSectionReader(f, start, st.Size()-start))
	if e != nil {
		return nil
	}
	if start > 0 {
		var prior [1]byte
		if _, err := f.ReadAt(prior[:], start-1); err != nil || prior[0] != '\n' {
			_, data, _ = bytes.Cut(data, []byte{'\n'})
		}
	}
	seen := map[string]int{}
	rows := []canvasLocalLine{}
	for len(data) > 0 {
		// Keep the existing one-based offset even before the writer appends LF.
		offset := st.Size() - int64(len(data)) + 1
		var line []byte
		line, data, _ = bytes.Cut(data, []byte{'\n'})
		var entry struct {
			Type, Content string
			Step          *int64 `json:"step_index"`
		}
		if len(line) > 1<<20 || json.Unmarshal(line, &entry) != nil {
			continue
		}
		text := strings.TrimSpace(entry.Content)
		role := "assistant"
		switch strings.ToUpper(entry.Type) {
		case "USER_INPUT":
			role = "user"
			if parts := canvasLocalUserReqRe.FindStringSubmatch(text); len(parts) == 2 {
				text = parts[1]
			} else if strings.Contains(text, "<") {
				continue
			}
			text = canvasCleanUserText(text)
		case "ERROR_MESSAGE":
			role, text = "tool", "Antigravity 未能完成此步，请在电脑查看详情。"
		case "PLANNER_RESPONSE":
		default:
			continue
		}
		if text == "" {
			continue
		}
		id := "byte-" + strconv.FormatInt(offset, 10)
		if entry.Step != nil {
			id = strconv.FormatInt(*entry.Step, 10)
		}
		id = "ag-" + id + "-" + role
		row := canvasLocalLine{id, role, canvasRedact(text)}
		if n, ok := seen[id]; ok {
			rows[n] = row
		} else {
			seen[id] = len(rows)
			rows = append(rows, row)
		}
	}
	return rows
}
func (c *canvasClient) gravityHistory(summaries []object, indexed []string) []object {
	root := historyRoot()
	if root == nil {
		return summaries
	}
	defer root.Close()
	var files []gravityFile
	const previewSize = 128 << 10
	large := map[string]bool{}
	desktopIDs := map[string]bool{}
	for _, src := range []string{"antigravity", "antigravity-cli"} {
		brain := filepath.Join(".gemini", src, "brain")
		// An empty but present index must not resurrect deleted or nested
		// desktop chats. CLI transcripts have a separate namespace.
		names := indexed
		if src != "antigravity" || indexed == nil {
			dir, e := root.Open(brain)
			if e != nil {
				continue
			}
			entries, _ := dir.ReadDir(400)
			dir.Close()
			names = nil
			for _, entry := range entries {
				if entry.IsDir() {
					names = append(names, entry.Name())
				}
			}
		}
		for _, name := range names {
			if len(name) < 32 || len(name) > 128 || strings.HasPrefix(name, ".") || strings.ContainsAny(name, "/\\:") || !filepath.IsLocal(name) || strings.TrimRight(name, " .") != name {
				continue
			}
			// Never let a newer CLI file replace an indexed desktop summary or
			// supply a different conversation to the desktop replay path.
			key := strings.ToLower(name)
			if desktopIDs[key] {
				continue
			}
			if src == "antigravity" {
				desktopIDs[key] = true
			}
			path := filepath.Join(brain, name, ".system_generated", "logs", "transcript.jsonl")
			f := historyOpen(root, path)
			if f == nil {
				continue
			}
			st, e := f.Stat()
			f.Close()
			if e == nil && st.Size() > 0 {
				large[path] = st.Size() > previewSize
				files = append(files, gravityFile{path, name, st.ModTime().Unix()})
			}
		}
	}
	sort.SliceStable(files, func(i, j int) bool { return files[i].updated > files[j].updated })
	found := map[string]bool{}
	var result []object
	deadline := time.Now().Add(900 * time.Millisecond)
	for i, file := range files {
		if i >= 80 || time.Now().After(deadline) {
			break
		}
		id := "history/" + canvasKey("Antigravity/"+file.session)
		if found[id] {
			continue
		}
		lines := gravityLines(root, file, previewSize)
		// A long response may start before the preview boundary. Retry only
		// missing previews, within the same catalog deadline and line limit.
		if len(lines) == 0 && large[file.path] && time.Now().Before(deadline) {
			lines = gravityLines(root, file, (1<<20)+2)
		}
		if len(lines) == 0 {
			continue
		}
		title := "Antigravity"
		for _, line := range lines {
			if line.Role == "user" {
				title = short(line.Text, 60)
				break
			}
		}
		row := object{"id": id, "title": title, "preview": short(lines[len(lines)-1].Text, 100), "updated": file.updated, "phase": "idle", "owned": false, "provider": "Antigravity", "access": "只读"}
		gravityAccess(row, gravityWritable(root, file))
		c.sources[id] = canvasSource{summary: row, history: file}
		result = append(result, row)
		found[id] = true
		found["summary/"+canvasKey("Antigravity/"+file.session)] = true
	}
	for _, s := range summaries {
		if !found[cs(s["id"])] {
			result = append(result, s)
		}
	}
	return result
}
func (s canvasSource) readHistory(q canvasRequest, page object) string {
	if q.Op != "read" || q.ChatOptions != "" || len(q.FileIDs)+len(q.MacIDs) > 0 || !sharingPreference(canvasHistory) {
		return "此来源只读或共享已关闭。"
	}
	root := historyRoot()
	if root == nil {
		return "请刷新会话列表。"
	}
	defer root.Close()
	lines := gravityLines(root, s.history, 8<<20)
	if len(lines) == 0 {
		return "会话记录不可用，请刷新列表。"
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
	gravityAccess(s.summary, gravityWritable(root, s.history))
	if s.summary["desktopTextOnly"] == true && lines[len(lines)-1].Role == "user" {
		if st, err := root.Stat(s.history.path); err == nil && time.Since(st.ModTime()) > 30*time.Second {
			page["note"] = "会话已有你的消息，暂未读到回复。请在 Antigravity 查看模型权限或任务状态。"
		}
	}
	page["thread"] = s.summary
	s.summary["canSearch"] = true
	if q.Timeline {
		return localTimeline(lines, q, page)
	}
	fillLocalPage(lines, q, page)
	return ""
}

// A local card can be folded into one, and only one, loadable ACP room.
// Match the opaque native UUID, never an application title or project name.
func (c *canvasClient) gravityMatch(id string) (string, gravityFile) {
	r, ok := c.acpRooms[id]
	if !ok || r.program.name != "Antigravity ACP" || !r.load || !canvasThreadID.MatchString(r.native) || !localClaudePath(r.cwd) {
		return "", gravityFile{}
	}
	key := "history/" + canvasKey("Antigravity/"+r.native)
	file := c.sources[key].history
	if file.session != r.native || file.path == "" || !sharingPreference(canvasExtra) || !sharingPreference(canvasHistory) {
		return "", gravityFile{}
	}
	for other, room := range c.acpRooms {
		if other != id && room.program.name == r.program.name && strings.EqualFold(room.native, r.native) {
			return "", gravityFile{}
		}
	}
	return key, file
}

// The ACP tool may restore a session without replaying any text. Keep only
// the identity and digest of the independently authorized display prefix.
// It is never part of the agent's prompt or its cached replay.
type gravityPrefix struct {
	file   gravityFile
	count  int
	digest string
}

func (g gravityPrefix) display(thread string, live []canvasLocalLine) ([]canvasLocalLine, bool) {
	if g.file.path == "" || !sharingPreference(canvasExtra) || !sharingPreference(canvasHistory) {
		return nil, false
	}
	root := historyRoot()
	if root == nil {
		return nil, false
	}
	defer root.Close()
	disk := gravityLines(root, g.file, 8<<20)
	if len(disk) == 0 {
		return nil, false
	}
	if g.count == 0 {
		return disk, true
	}
	if len(disk) < g.count || localStamp(thread, disk[:g.count]) != g.digest {
		return nil, false
	}
	// The desktop can persist part or all of a turn before the next RPC.
	// Keep the live IDs stable, and never silently merge a different turn.
	for i, line := range disk[g.count:] {
		if i >= len(live) || line.Role != live[i].Role || line.Text != live[i].Text {
			return nil, false
		}
	}
	return append(disk[:g.count:g.count], live...), true
}
